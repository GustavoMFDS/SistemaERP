import { cashTest as test, expect } from './fixtures'

test('logout revokes authentication without closing the shared cash session', async ({ page, context }) => {
  test.skip(process.env.E2E_DISPOSABLE_DATABASE !== '1', 'requires an explicitly disposable backend')

  async function login() {
    await page.goto('/login')
    await page.getByLabel('E-mail').fill('admin@sistema.local')
    await page.getByLabel('Senha', { exact: true }).fill('admin123')
    await page.getByRole('button', { name: 'Entrar', exact: true }).click()
    await expect(page).toHaveURL(/\/home$/)
  }

  await login()
  await page.getByRole('link', { name: 'PDV', exact: true }).click()
  await page.getByRole('button', { name: 'Abrir', exact: true }).click()
  await expect(page.getByRole('region', { name: 'Caixa aberto' })).toBeVisible()
  const before = await page.evaluate(async () => {
    const { apiJson } = await import('/src/lib/api.ts')
    return apiJson<{ id: string; status: string; opened_by_user_id: string }>('/api/v1/cash/sessions/current')
  })
  expect(before.status).toBe('open')
  expect(before.id).not.toBe('')
  expect(before.opened_by_user_id).not.toBe('')
  expect((await context.cookies()).filter(cookie => cookie.httpOnly).length).toBeGreaterThan(0)

  await page.getByRole('link', { name: 'Início', exact: true }).click()
  await page.getByRole('button', { name: 'Sair', exact: true }).click()
  await expect(page).toHaveURL(/\/login$/)
  expect((await context.cookies()).filter(cookie => cookie.httpOnly)).toHaveLength(0)

  await login()
  const after = await page.evaluate(async () => {
    const { apiJson } = await import('/src/lib/api.ts')
    return apiJson<{ id: string; status: string; opened_by_user_id: string }>('/api/v1/cash/sessions/current')
  })
  expect(after).toMatchObject({ id: before.id, status: 'open', opened_by_user_id: before.opened_by_user_id })
  await page.getByRole('link', { name: 'PDV', exact: true }).click()
  await expect(page.getByRole('region', { name: 'Caixa aberto' })).toBeVisible()
  await expect.poll(() => page.evaluate(async () => (await import('/src/lib/auth.ts')).getCashSessionId())).toBe(before.id)
  await page.getByRole('button', { name: 'Fechar caixa' }).click()
  await expect.poll(() => page.evaluate(async () => (await import('/src/lib/auth.ts')).getCashSessionId())).toBe('')
})
