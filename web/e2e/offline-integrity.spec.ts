import { cashTest, expect, test } from './fixtures'

async function waitForCashClosed(page: import('@playwright/test').Page) {
  await expect
    .poll(async () =>
      page.evaluate(async () => {
        const { getCashSessionId } = await import('/src/lib/auth.ts')
        return getCashSessionId()
      }),
    )
    .toBe('')
}

cashTest('lost sale response reuses the original idempotency key', async ({ page }) => {
  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()
  await expect(page).toHaveURL(/\/home$/)

  const before = await page.evaluate(async () => {
    const { apiJson } = await import('/src/lib/api.ts')
    return apiJson<{ total: number }>('/api/v1/sales?limit=200&offset=0')
  })

  await page.getByRole('link', { name: 'PDV' }).click()
  await page.getByRole('button', { name: 'Abrir' }).click()
  await page.getByRole('region', { name: 'Produtos da venda' }).getByRole('combobox').first().selectOption({ index: 1 })
  await page.getByRole('button', { name: 'Adicionar', exact: true }).click()

  const idempotencyKeys: string[] = []
  let loseFirstResponse = true
  await page.route('**/api/v1/sales', async (route) => {
    if (route.request().method() !== 'POST') {
      await route.continue()
      return
    }

    idempotencyKeys.push(route.request().headers()['idempotency-key'] ?? '')
    if (loseFirstResponse) {
      loseFirstResponse = false
      const response = await route.fetch()
      expect(response.ok()).toBeTruthy()
      await route.abort('failed')
      return
    }
    await route.continue()
  })

  await page.getByRole('checkbox', { name: 'Confirmei que o Pix foi recebido.' }).check()
  await page.getByRole('button', { name: 'Finalizar venda' }).click()
  await expect(page.getByText(/Venda salva neste dispositivo \(não confirmada pelo servidor\)/)).toBeVisible()
  // Confirm the persisted offline intent before explicitly replaying it.
  await expect(page.getByText(/1 venda\(s\) aguardando sincronização/)).toBeVisible()

  const flush = await page.evaluate(async () => {
    const { flushQueue } = await import('/src/lib/offlineQueue.ts')
    return flushQueue()
  })

  expect(flush.ok).toBe(true)
  expect(idempotencyKeys).toHaveLength(2)
  expect(idempotencyKeys[0]).not.toBe('')
  expect(idempotencyKeys[1]).toBe(idempotencyKeys[0])

  const after = await page.evaluate(async () => {
    const { apiJson } = await import('/src/lib/api.ts')
    return apiJson<{ total: number }>('/api/v1/sales?limit=200&offset=0')
  })
  expect(after.total).toBe(before.total + 1)

  await page.getByRole('button', { name: 'Fechar caixa' }).click()
  await waitForCashClosed(page)
})

test('offline browser state is isolated by tenant and user', async ({ page }) => {
  await page.goto('/login')

  const result = await page.evaluate(async () => {
    const auth = await import('/src/lib/auth.ts')

    function token(sub: string, tenant: string): string {
      const payload = btoa(JSON.stringify({
        sub,
        tenant_id: tenant,
        exp: Math.floor(Date.now() / 1000) + 3600,
      }))
        .replace(/\+/g, '-')
        .replace(/\//g, '_')
        .replace(/=+$/, '')
      return `x.${payload}.x`
    }

    auth.setToken(token('user-a', 'tenant-a'))
    const productKeyA = auth.scopedStorageKey('sistemaemgo:productsCache:v2')
    if (!productKeyA) throw new Error('missing tenant A scope')
    localStorage.setItem(productKeyA, JSON.stringify([{ id: 'product-a' }]))
    auth.setCashSessionId('cash-a')

    auth.setToken(token('user-b', 'tenant-b'))
    const productKeyB = auth.scopedStorageKey('sistemaemgo:productsCache:v2')
    if (!productKeyB) throw new Error('missing tenant B scope')

    return {
      productKeyA,
      productKeyB,
      tenantBCache: localStorage.getItem(productKeyB),
      tenantBCash: auth.getCashSessionId(),
      tenantACacheStillStored: localStorage.getItem(productKeyA),
    }
  })

  expect(result.productKeyB).not.toBe(result.productKeyA)
  expect(result.tenantBCache).toBeNull()
  expect(result.tenantBCash).toBe('')
  expect(result.tenantACacheStillStored).toContain('product-a')
})

test('permanent queue conflict does not block later sales and expired items are preserved', async ({ page }) => {
  await page.goto('/login')

  await page.route('**/api/v1/sales', async (route) => {
    const body = route.request().postDataJSON() as { cash_session_id?: string }
    if (body.cash_session_id === 'cash-conflict') {
      await route.fulfill({
        status: 409,
        contentType: 'application/json',
        body: JSON.stringify({ message: 'cash session closed' }),
      })
      return
    }
    await route.fulfill({
      status: 201,
      contentType: 'application/json',
      body: JSON.stringify({ id: 'sale-ok', status: 'finalized', total: 10 }),
    })
  })

  const result = await page.evaluate(async () => {
    const auth = await import('/src/lib/auth.ts')
    const queue = await import('/src/lib/offlineQueue.ts')

    const payload = btoa(JSON.stringify({
      sub: 'user-1',
      tenant_id: 'tenant-1',
      exp: Math.floor(Date.now() / 1000) + 3600,
    }))
      .replace(/\+/g, '-')
      .replace(/\//g, '_')
      .replace(/=+$/, '')
    auth.setToken(`x.${payload}.x`)

    await queue.enqueueRequest({
      method: 'POST',
      path: '/api/v1/sales',
      body: { cash_session_id: 'cash-conflict', items: [{ product_id: 'synthetic-product', qty: 1, discount_value: 0, expected_unit_price: 10 }], payments: [{ method: 'pix', amount: 10 }] },
      headers: { 'Idempotency-Key': 'conflict-key' },
    })
    await queue.enqueueRequest({
      method: 'POST',
      path: '/api/v1/sales',
      body: { cash_session_id: 'cash-ok', items: [{ product_id: 'synthetic-product', qty: 1, discount_value: 0, expected_unit_price: 10 }], payments: [{ method: 'pix', amount: 10 }] },
      headers: { 'Idempotency-Key': 'ok-key' },
    })

    const flushed = await queue.flushQueue()

    await queue.enqueueRequest({
      method: 'POST',
      path: '/api/v1/sales',
      body: { cash_session_id: 'cash-expired', items: [{ product_id: 'synthetic-product', qty: 1, discount_value: 0, expected_unit_price: 10 }], payments: [{ method: 'pix', amount: 10 }] },
      headers: { 'Idempotency-Key': 'expired-key' },
    })

    const storageKey = auth.scopedStorageKey('sistemaemgo:offlineQueue:v2')
    if (!storageKey) throw new Error('missing queue scope')
    const stored = JSON.parse(localStorage.getItem(storageKey) ?? '[]') as Array<{
      headers?: Record<string, string>
      createdAt: number
    }>
    const expired = stored.find((item) => item.headers?.['Idempotency-Key'] === 'expired-key')
    if (!expired) throw new Error('expired test item missing')
    expired.createdAt = Date.now() - 25 * 60 * 60 * 1000
    localStorage.setItem(storageKey, JSON.stringify(stored))

    const summary = queue.getQueueSummary()
    const preserved = JSON.parse(localStorage.getItem(storageKey) ?? '[]') as unknown[]
    return { flushed, summary, preservedCount: preserved.length }
  })

  expect(result.flushed.ok).toBe(true)
  expect(result.flushed.processed).toBe(1)
  expect(result.flushed.attention).toBe(1)
  expect(result.summary.pending).toBe(0)
  expect(result.summary.attention).toBe(2)
  expect(result.summary.total).toBe(2)
  expect(result.preservedCount).toBe(2)
})


test('offline catalog cache expires after the safe window', async ({ page }) => {
  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()
  await expect(page).toHaveURL(/\/home$/)

  await page.getByRole('link', { name: 'PDV' }).click()
  await expect(page).toHaveURL(/\/pdv$/)
  await expect(page.getByRole('region', { name: 'Produtos da venda' }).getByRole('combobox').first().locator('option')).not.toHaveCount(1)

  // The select can initially contain zero options before the catalog request
  // completes. Wait for the exact scoped cache written after the API response.
  await expect.poll(async () => page.evaluate(async () => {
    const { scopedStorageKey } = await import('/src/lib/auth.ts')
    const key = scopedStorageKey('sistemaemgo:productsCache:v2')
    if (!key) return false
    const raw = localStorage.getItem(key)
    if (!raw) return false
    const parsed = JSON.parse(raw) as { savedAt?: number; items?: unknown[] }
    return Number.isFinite(parsed.savedAt) && Array.isArray(parsed.items) && parsed.items.length > 0
  })).toBe(true)

  const cacheKey = await page.evaluate(async () => {
    const auth = await import('/src/lib/auth.ts')
    const key = auth.scopedStorageKey('sistemaemgo:productsCache:v2')
    if (!key) throw new Error('missing catalog cache scope')
    const raw = localStorage.getItem(key)
    if (!raw) throw new Error('catalog cache was not persisted')
    const parsed = JSON.parse(raw) as { savedAt?: number; items?: unknown[] }
    if (!Number.isFinite(parsed.savedAt) || !Array.isArray(parsed.items)) {
      throw new Error('catalog cache is missing freshness metadata')
    }
    return key
  })

  await page.route('**/api/v1/products?**', async (route) => {
    await route.abort('failed')
  })

  await page.reload()
  await expect(page.getByText('Lista de produtos carregada deste dispositivo. Preços e quantidades podem estar desatualizados; serão conferidos ao enviar a venda.')).toBeVisible()
  await expect(page.getByRole('region', { name: 'Produtos da venda' }).getByRole('combobox').first().locator('option')).not.toHaveCount(1)

  await page.evaluate((key) => {
    const parsed = JSON.parse(localStorage.getItem(key) ?? '{}') as {
      savedAt?: number
      items?: unknown[]
    }
    parsed.savedAt = Date.now() - 25 * 60 * 60 * 1000
    localStorage.setItem(key, JSON.stringify(parsed))
  }, cacheKey)

  await page.reload()
  await expect(
    page.getByText('Os produtos salvos neste dispositivo estão indisponíveis ou desatualizados. Conecte-se à internet para continuar.'),
  ).toBeVisible()
  await expect(page.getByRole('region', { name: 'Produtos da venda' }).getByRole('combobox').first().locator('option')).toHaveCount(1)
})


test('product authorization errors never fall back to offline cache', async ({ page }) => {
  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()
  await expect(page).toHaveURL(/\/home$/)

  await page.getByRole('link', { name: 'PDV' }).click()
  await expect(page).toHaveURL(/\/pdv$/)
  await expect(page.getByRole('region', { name: 'Produtos da venda' }).getByRole('combobox').first().locator('option')).not.toHaveCount(1)

  await page.route('**/api/v1/products?**', async (route) => {
    await route.fulfill({
      status: 403,
      contentType: 'application/json',
      body: JSON.stringify({ message: 'permissao revogada' }),
    })
  })

  await page.reload()
  await expect(page.getByText('permissao revogada')).toBeVisible()
  await expect(page.getByRole('region', { name: 'Produtos da venda' }).getByRole('combobox').first().locator('option')).toHaveCount(1)
})

test('expired access token cannot address tenant scoped local storage', async ({ page }) => {
  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()
  await expect(page).toHaveURL(/\/home$/)

  const result = await page.evaluate(async () => {
    const auth = await import('/src/lib/auth.ts')
    const original = auth.getToken()
    const encode = (value: object) =>
      btoa(JSON.stringify(value)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '')
    const expired = `${encode({ alg: 'none', typ: 'JWT' })}.${encode({
      sub: 'expired-user',
      tenant_id: 'expired-tenant',
      exp: Math.floor(Date.now() / 1000) - 60,
    })}.signature`

    auth.setToken(expired)
    const expiredResult = {
      usable: auth.hasUsableAccessToken(),
      scope: auth.getSessionScope(),
      storageKey: auth.scopedStorageKey('test:scope'),
      cashSessionId: auth.getCashSessionId(),
    }
    auth.setToken(original)
    return expiredResult
  })

  expect(result.usable).toBe(false)
  expect(result.scope).toBe('')
  expect(result.storageKey).toBeNull()
  expect(result.cashSessionId).toBe('')
})


test('offline replay respects original intent age and never sends ambiguous legacy sales', async ({ page }) => {
  await page.goto('/login')
  const keys: string[] = []
  await page.route('**/api/v1/sales', async (route) => {
    keys.push(route.request().headers()['idempotency-key'] ?? '')
    await route.fulfill({ status: 201, contentType: 'application/json', body: '{}' })
  })

  const result = await page.evaluate(async () => {
    const auth = await import('/src/lib/auth.ts')
    const queue = await import('/src/lib/offlineQueue.ts')
    const payload = btoa(JSON.stringify({
      sub: 'retention-user', tenant_id: 'retention-tenant',
      exp: Math.floor(Date.now() / 1000) + 3600,
    }))
    auth.setToken('x.' + payload.replaceAll('+', '-').replaceAll('/', '_').replace(/=+$/, '') + '.x')
    const day = 24 * 60 * 60 * 1000
    const now = Date.now()
    const key = auth.scopedStorageKey('sistemaemgo:offlineQueue:v2')
    if (!key) throw new Error('missing queue scope')
    const fixture = (id: string, createdAt: number) => ({
      id, createdAt, method: 'POST', path: '/api/v1/sales',
      body: { cash_session_id: 'original-cash', items: [{ product_id: 'synthetic-product', qty: 1, discount_value: 0, expected_unit_price: 10 }], payments: [{ method: 'pix', amount: 10 }] },
      headers: { 'Idempotency-Key': id }, state: 'attention',
    })
    localStorage.setItem(key, JSON.stringify([
      { ...fixture('too-old', now - 31 * day), intentCreatedAt: now - 31 * day },
      { ...fixture('ambiguous', now - day), lastAttemptAt: now - day },
      { ...fixture('old-pending', now), state: 'pending', intentCreatedAt: now - 28 * day },
      { ...fixture('recent', now - 2 * day), intentCreatedAt: now - 2 * day },
      { ...fixture('future', now + day), intentCreatedAt: now + day },
    ]))
    const blocked = await Promise.all(['too-old', 'ambiguous', 'old-pending', 'future'].map(async (id) => ({
      id, retry: await queue.retryQueueItem(id), rebind: await queue.rebindQueueItemToCashSession(id, 'new-cash'),
    })))
    const recentRetry = await queue.retryQueueItem('recent')
    const recent = queue.getQueueItems().find((item) => item.id === 'recent')
    const originalPreserved = recent?.intentCreatedAt === now - 2 * day
    const flushed = await queue.flushQueue()
    const preserved = queue.getQueueItems().map((item) => ({
      id: item.id, reason: item.attentionReason,
      cash: (item.body as { cash_session_id: string }).cash_session_id,
    }))
    return { blocked, recentRetry, originalPreserved, flushed, preserved }
  })

  expect(result.blocked.every((item) => !item.retry && !item.rebind)).toBe(true)
  expect(result.recentRetry).toBe(true)
  expect(result.originalPreserved).toBe(true)
  expect(result.flushed.ok).toBe(true)
  expect(result.flushed.processed).toBe(1)
  expect(keys).toEqual(['recent'])
  expect(result.preserved).toHaveLength(4)
  expect(result.preserved.every((item) => item.cash === 'original-cash')).toBe(true)
  expect(result.preserved.find((item) => item.id === 'too-old')?.reason).toBe('retention_expired')
  expect(result.preserved.find((item) => item.id === 'old-pending')?.reason).toBe('retention_expired')
  expect(result.preserved.find((item) => item.id === 'ambiguous')?.reason).toBe('retention_unknown')
  expect(result.preserved.find((item) => item.id === 'future')?.reason).toBe('retention_unknown')
})


test('offline sales without a complete price assertion cannot retry, rebind or send', async ({ page }) => {
  await page.goto('/login')
  const keys: string[] = []
  await page.route('**/api/v1/sales', async (route) => {
    keys.push(route.request().headers()['idempotency-key'] ?? '')
    await route.fulfill({ status: 201, contentType: 'application/json', body: '{}' })
  })
  const result = await page.evaluate(async () => {
    const auth = await import('/src/lib/auth.ts')
    const queue = await import('/src/lib/offlineQueue.ts')
    const payload = btoa(JSON.stringify({ sub: 'snapshot-user', tenant_id: 'snapshot-tenant', exp: Math.floor(Date.now() / 1000) + 3600 }))
    auth.setToken('x.' + payload.replaceAll('+', '-').replaceAll('/', '_').replace(/=+$/, '') + '.x')
    const key = auth.scopedStorageKey('sistemaemgo:offlineQueue:v2')
    if (!key) throw new Error('missing queue scope')
    const base = { product_id: 'synthetic-product', qty: 1, discount_value: 0 }
    const valid = { ...base, expected_unit_price: 10 }
    const cases = [
      { id: 'missing', items: [base] },
      { id: 'deprecated', items: [{ ...base, unit_price: 10 }] },
      { id: 'partial', items: [valid, base] },
      { id: 'null', items: [{ ...base, expected_unit_price: null }] },
      { id: 'zero', items: [{ ...base, expected_unit_price: 0 }] },
      { id: 'string', items: [{ ...base, expected_unit_price: '10' }] },
      { id: 'empty', items: [] },
      { id: 'valid', items: [valid] },
    ].map(({ id, items }) => ({
      id, method: 'POST', path: '/api/v1/sales', createdAt: Date.now(), intentCreatedAt: Date.now(),
      state: 'pending', headers: { 'Idempotency-Key': id },
      body: { cash_session_id: 'original-cash', items, payments: [{ method: 'pix', amount: 10 }] },
    }))
    localStorage.setItem(key, JSON.stringify(cases))
    const loaded = queue.getQueueItems()
    const blocked = []
    for (const item of cases.filter(item => item.id !== 'valid')) {
      blocked.push({ id: item.id, retry: await queue.retryQueueItem(item.id), rebind: await queue.rebindQueueItemToCashSession(item.id, 'other-cash') })
    }
    const flushed = await queue.flushQueue()
    const remaining = queue.getQueueItems()
    return {
      loaded: loaded.filter(item => item.id !== 'valid').map(item => ({ state: item.state, reason: item.attentionReason })),
      blocked, flushed,
      preserved: remaining.every(item => {
        const original = cases.find(candidate => candidate.id === item.id)
        return original && JSON.stringify(item.body) === JSON.stringify(original.body) &&
          item.headers?.['Idempotency-Key'] === original.id && item.intentCreatedAt === original.intentCreatedAt &&
          item.state === 'attention' && item.attentionReason === 'price_snapshot_missing'
      }),
      remaining: remaining.length,
    }
  })
  expect(result.loaded).toEqual(Array.from({ length: 7 }, () => ({ state: 'attention', reason: 'price_snapshot_missing' })))
  expect(result.blocked.every(item => !item.retry && !item.rebind)).toBe(true)
  expect(result.flushed.ok).toBe(true)
  expect(result.flushed.processed).toBe(1)
  expect(result.remaining).toBe(7)
  expect(result.preserved).toBe(true)
  expect(keys).toEqual(['valid'])
})
