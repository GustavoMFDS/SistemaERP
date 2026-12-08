import { cashTest as test, expect } from './fixtures'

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

test('login, sale offline queue and reconnect sync', async ({ page, context }) => {
  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()
  await expect(page).toHaveURL(/\/home$/)

  await page.getByRole('link', { name: 'PDV' }).click()
  await expect(page.getByRole('heading', { name: 'PDV' })).toBeVisible()
  await page.getByRole('button', { name: 'Abrir' }).click()
  await expect.poll(async () => page.evaluate(async () => {
    const { getCashSessionId } = await import('/src/lib/auth.ts')
    return getCashSessionId()
  })).not.toBe('')
  await expect(page.getByRole('region', { name: 'Caixa aberto' })).toBeVisible()

  await page.getByRole('region', { name: 'Produtos da venda' }).getByRole('combobox').first().selectOption({ index: 1 })
  await page.getByRole('button', { name: 'Adicionar', exact: true }).click()

  await context.setOffline(true)
  await page.getByRole('checkbox', { name: 'Confirmei que o Pix foi recebido.' }).check()
  await page.getByRole('button', { name: 'Finalizar venda' }).click()
  await expect(page.getByText(/Venda salva neste dispositivo \(não confirmada pelo servidor\)/)).toBeVisible()
  await expect(page.getByRole('dialog', { name: 'Venda concluída' })).toHaveCount(0)
  const offlineSaleStatus = page.getByRole('status').filter({ hasText: 'Aguardando confirmação no servidor' })
  await expect(offlineSaleStatus).toHaveClass(/bg-amber-50/)
  await expect(offlineSaleStatus).toContainText('Aguardando confirmação no servidor')
  await expect(page.getByText(/1 venda\(s\) aguardando sincronização/)).toBeVisible()

  await page.getByRole('button', { name: 'Fechar caixa' }).click()
  await expect(
    page.getByText(/Não é possível fechar o caixa: há 1 venda\(s\) sem confirmação/),
  ).toBeVisible()
  await expect
    .poll(async () =>
      page.evaluate(async () => {
        const { getCashSessionId } = await import('/src/lib/auth.ts')
        return getCashSessionId()
      }),
    )
    .not.toBe('')

  await page.getByRole('button', { name: 'Sair', exact: true }).click()
  await expect(page.getByText(/Há 1 venda\(s\) guardada\(s\) neste dispositivo/)).toBeVisible()
  await expect(page).toHaveURL(/\/pdv$/)

  await context.setOffline(false)
  await expect.poll(async () => page.evaluate(async () => {
    const { getQueueSummary } = await import('/src/lib/offlineQueue.ts')
    return getQueueSummary().total
  }), { timeout: 15000 }).toBe(0)
  await page.getByRole('button', { name: 'Fechar caixa' }).click()
  await waitForCashClosed(page)
})

test('lost committed sale response replays the same key and exact intent once', async ({ page }) => {
  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()
  await expect(page).toHaveURL(/\/home$/)
  const countSales = () => page.evaluate(async () => {
    const { apiJson } = await import('/src/lib/api.ts')
    return (await apiJson<{ total: number }>('/api/v1/sales?limit=200&offset=0')).total
  })
  const before = await countSales()
  await page.getByRole('link', { name: 'PDV' }).click()
  await page.getByRole('button', { name: 'Abrir' }).click()
  await expect(page.getByRole('region', { name: 'Caixa aberto' })).toBeVisible()
  await page.getByRole('region', { name: 'Produtos da venda' }).getByRole('combobox').first().selectOption({ index: 1 })
  await page.getByRole('button', { name: 'Adicionar', exact: true }).click()
  await page.getByRole('checkbox', { name: 'Confirmei que o Pix foi recebido.' }).check()

  const posts: Array<{ key: string; body: unknown; status: number; id: string; replayed: boolean }> = []
  await page.route('**/api/v1/sales', async (route) => {
    if (route.request().method() !== 'POST') {
      await route.continue()
      return
    }
    const response = await route.fetch({ maxRetries: 0 })
    const result = await response.json() as { id: string; replayed: boolean }
    posts.push({
      key: route.request().headers()['idempotency-key'] ?? '',
      body: route.request().postDataJSON(),
      status: response.status(), id: result.id, replayed: result.replayed,
    })
    if (posts.length === 1) {
      // Lose only the browser response, after the real backend has committed.
      await route.abort('failed')
      return
    }
    await route.fulfill({ response })
  })
  await page.getByRole('button', { name: 'Finalizar venda' }).click()
  await expect(page.getByText(/Venda salva neste dispositivo \(não confirmada pelo servidor\)/)).toBeVisible()
  await expect(page.getByRole('dialog', { name: 'Venda concluída' })).toHaveCount(0)
  expect(posts).toHaveLength(1)
  expect(posts[0].status).toBe(201)
  expect(posts[0].id).not.toBe('')
  expect(posts[0].replayed).toBe(false)
  expect(await countSales()).toBe(before + 1)
  const pending = await page.evaluate(async () => {
    const { getQueueItems } = await import('/src/lib/offlineQueue.ts')
    return getQueueItems().map((item) => ({ key: item.headers?.['Idempotency-Key'], body: item.body }))
  })
  expect(pending).toEqual([{ key: posts[0].key, body: posts[0].body }])
  expect(posts[0].key).not.toBe('')
  const flushed = await page.evaluate(async () => {
    const { flushQueue } = await import('/src/lib/offlineQueue.ts')
    return flushQueue()
  })
  expect(flushed.ok).toBe(true)
  expect(flushed.processed).toBe(1)
  expect(posts).toHaveLength(2)
  expect(posts[1]).toEqual({ ...posts[0], status: 200, replayed: true })
  expect(await countSales()).toBe(before + 1)
  await expect.poll(async () => page.evaluate(async () => {
    const { getQueueSummary } = await import('/src/lib/offlineQueue.ts')
    return getQueueSummary().total
  })).toBe(0)
  // Reload to refresh UI queue state after the explicit synchronization.
  await page.reload()
  await page.getByRole('button', { name: 'Fechar caixa' }).click()
  await waitForCashClosed(page)
})
