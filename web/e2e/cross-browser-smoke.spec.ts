import { expect, test } from '@playwright/test'

test('authenticated shell and PDV render across browser engines', async ({ page }) => {
  await page.goto('/login')
  await page.getByLabel('E-mail').fill('admin@sistema.local')
  await page.getByLabel('Senha', { exact: true }).fill('admin123')
  await page.getByRole('button', { name: 'Entrar' }).click()

  await expect(page).toHaveURL(/\/home$/)

  // The fresh CI admin has incomplete fiscal preparation. Resolve its
  // real asynchronous reminder before navigation, as in prodlike.spec.
  // Do not race a generic locator handler against the route transition.
  const reminder = page.getByRole('dialog', { name: 'Sua configuração fiscal ainda não está concluída' })
  await expect(reminder).toBeVisible()
  await reminder.getByRole('button', { name: 'Agora não' }).click()
  await expect(reminder).toHaveCount(0)

  await page.getByRole('link', { name: 'Produtos', exact: true }).click()
  await expect(page).toHaveURL(/\/products$/)
  await expect(page.getByRole('heading', { name: 'Produtos da loja', exact: true })).toBeVisible()
  await expect(page.getByRole('link', { name: 'PDV' })).toBeVisible()

  await page.getByRole('link', { name: 'PDV' }).click()
  await expect(page.getByRole('heading', { name: 'PDV' })).toBeVisible()
  await expect(page.getByRole('region', { name: /^(Abrir caixa|Caixa aberto)$/ })).toBeVisible()
  await expect(page.getByRole('button', { name: 'Abrir' }).or(page.getByText('Caixa aberto', { exact: true }))).toBeVisible()
})
