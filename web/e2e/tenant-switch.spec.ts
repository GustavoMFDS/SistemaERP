import { test, expect } from './fixtures'
import type { BrowserContext, Page } from '@playwright/test'

const sourceTenantID = 'e2e-source-tenant'
const destinationTenantID = 'e2e-destination-tenant'

function decodeClaims(token: string): Record<string, unknown> {
  const payload = token.split('.')[1]
  if (!payload) throw new Error('access token has no payload')
  return JSON.parse(Buffer.from(payload, 'base64url').toString('utf8')) as Record<string, unknown>
}

function unsignedToken(claims: Record<string, unknown>): string {
  return `e2e.${Buffer.from(JSON.stringify(claims)).toString('base64url')}.test`
}

function pendingOfflineQueueLockClientIDs(page: Page): Promise<string[]> {
  return page.evaluate(async () => {
    if (!navigator.locks) return []
    const snapshot = await navigator.locks.query()
    return snapshot.pending
      .filter((lock) => lock.name === 'sistemaemgo:offline-queue:v1')
      .map((lock) => lock.clientId)
  })
}

async function installAuthMocks(context: BrowserContext, waitForSwitch?: () => Promise<void>) {
  const state = { switchCalls: 0 }
  const initialClaims = {
    sub: 'e2e-user', tenant_id: sourceTenantID,
    exp: Math.floor(Date.now() / 1000) + 3600,
    sid: 'e2e-session-family', session_gen: 1, auth_ver: 0,
  }
  const initialToken = unsignedToken(initialClaims)

  await context.route('**/api/v1/**', async (route) => {
    const request = route.request()
    const path = new URL(request.url()).pathname
    if (path === '/api/v1/auth/login') {
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify({
          token: { access_token: initialToken, token_type: 'Bearer', expires_in: 3600 },
          user: { id: initialClaims.sub, email: 'admin@sistema.local', name: 'Admin', roles: [] },
        }),
      })
      return
    }
    if (path === '/api/v1/auth/me' || path === '/api/v1/auth/tenants') {
      const access = request.headers().authorization?.replace(/^Bearer\s+/i, '') ?? ''
      const claims = decodeClaims(access)
      const activeTenantID = String(claims.tenant_id)
      if (path.endsWith('/me')) {
        const isDestination = activeTenantID === destinationTenantID
        await route.fulfill({
          status: 200,
          contentType: 'application/json',
          body: JSON.stringify({
            id: claims.sub, email: 'admin@sistema.local', name: 'Admin',
            tenant_id: activeTenantID,
            roles: [], permissions: isDestination ? ['invoice:read'] : ['sale:write', 'product:read'],
          }),
        })
      } else {
        await route.fulfill({
          status: 200,
          contentType: 'application/json',
          body: JSON.stringify({
            current_tenant_id: activeTenantID,
            items: [
              { id: sourceTenantID, legal_name: 'Empresa Atual' },
              { id: destinationTenantID, legal_name: 'Empresa Destino' },
            ],
          }),
        })
      }
      return
    }
    if (path === '/api/v1/auth/switch-tenant') {
      state.switchCalls += 1
      await waitForSwitch?.()
      const body = request.postDataJSON() as { target_tenant_id?: string }
      const access = request.headers().authorization?.replace(/^Bearer\s+/i, '') ?? ''
      const claims = decodeClaims(access)
      if (body.target_tenant_id !== sourceTenantID && body.target_tenant_id !== destinationTenantID) {
        await route.fulfill({ status: 400, contentType: 'application/json', body: '{"message":"wrong destination"}' })
        return
      }
      const nextClaims = { ...claims, tenant_id: body.target_tenant_id, session_gen: Number(claims.session_gen) + 1 }
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify({ access_token: unsignedToken(nextClaims), tenant_id: body.target_tenant_id }),
      })
      return
    }
    await route.fulfill({ status: 404, contentType: 'application/json', body: '{"message":"not found"}' })
  })
  return state
}

async function login(page: import('@playwright/test').Page) {
  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()
  await expect(page).toHaveURL(/\/home$/)
}

test('tenant switch confirms, updates permissions, and clears access in other tabs', async ({ page, context }) => {
  const state = await installAuthMocks(context)
  await login(page)
  await expect(page.getByRole('link', { name: 'PDV' })).toBeVisible()

  const originalToken = await page.evaluate(async () => (await import('/src/lib/auth.ts')).getToken())
  await page.evaluate(async () => {
    const auth = await import('/src/lib/auth.ts')
    auth.setCashSessionId('source-cash-session')
  })
  const otherTab = await context.newPage()
  await otherTab.goto('/login')
  await otherTab.evaluate(async (token) => {
    const auth = await import('/src/lib/auth.ts')
    auth.setToken(token)
    window.history.pushState({}, '', '/home')
    window.dispatchEvent(new PopStateEvent('popstate'))
  }, originalToken)
  await expect(otherTab).toHaveURL(/\/home$/)
  await expect(otherTab.getByRole('link', { name: 'PDV' })).toBeVisible()

  page.on('dialog', (dialog) => dialog.accept())
  await page.getByLabel('Selecionar empresa').selectOption(destinationTenantID)
  await page.getByRole('button', { name: 'Trocar' }).click()

  await expect(page.getByLabel('Empresa ativa')).toContainText('Empresa Destino')
  await expect(page.getByRole('link', { name: 'PDV' })).toHaveCount(0)
  await page.getByText('Mais áreas do sistema').click()
  await expect(page.getByRole('link', { name: 'Fiscal' })).toBeVisible()
  const destinationCash = await page.evaluate(async () => {
    const auth = await import('/src/lib/auth.ts')
    const current = auth.getCashSessionId()
    auth.setCashSessionId('destination-cash-session')
    return current
  })
  expect(destinationCash).toBe('')

  await page.getByLabel('Selecionar empresa').selectOption(sourceTenantID)
  await page.getByRole('button', { name: 'Trocar' }).click()
  await expect(page.getByLabel('Empresa ativa')).toContainText('Empresa Atual')
  const sourceCash = await page.evaluate(async () => (await import('/src/lib/auth.ts')).getCashSessionId())
  expect(sourceCash).toBe('source-cash-session')
  await expect.poll(() => otherTab.evaluate(async () => (await import('/src/lib/auth.ts')).getToken())).toBe('')
  expect(state.switchCalls).toBe(2)
})

test('tenant switch is blocked by pending, attention, and legacy queue records', async ({ page, context }) => {
  const state = await installAuthMocks(context)
  await login(page)
  const queuedIDs = await page.evaluate(async () => {
    const auth = await import('/src/lib/auth.ts')
    const queue = await import('/src/lib/offlineQueue.ts')
    const pendingID = await queue.enqueueRequest({
      method: 'POST', path: '/api/v1/sales',
      body: { cash_session_id: 'queue-guard-cash', items: [{ product_id: 'synthetic-product', qty: 1, discount_value: 0, expected_unit_price: 10 }], payments: [{ method: 'pix', amount: 10 }] },
    })
    const attentionID = await queue.enqueueRequest({
      method: 'POST', path: '/api/v1/sales',
      body: { cash_session_id: 'queue-guard-cash', items: [{ product_id: 'synthetic-product', qty: 1, discount_value: 0, expected_unit_price: 10 }], payments: [{ method: 'pix', amount: 10 }] },
    })
    const key = auth.scopedStorageKey('sistemaemgo:offlineQueue:v2')
    if (!key) throw new Error('queue scope missing')
    const records = JSON.parse(localStorage.getItem(key) ?? '[]') as Array<{ id: string; state?: string; attentionReason?: string }>
    const attention = records.find((item) => item.id === attentionID)
    if (!attention) throw new Error('attention record missing')
    attention.state = 'attention'
    attention.attentionReason = 'request_rejected'
    localStorage.setItem(key, JSON.stringify(records))
    localStorage.setItem('sistemaemgo:offlineQueue:v1', JSON.stringify([{
      id: 'legacy-e2e', createdAt: Date.now(), method: 'POST', path: '/api/v1/sales', body: {},
    }]))
    return [pendingID, attentionID]
  })

  page.on('dialog', (dialog) => dialog.accept())
  await page.getByLabel('Selecionar empresa').selectOption(destinationTenantID)
  await page.getByRole('button', { name: 'Trocar' }).click()
  await expect(page.getByRole('alert')).toContainText('2 registro(s) na fila atual e 1 registro(s) legado(s)')
  expect(state.switchCalls).toBe(0)

  await page.evaluate(async (ids) => {
    const queue = await import('/src/lib/offlineQueue.ts')
    await Promise.all(ids.map((id) => queue.discardQueueItem(id)))
    await queue.discardLegacyQueue()
  }, queuedIDs)
})

test('tenant switch rechecks a queue mutation waiting in another tab', async ({ page, context }) => {
  const state = await installAuthMocks(context)
  await login(page)
  const accessToken = await page.evaluate(async () => (await import('/src/lib/auth.ts')).getToken())
  const writer = await context.newPage()
  await writer.goto('/login')
  await writer.evaluate(async (token) => {
    const auth = await import('/src/lib/auth.ts')
    auth.setToken(token)
  }, accessToken)

  const holdClientID = await writer.evaluate(async () => {
    const queue = await import('/src/lib/offlineQueue.ts')
    const state = window as Window & {
      __queueHoldRelease?: () => void
      __queueHoldReady?: () => void
      __queueHold?: Promise<void>
      __queueHoldClientID?: string
    }
    let signalReady!: () => void
    const ready = new Promise<void>((resolve) => { signalReady = resolve })
    state.__queueHoldReady = signalReady
    state.__queueHold = queue.withOfflineQueueLock(async () => {
      const held = (await navigator.locks.query()).held.find((lock) => lock.name === 'sistemaemgo:offline-queue:v1')
      if (!held) throw new Error('offline queue lock was not held')
      state.__queueHoldClientID = held.clientId
      localStorage.setItem('e2e:queue-lock-ready', 'held')
      state.__queueHoldReady?.()
      await new Promise<void>((resolve) => { state.__queueHoldRelease = resolve })
    })
    await ready
    return state.__queueHoldClientID ?? ''
  })
  expect(holdClientID).not.toBe('')

  const pendingMutation = await writer.evaluate(async () => {
    const queue = await import('/src/lib/offlineQueue.ts')
    const state = window as Window & { __queueMutation?: Promise<string> }
    state.__queueMutation = queue.enqueueRequest({
      method: 'POST', path: '/api/v1/sales',
      body: { cash_session_id: 'cross-tab-guard-cash', items: [{ product_id: 'synthetic-product', qty: 1, discount_value: 0, expected_unit_price: 10 }], payments: [{ method: 'pix', amount: 10 }] },
    })
    return true
  })
  expect(pendingMutation).toBe(true)
  // Wait until WebKit exposes the writer's request before queuing the switch.
  await expect.poll(() => pendingOfflineQueueLockClientIDs(writer)).toEqual([holdClientID])

  page.on('dialog', (dialog) => dialog.accept())
  await page.getByLabel('Selecionar empresa').selectOption(destinationTenantID)
  await page.getByRole('button', { name: 'Trocar' }).click()
  await expect(page.getByRole('alert')).toContainText('operação da fila em andamento')
  expect(state.switchCalls).toBe(0)

  await writer.evaluate(() => {
    const state = window as Window & { __queueHoldRelease?: () => void }
    state.__queueHoldRelease?.()
  })
  const queuedID = await writer.evaluate(async () => {
    const state = window as Window & { __queueMutation?: Promise<string> }
    return state.__queueMutation
  })
  // A retry must also reject the persisted item after the writer releases the lock.
  await page.getByRole('button', { name: 'Trocar' }).click()
  await expect(page.getByRole('alert')).toContainText('1 registro(s) na fila atual')
  const writerQueueCount = await writer.evaluate(async () => (await import('/src/lib/offlineQueue.ts')).getQueueCount())
  const switcherQueueCount = await page.evaluate(async () => (await import('/src/lib/offlineQueue.ts')).getQueueCount())
  console.log(`[tenant-switch queue] writer=${writerQueueCount} switcher=${switcherQueueCount} switchCalls=${state.switchCalls}`)
  expect(writerQueueCount).toBe(1)
  expect(switcherQueueCount).toBe(1)
  expect(state.switchCalls).toBe(0)

  await writer.evaluate(async (id) => {
    const queue = await import('/src/lib/offlineQueue.ts')
    await queue.discardQueueItem(id)
  }, queuedID)
  await writer.close()
})

test('a queued source sale stays out of the destination when a switch finishes first', async ({ page, context }) => {
  let finishSwitch!: () => void
  const responseGate = new Promise<void>((resolve) => { finishSwitch = resolve })
  const state = await installAuthMocks(context, () => responseGate)
  await login(page)
  page.on('dialog', (dialog) => dialog.accept())
  await page.getByLabel('Selecionar empresa').selectOption(destinationTenantID)
  await page.getByRole('button', { name: 'Trocar' }).click()
  await expect.poll(() => state.switchCalls).toBe(1)

  const sale = page.evaluate(async () => {
    const queue = await import('/src/lib/offlineQueue.ts')
    try {
      await queue.enqueueRequest({ method: 'POST', path: '/api/v1/sales', body: { cash_session_id: 'source-cash' } })
      return 'saved'
    } catch (error) {
      return String(error)
    }
  })
  try {
    await expect.poll(async () => (await pendingOfflineQueueLockClientIDs(page)).length).toBe(1)
  } finally {
    finishSwitch()
  }
  expect(await sale).toContain('A sessão mudou')
  await expect(page.getByLabel('Empresa ativa')).toContainText('Empresa Destino')
  expect(await page.evaluate(async () => (await import('/src/lib/offlineQueue.ts')).getQueueCount())).toBe(0)
})

test('refresh backend outage leaves current access state intact', async ({ page, context }) => {
  await installAuthMocks(context)
  await login(page)
  await context.route('**/api/v1/auth/refresh', async (route) => {
    await route.fulfill({ status: 503, contentType: 'application/json', body: '{"message":"unavailable"}' })
  })
  await context.route('**/api/v1/session-expired-fixture', async (route) => {
    await route.fulfill({ status: 401, contentType: 'application/json', body: '{"message":"expired"}' })
  })

  const preserved = await page.evaluate(async () => {
    const auth = await import('/src/lib/auth.ts')
    const api = await import('/src/lib/api.ts')
    const before = auth.getToken()
    await api.apiJson('/api/v1/session-expired-fixture').catch(() => undefined)
    return auth.getToken() === before
  })
  expect(preserved).toBe(true)
})

test('switch backend outage leaves current access state intact', async ({ page, context }) => {
  const state = await installAuthMocks(context)
  await login(page)
  const before = await page.evaluate(async () => (await import('/src/lib/auth.ts')).getToken())
  await context.route('**/api/v1/auth/switch-tenant', async (route) => {
    await route.fulfill({ status: 503, contentType: 'application/json', body: '{"message":"unavailable"}' })
  })

  page.on('dialog', (dialog) => dialog.accept())
  await page.getByLabel('Selecionar empresa').selectOption(destinationTenantID)
  await page.getByRole('button', { name: 'Trocar' }).click()
  await expect(page.getByRole('alert')).toContainText('unavailable')
  const after = await page.evaluate(async () => (await import('/src/lib/auth.ts')).getToken())
  expect(after).toBe(before)
  expect(state.switchCalls).toBe(0)
})

test('tenant switch fails closed when cross-tab locks are unavailable', async ({ page, context }) => {
  await context.addInitScript(() => {
    Object.defineProperty(Navigator.prototype, 'locks', { configurable: true, value: undefined })
  })
  const state = await installAuthMocks(context)
  await login(page)

  page.on('dialog', (dialog) => dialog.accept())
  await page.getByLabel('Selecionar empresa').selectOption(destinationTenantID)
  await page.getByRole('button', { name: 'Trocar' }).click()
  await expect(page.getByRole('alert')).toContainText('não permite sincronizar a fila entre abas')
  expect(state.switchCalls).toBe(0)
})
