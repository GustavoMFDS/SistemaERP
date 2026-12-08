import { expect, test } from '@playwright/test'

async function login(page: import('@playwright/test').Page) {
  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()
  await expect(page).toHaveURL(/\/home$/)
}

test('retail modules reject malformed UUIDs before database access', async ({ page }) => {
  await login(page)

  const statuses = await page.evaluate(async () => {
    const { APIError, apiJson } = await import('/src/lib/api.ts')

    const statusFor = async (
      path: string,
      init?: { method?: string; headers?: Record<string, string>; body?: unknown },
    ) => {
      try {
        await apiJson(path, init)
        return 200
      } catch (error) {
        if (error instanceof APIError) return error.status
        throw error
      }
    }

    return {
      productGet: await statusFor('/api/v1/products/not-a-uuid'),
      productUpdate: await statusFor('/api/v1/products/not-a-uuid', { method: 'PUT', body: {} }),
      saleGet: await statusFor('/api/v1/sales/not-a-uuid'),
      saleCancel: await statusFor('/api/v1/sales/not-a-uuid/cancel', { method: 'POST', body: { reason: 'synthetic boundary' } }),
      cashMovement: await statusFor('/api/v1/cash/sessions/not-a-uuid/movements', {
        method: 'POST',
        headers: { 'Idempotency-Key': crypto.randomUUID() },
        body: { movement_type: 'supply', amount: 1, notes: null },
      }),
      cashClose: await statusFor('/api/v1/cash/sessions/not-a-uuid/close', { method: 'POST', body: { closing_amount: 0, notes: null } }),
      purchaseGet: await statusFor('/api/v1/purchases/not-a-uuid'),
      returnsFilter: await statusFor('/api/v1/returns?sale_id=not-a-uuid&limit=1&offset=0'),
      reconcilePayment: await statusFor('/api/v1/finance/payments/not-a-uuid/reconcile', {
        method: 'POST',
        headers: { 'Idempotency-Key': crypto.randomUUID() },
        body: {
          received_amount: 10,
          fee_amount: 0,
          provider: 'e2e',
          external_ref: crypto.randomUUID(),
          notes: null,
        },
      }),
      settleRefund: await statusFor('/api/v1/finance/returns/not-a-uuid/refunds', {
        method: 'POST',
        headers: { 'Idempotency-Key': crypto.randomUUID() },
        body: {
          method: 'pix',
          amount: 10,
          provider: 'e2e',
          external_ref: crypto.randomUUID(),
          cash_session_id: null,
          notes: null,
        },
      }),
    }
  })

  expect(statuses.productGet).toBe(422)
  expect(statuses.productUpdate).toBe(422)
  expect(statuses.saleGet).toBe(422)
  expect(statuses.saleCancel).toBe(422)
  expect(statuses.cashMovement).toBe(422)
  expect(statuses.cashClose).toBe(422)
  expect(statuses.purchaseGet).toBe(422)
  expect(statuses.returnsFilter).toBe(422)
  expect(statuses.reconcilePayment).toBe(422)
  expect(statuses.settleRefund).toBe(422)
})
