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

    const validID = crypto.randomUUID()
    const sale = {
      cash_session_id: validID,
      customer_id: null as string | null,
      discount_value: 0,
      items: [{ product_id: validID, qty: 1, discount_value: 0 }],
      payments: [{ method: 'cash', amount: 1 }],
    }
    const postSale = (body: typeof sale) => statusFor('/api/v1/sales', {
      method: 'POST', headers: { 'Idempotency-Key': crypto.randomUUID() }, body,
    })
    return {
      saleBadCash: await postSale({ ...sale, cash_session_id: 'not-a-uuid' }),
      saleBadCustomer: await postSale({ ...sale, customer_id: 'not-a-uuid' }),
      saleBadProduct: await postSale({ ...sale, items: [{ ...sale.items[0], product_id: 'not-a-uuid' }] }),
      inventoryQuery: await statusFor('/api/v1/inventory/movements?product_id=not-a-uuid'),
      inventoryAdjust: await statusFor('/api/v1/inventory/adjust', {
        method: 'POST', body: { product_id: 'not-a-uuid', delta: 1, reason: 'synthetic boundary', type: 'adjustment' },
      }),
      fiscalGenerate: await statusFor('/api/v1/fiscal/nfe/xml', { method: 'POST', body: { sale_id: 'not-a-uuid' } }),
      fiscalDownload: await statusFor('/api/v1/fiscal/nfe/xml/not-a-uuid/download'),
      financeBadFrom: await statusFor('/api/v1/finance/dashboard?from=not-a-date&to=2026-09-25'),
      financeReverseRange: await statusFor('/api/v1/finance/dashboard?from=2026-09-26&to=2026-09-25'),
      missingConsent: await statusFor('/api/v1/privacy/consents', {
        method: 'POST', body: { subject_type: 'user', subject_id: crypto.randomUUID(), purpose: 'synthetic boundary', consent_text_version: 'v1', source: 'e2e' },
      }),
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

  expect(statuses.saleBadCash).toBe(422)
  expect(statuses.saleBadCustomer).toBe(422)
  expect(statuses.saleBadProduct).toBe(422)
  expect(statuses.inventoryQuery).toBe(422)
  expect(statuses.inventoryAdjust).toBe(422)
  expect(statuses.fiscalGenerate).toBe(422)
  expect(statuses.fiscalDownload).toBe(422)
  expect(statuses.financeBadFrom).toBe(422)
  expect(statuses.financeReverseRange).toBe(422)
  expect(statuses.missingConsent).toBe(404)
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


test('duplicate product SKU returns conflict without creating another product', async ({ page }) => {
  test.skip(process.env.E2E_DISPOSABLE_DATABASE !== '1', 'requires an explicitly disposable backend')
  await login(page)
  const result = await page.evaluate(async () => {
    const { APIError, apiJson } = await import('/src/lib/api.ts')
    type Product = {
      id: string; category_id: string | null; sku: string; name: string; description: string | null
      unit: string; cost_price: number; price_cash: number; promo_price: number | null
      min_stock: number; active: boolean
    }
    const before = await apiJson<{ items: Product[]; total: number }>('/api/v1/products?limit=1&offset=0')
    const product = before.items[0]
    if (!product || !product.sku || product.price_cash <= 0) throw new Error('valid seeded product required')
    const original = await apiJson<Product>('/api/v1/products/' + encodeURIComponent(product.id))
    let status = 0
    let code = ''
    try {
      await apiJson('/api/v1/products', {
        method: 'POST',
        body: {
          category_id: original.category_id, sku: original.sku, barcode: null,
          name: original.name, description: original.description, unit: original.unit,
          cost_price: original.cost_price, price_cash: original.price_cash,
          promo_price: original.promo_price, min_stock: original.min_stock, active: original.active,
        },
      })
      status = 201
    } catch (error) {
      if (!(error instanceof APIError)) throw error
      status = error.status
      code = JSON.parse(error.bodyText ?? '{}').code ?? ''
    }
    const after = await apiJson<{ items: Product[]; total: number }>('/api/v1/products?limit=1&offset=0')
    const persisted = await apiJson<Product>('/api/v1/products/' + encodeURIComponent(product.id))
    return { status, code, beforeTotal: before.total, afterTotal: after.total, original, persisted }
  })
  expect(result.status).toBe(409)
  expect(result.code).toBe('conflict')
  expect(result.afterTotal).toBe(result.beforeTotal)
  expect(result.persisted).toEqual(result.original)
})
