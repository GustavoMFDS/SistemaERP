import { cashTest as test, expect } from './fixtures'

async function login(page: import('@playwright/test').Page) {
  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()
  await expect(page).toHaveURL(/\/home$/)
}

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

test('double finalize intent produces only one sale request', async ({ page }) => {
  await login(page)

  const before = await page.evaluate(async () => {
    const { apiJson } = await import('/src/lib/api.ts')
    return apiJson<{ total: number }>('/api/v1/sales?limit=200&offset=0')
  })

  await page.getByRole('link', { name: 'PDV' }).click()
  await page.getByRole('button', { name: 'Abrir' }).click()
  await expect(page.getByRole('heading', { name: 'Caixa aberto' })).toBeVisible()
  await page.getByRole('region', { name: 'Produtos da venda' }).getByRole('combobox').first().selectOption({ index: 1 })
  await page.getByRole('button', { name: 'Adicionar', exact: true }).click()

  let salePosts = 0
  const keys: string[] = []
  await page.route('**/api/v1/sales', async (route) => {
    if (route.request().method() !== 'POST') {
      await route.continue()
      return
    }
    salePosts += 1
    keys.push(route.request().headers()['idempotency-key'] ?? '')
    await new Promise((resolve) => setTimeout(resolve, 400))
    await route.continue()
  })

  await page.getByRole('checkbox', { name: 'Confirmei que o Pix foi recebido.' }).check()
  const finalizeButton = page.getByRole('button', { name: 'Finalizar venda' })
  await expect(finalizeButton).toBeEnabled({ timeout: 10000 })
  const saleResponsePromise = page.waitForResponse(
    (response) => new URL(response.url()).pathname === '/api/v1/sales' && response.request().method() === 'POST',
    { timeout: 15000 },
  )
  await finalizeButton.evaluate((element) => {
    const button = element as HTMLButtonElement
    button.click()
    button.click()
  })

  const saleResponse = await saleResponsePromise
  if (!saleResponse.ok()) {
    const responseBody = await saleResponse.text()
    throw new Error(`Sale POST failed (${saleResponse.status()}): ${responseBody.slice(0, 500)}`)
  }
  await expect(page.getByText(/Venda finalizada:/)).toBeVisible({ timeout: 10000 })
  expect(salePosts).toBe(1)
  expect(keys).toHaveLength(1)
  expect(keys[0]).not.toBe('')

  const after = await page.evaluate(async () => {
    const { apiJson } = await import('/src/lib/api.ts')
    return apiJson<{ total: number }>('/api/v1/sales?limit=200&offset=0')
  })
  expect(after.total).toBe(before.total + 1)

  await page.getByRole('button', { name: 'Fechar caixa' }).click()
  await waitForCashClosed(page)
})

test('rebinding an already committed sale with price assertion preserves key and cannot duplicate it', async ({
  page,
}) => {
  await login(page)

  const result = await page.evaluate(async () => {
    const { apiJson } = await import('/src/lib/api.ts')
    const auth = await import('/src/lib/auth.ts')
    const queue = await import('/src/lib/offlineQueue.ts')

    const before = await apiJson<{ total: number }>('/api/v1/sales?limit=200&offset=0')
    const products = await apiJson<{
      items: Array<{ id: string; active: boolean; price_cash: number }>
    }>('/api/v1/products?limit=200&offset=0')
    const product = products.items.find((item) => item.active)
    if (!product) throw new Error('seeded product missing')

    const firstCash = await apiJson<{ id: string }>('/api/v1/cash/sessions/open', {
      method: 'POST',
      body: { opening_amount: 0, notes: 'round4 original cash' },
    })

    const originalKey = `legacy-committed-${crypto.randomUUID()}`
    const originalBody = {
      cash_session_id: firstCash.id,
      customer_id: null,
      discount_value: 0,
      items: [{ product_id: product.id, qty: 1, discount_value: 0, expected_unit_price: product.price_cash }],
      payments: [{ method: 'cash', amount: product.price_cash }],
    }
    const sale = await apiJson<{ id: string }>('/api/v1/sales', {
      method: 'POST',
      headers: { 'Idempotency-Key': originalKey },
      body: originalBody,
    })
    await apiJson(`/api/v1/sales/${sale.id}/cancel`, {
      method: 'POST',
      body: { reason: 'round4 pre-close cleanup' },
    })
    await apiJson(`/api/v1/cash/sessions/${firstCash.id}/close`, {
      method: 'POST',
      body: { closing_amount: 0, notes: 'round4 original close' },
    })

    const secondCash = await apiJson<{ id: string }>('/api/v1/cash/sessions/open', {
      method: 'POST',
      body: { opening_amount: 0, notes: 'round4 rebind cash' },
    })

    const itemID = await queue.enqueueRequest({
      method: 'POST',
      path: '/api/v1/sales',
      body: originalBody,
      headers: { 'Idempotency-Key': originalKey },
    })

    const storageKey = auth.scopedStorageKey('sistemaemgo:offlineQueue:v2')
    if (!storageKey) throw new Error('queue storage key missing')
    const stored = JSON.parse(localStorage.getItem(storageKey) ?? '[]') as Array<{
      id: string
      state?: string
      attentionReason?: string
      headers?: Record<string, string>
      body?: { cash_session_id?: string }
    }>
    const item = stored.find((candidate) => candidate.id === itemID)
    if (!item) throw new Error('queued item missing')
    item.state = 'attention'
    item.attentionReason = 'legacy_migration'
    localStorage.setItem(storageKey, JSON.stringify(stored))

    if (!await queue.rebindQueueItemToCashSession(itemID, secondCash.id)) {
      throw new Error('rebind failed')
    }

    const rebound = queue.getQueueItems().find((candidate) => candidate.id === itemID)
    const preservedKey = rebound?.headers?.['Idempotency-Key'] ?? ''
    const reboundCash =
      rebound?.body && typeof rebound.body === 'object'
        ? (rebound.body as { cash_session_id?: string }).cash_session_id
        : undefined

    const flushed = await queue.flushQueue()
    const after = await apiJson<{ total: number }>('/api/v1/sales?limit=200&offset=0')

    await queue.discardQueueItem(itemID)
    await apiJson(`/api/v1/cash/sessions/${secondCash.id}/close`, {
      method: 'POST',
      body: { closing_amount: 0, notes: 'round4 cleanup' },
    })

    return {
      beforeTotal: before.total,
      afterTotal: after.total,
      originalKey,
      preservedKey,
      reboundCash,
      secondCashID: secondCash.id,
      flushAttention: flushed.attention,
    }
  })

  expect(result.preservedKey).toBe(result.originalKey)
  expect(result.reboundCash).toBe(result.secondCashID)
  expect(result.afterTotal).toBe(result.beforeTotal + 1)
  expect(result.flushAttention).toBeGreaterThanOrEqual(1)
})

test('network failure during logout does not pretend the HttpOnly session was revoked', async ({
  page,
}) => {
  await login(page)

  await page.getByRole('link', { name: 'PDV' }).click()
  await page.getByRole('region', { name: 'Produtos da venda' }).getByRole('combobox').first().selectOption({ index: 1 })
  await page.getByRole('button', { name: 'Adicionar', exact: true }).click()
  await page.getByRole('button', { name: 'Suspender' }).click()
  const suspendedBefore = await page.evaluate(async () => {
    const { getSuspendedCarts } = await import('/src/lib/suspendedCart.ts')
    return getSuspendedCarts().length
  })
  expect(suspendedBefore).toBe(1)

  await page.route('**/api/v1/auth/logout', async (route) => {
    await route.abort('failed')
  })

  await page.getByRole('button', { name: 'Sair' }).click()
  await expect(page).toHaveURL(/\/pdv$/)
  await expect(page.getByText(/Não foi possível confirmar a saída com segurança/)).toBeVisible()

  const suspendedAfterFailure = await page.evaluate(async () => {
    const { getSuspendedCarts } = await import('/src/lib/suspendedCart.ts')
    return getSuspendedCarts().length
  })
  expect(suspendedAfterFailure).toBe(1)

  await page.unroute('**/api/v1/auth/logout')
  await page.getByRole('button', { name: 'Sair' }).click()
  await expect(page).toHaveURL(/\/login$/)

  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()
  await expect(page).toHaveURL(/\/home$/)
  const suspendedAfterSuccess = await page.evaluate(async () => {
    const { getSuspendedCarts } = await import('/src/lib/suspendedCart.ts')
    return getSuspendedCarts().length
  })
  expect(suspendedAfterSuccess).toBe(1)

})


test('logout is blocked while offline finalized sales are preserved', async ({ page }) => {
  await login(page)

  const queuedId = await page.evaluate(async () => {
    const queue = await import('/src/lib/offlineQueue.ts')
    return await queue.enqueueRequest({
      method: 'POST',
      path: '/api/v1/sales',
      body: {
        cash_session_id: 'e2e-offline-cash-placeholder',
        customer_id: null,
        discount_value: 0,
        items: [{ product_id: 'e2e-product-placeholder', qty: 1, discount_value: 0 }],
        payments: [{ method: 'pix', amount: 1 }],
      },
      headers: { 'Idempotency-Key': crypto.randomUUID() },
    })
  })

  let logoutCalls = 0
  await page.route('**/api/v1/auth/logout', async (route) => {
    logoutCalls += 1
    await route.continue()
  })

  await page.getByRole('button', { name: 'Sair' }).click()
  await expect(page).toHaveURL(/\/home$/)
  await expect(
    page.getByText(/1 venda.*guardada.*neste dispositivo/),
  ).toBeVisible()
  expect(logoutCalls).toBe(0)

  await page.evaluate(async (id) => {
    const queue = await import('/src/lib/offlineQueue.ts')
    if (!await queue.discardQueueItem(id)) throw new Error('queued item was not discarded')
  }, queuedId)

  await page.getByRole('button', { name: 'Sair' }).click()
  await expect(page).toHaveURL(/\/login$/)
  expect(logoutCalls).toBe(1)
})


test('legacy offline queue blocks cash close until explicitly reviewed', async ({ page }) => {
  await login(page)

  await page.getByRole('link', { name: 'PDV' }).click()
  await page.getByRole('button', { name: 'Abrir' }).click()

  let cashSessionId = ''
  await expect
    .poll(async () => {
      cashSessionId = await page.evaluate(async () => {
        const { getCashSessionId } = await import('/src/lib/auth.ts')
        return getCashSessionId()
      })
      return cashSessionId
    })
    .not.toBe('')

  await page.evaluate((cashId) => {
    localStorage.setItem(
      'sistemaemgo:offlineQueue:v1',
      JSON.stringify([
        {
          id: 'legacy-close-guard',
          createdAt: Date.now(),
          method: 'POST',
          path: '/api/v1/sales',
          body: {
            cash_session_id: cashId,
            customer_id: null,
            discount_value: 0,
            items: [],
            payments: [],
          },
          headers: { 'Idempotency-Key': 'legacy-close-guard' },
        },
      ]),
    )
  }, cashSessionId)

  await page.getByRole('button', { name: 'Fechar caixa' }).click()
  await expect(page.getByText(/registro\(s\) de uma versão anterior aguardando revisão/)).toBeVisible()
  await expect(page.getByRole('heading', { name: 'Vendas antigas precisam de revisão' })).toBeVisible()
  await expect(page.getByRole('button', { name: 'Descartar registros antigos' })).toBeVisible()

  const stillOpen = await page.evaluate(async () => {
    const { getCashSessionId } = await import('/src/lib/auth.ts')
    return getCashSessionId()
  })
  expect(stillOpen).toBe(cashSessionId)

  await page.evaluate(async () => {
    const { discardLegacyQueue } = await import('/src/lib/offlineQueue.ts')
    await discardLegacyQueue()
  })

  await page.getByRole('button', { name: 'Fechar caixa' }).click()
  await waitForCashClosed(page)
})


test('logout is blocked while legacy offline work is unresolved', async ({ page }) => {
  await login(page)

  await page.evaluate(() => {
    localStorage.setItem(
      'sistemaemgo:offlineQueue:v1',
      JSON.stringify([
        {
          id: 'legacy-logout-guard',
          createdAt: Date.now(),
          method: 'POST',
          path: '/api/v1/sales',
          body: {
            cash_session_id: 'legacy-unscoped-cash',
            customer_id: null,
            discount_value: 0,
            items: [],
            payments: [],
          },
          headers: { 'Idempotency-Key': 'legacy-logout-guard' },
        },
      ]),
    )
  })

  let logoutCalls = 0
  await page.route('**/api/v1/auth/logout', async (route) => {
    logoutCalls += 1
    await route.continue()
  })

  await page.getByRole('button', { name: 'Sair' }).click()
  await expect(page).toHaveURL(/\/home$/)
  await expect(page.getByText(/1 registro.*antigo.*neste dispositivo/)).toBeVisible()
  expect(logoutCalls).toBe(0)

  await page.evaluate(async () => {
    const { discardLegacyQueue } = await import('/src/lib/offlineQueue.ts')
    await discardLegacyQueue()
  })

  await page.getByRole('button', { name: 'Sair' }).click()
  await expect(page).toHaveURL(/\/login$/)
  expect(logoutCalls).toBe(1)
})


test('account logout preserves foreign queues and recovery records, blocks other company pending data', async ({ page }) => {
  await login(page)
  const fixture = await page.evaluate(async () => {
    const auth = await import('/src/lib/auth.ts')
    const scope = auth.getSessionScope()
    const [tenant, user] = scope.split(':')
    if (!tenant || !user) throw new Error('missing authenticated scope')
    const alternate = crypto.randomUUID()
    const foreign = crypto.randomUUID()
    const key = (namespace: string, company: string, account: string) =>
      namespace + ':' + encodeURIComponent(company + ':' + account)
    const queue = 'sistemaemgo:offlineQueue:v2'
    const products = 'sistemaemgo:productsCache:v2'
    const cash = 'sistemaemgo:cashSession:v2'
    const own = [key(products, tenant, user), key(products, alternate, user), key(cash, tenant, user), key(cash, alternate, user), key(queue, tenant, user), key(queue, alternate, user)]
    const other = [key(products, tenant, foreign), key(cash, tenant, foreign), key(queue, tenant, foreign)]
    const recovery = ['sistemaemgo:suspendedCarts:v1', 'sistemaemgo:pendingOpeningStock:v1', 'sistemaemgo:pendingProductImport:v1'].map(namespace => key(namespace, alternate, user))
    const pending = own[5]
    for (const k of [...own, ...other, ...recovery]) localStorage.setItem(k, k.startsWith(queue + ':') ? '[]' : 'synthetic')
    localStorage.setItem(other[2], '[{"foreign":true}]')
    localStorage.setItem(pending, 'unreadable synthetic queue')
    return { own, other, recovery, pending }
  })
  let logoutCalls = 0
  await page.route('**/api/v1/auth/logout', async (route) => {
    logoutCalls++
    await route.continue()
  })
  await page.getByRole('button', { name: 'Sair', exact: true }).click()
  await expect(page.getByText(/1 venda.*guardada.*neste dispositivo/)).toBeVisible()
  expect(logoutCalls).toBe(0)
  expect(await page.evaluate(key => localStorage.getItem(key), fixture.pending)).toBe('unreadable synthetic queue')
  await page.evaluate(key => localStorage.setItem(key, '[{"id":"synthetic-pending"}]'), fixture.pending)
  await page.getByRole('button', { name: 'Sair', exact: true }).click()
  await expect(page.getByText(/1 venda.*guardada.*neste dispositivo/)).toBeVisible()
  await expect(page.getByRole('button', { name: 'Sair', exact: true })).toBeEnabled()
  expect(logoutCalls).toBe(0)
  await expect(page).toHaveURL(/\/home$/)
  expect(await page.evaluate(key => localStorage.getItem(key), fixture.pending)).toBe('[{"id":"synthetic-pending"}]')
  // Explicit synthetic fixture reconciliation only; never auto-discard real data.
  await page.evaluate(key => localStorage.setItem(key, '[]'), fixture.pending)
  await page.getByRole('button', { name: 'Sair', exact: true }).click()
  await expect(page).toHaveURL(/\/login$/)
  expect(logoutCalls).toBe(1)
  const remaining = await page.evaluate(({ own, other, recovery }) => ({
    own: own.map(key => localStorage.getItem(key)),
    other: other.map(key => localStorage.getItem(key)),
    recovery: recovery.map(key => localStorage.getItem(key)),
  }), fixture)
  expect(remaining.own).toEqual(fixture.own.map(() => null))
  expect(remaining.other).toEqual(['synthetic', 'synthetic', '[{"foreign":true}]'])
  expect(remaining.recovery).toEqual(['synthetic', 'synthetic', 'synthetic'])
})


test('logout preserves queue changed while server revocation is in flight', async ({ page }) => {
  await login(page)
  const fixture = await page.evaluate(async () => {
    const { getSessionScope } = await import('/src/lib/auth.ts')
    const [tenant, user] = getSessionScope().split(':')
    if (!tenant || !user) throw new Error('missing authenticated scope')
    const key = (company: string) => 'sistemaemgo:offlineQueue:v2:' + encodeURIComponent(company + ':' + user)
    const changed = key(tenant)
    const unreadable = key(crypto.randomUUID())
    const unchanged = key(crypto.randomUUID())
    for (const k of [changed, unreadable, unchanged]) localStorage.setItem(k, '[]')
    const raw = JSON.stringify([{
      id: crypto.randomUUID(),
      createdAt: Date.now(),
      method: 'POST',
      path: '/api/v1/sales',
      state: 'attention',
      attentionReason: 'retention_unknown',
      body: { synthetic: true },
    }])
    return { changed, unreadable, unchanged, raw }
  })
  let logoutCalls = 0
  await page.route('**/api/v1/auth/logout', async (route) => {
    logoutCalls++
    // Simulate a legacy writer that ignores the queue lock after the empty
    // snapshot has been read. Do not enqueue or replay any actual sale.
    await page.evaluate(({ changed, unreadable, raw }) => {
      localStorage.setItem(changed, raw)
      localStorage.setItem(unreadable, 'unreadable synthetic queue')
    }, fixture)
    await route.continue()
  })
  await page.getByRole('button', { name: 'Sair', exact: true }).click()
  await expect(page).toHaveURL(/\/login$/)
  expect(logoutCalls).toBe(1)
  const remaining = await page.evaluate(({ changed, unreadable, unchanged }) => [
    localStorage.getItem(changed),
    localStorage.getItem(unreadable),
    localStorage.getItem(unchanged),
  ], fixture)
  expect(remaining).toEqual([fixture.raw, 'unreadable synthetic queue', null])
})


test('account logout treats blank queues as empty but refuses nonblank malformed records', async ({ page }) => {
  await login(page)
  const fixture = await page.evaluate(async () => {
    const { getSessionScope } = await import('/src/lib/auth.ts')
    const queue = await import('/src/lib/offlineQueue.ts')
    const [tenant, user] = getSessionScope().split(':')
    if (!tenant || !user) throw new Error('missing authenticated scope')
    const key = (company: string) => 'sistemaemgo:offlineQueue:v2:' + encodeURIComponent(company + ':' + user)
    const current = key(tenant)
    const alternate = key(crypto.randomUUID())
    const malformed = key(crypto.randomUUID())
    localStorage.setItem(current, '')
    localStorage.setItem(alternate, '  \t\n  ')
    localStorage.setItem(malformed, 'null')
    return {
      current, alternate, malformed,
      currentTotal: queue.getQueueSummary().total,
      accountTotal: queue.accountQueueLogoutState().total,
    }
  })
  expect(fixture.currentTotal).toBe(0)
  expect(fixture.accountTotal).toBe(1)
  let logoutCalls = 0
  await page.route('**/api/v1/auth/logout', async (route) => {
    logoutCalls++
    await route.continue()
  })
  await page.getByRole('button', { name: 'Sair', exact: true }).click()
  await expect(page.getByText(/1 venda.*guardada.*neste dispositivo/)).toBeVisible()
  expect(logoutCalls).toBe(0)
  expect(await page.evaluate(key => localStorage.getItem(key), fixture.malformed)).toBe('null')
  // Resolve the deliberately malformed synthetic fixture explicitly.
  await page.evaluate(key => localStorage.setItem(key, '[]'), fixture.malformed)
  await page.getByRole('button', { name: 'Sair', exact: true }).click()
  await expect(page).toHaveURL(/\/login$/)
  expect(logoutCalls).toBe(1)
  expect(await page.evaluate(({ current, alternate, malformed }) =>
    [current, alternate, malformed].map(key => localStorage.getItem(key)), fixture)).toEqual([null, null, null])
})
