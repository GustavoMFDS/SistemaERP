import { expect, test } from '@playwright/test'

test('price drift quarantines the exact queued payment and blocks retry and rebind', async ({ page }) => {
  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()
  await expect(page).toHaveURL(/\/home$/)
  let posts = 0
  await page.route('**/api/v1/sales', async (route) => {
    if (route.request().method() !== 'POST') return route.continue()
    posts++
    await route.fulfill({ status: 409, json: { code: 'price_changed', message: 'preco do produto mudou' } })
  })
  const result = await page.evaluate(async () => {
    const queue = await import('/src/lib/offlineQueue.ts')
    const key = crypto.randomUUID()
    const body = {
      cash_session_id: crypto.randomUUID(), customer_id: null, discount_value: 0,
      items: [{ product_id: crypto.randomUUID(), qty: 1, discount_value: 0, expected_unit_price: 10 }],
      payments: [{ method: 'pix', amount: 10 }],
    }
    const id = await queue.enqueueRequest({ method: 'POST', path: '/api/v1/sales', body, headers: { 'Idempotency-Key': key } })
    try {
      await queue.flushQueue()
      const before = queue.getQueueItems().find(item => item.id === id)
      const retry = await queue.retryQueueItem(id)
      const rebind = await queue.rebindQueueItemToCashSession(id, crypto.randomUUID())
      await queue.flushQueue()
      const after = queue.getQueueItems().find(item => item.id === id)
      return { retry, rebind, reason: after?.attentionReason, state: after?.state,
        unchanged: JSON.stringify(before) === JSON.stringify(after),
        bodyUnchanged: JSON.stringify(after?.body) === JSON.stringify(body),
        keyUnchanged: after?.headers?.['Idempotency-Key'] === key }
    } finally {
      await queue.discardQueueItem(id)
    }
  })
  expect(result).toEqual({ retry: false, rebind: false, reason: 'price_changed', state: 'attention',
    unchanged: true, bodyUnchanged: true, keyUnchanged: true })
  expect(posts).toBe(1)
})
