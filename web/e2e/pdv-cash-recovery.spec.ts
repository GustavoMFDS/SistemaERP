import { expect, test } from '@playwright/test'

test('PDV waits for cash recovery and recovers server session on reconnect', async ({ page }) => {
  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()
  await expect(page).toHaveURL(/\/home$/)
  const cashID = crypto.randomUUID()
  let currentCalls = 0
  let openPosts = 0
  let release: () => void = () => {}
  const firstResponse = new Promise<void>(resolve => { release = resolve })
  await page.route('**/api/v1/cash/sessions/current', async route => {
    currentCalls++
    if (currentCalls === 1) {
      await firstResponse
      return route.fulfill({ status: 404, json: { code: 'not_found' } })
    }
    return route.fulfill({ status: 200, json: { id: cashID, status: 'open',
      opened_by_user_id: crypto.randomUUID(), cash_register_id: crypto.randomUUID(), opening_amount: 0 } })
  })
  await page.route('**/api/v1/cash/sessions/open', async route => {
    openPosts++
    await route.fulfill({ status: 409, json: { code: 'conflict' } })
  })
  await page.getByRole('link', { name: 'PDV', exact: true }).click()
  await expect.poll(() => currentCalls).toBe(1)
  const open = page.getByRole('button', { name: 'Abrir', exact: true })
  try {
    await expect(open).toBeDisabled()
    await expect(page.getByText('Conferindo sessão de caixa…')).toBeVisible()
  } finally {
    release()
  }
  await expect(open).toBeEnabled()
  // Dispatch the browser connectivity event without changing the real API
  // or interfering with the disposable database.
  await page.evaluate(() => window.dispatchEvent(new Event('online')))
  await expect(page.getByRole('heading', { name: 'Caixa aberto', exact: true })).toBeVisible()
  await expect.poll(() => page.evaluate(async () => (await import('/src/lib/auth.ts')).getCashSessionId())).toBe(cashID)
  expect(currentCalls).toBe(2)
  expect(openPosts).toBe(0)
})
