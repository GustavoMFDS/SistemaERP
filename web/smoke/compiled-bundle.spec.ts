import { expect, test, type Page } from '@playwright/test'

test('compiled ERP interface communicates with the bundled Go API', async ({ page }) => {
  const errors: string[] = []
  page.on('pageerror', (error) => errors.push(error.message))

  await page.goto('/login')
  await expect(page.getByRole('heading', { name: 'Bem-vindo de volta' })).toBeVisible()
  const submit = page.getByRole('button', { name: 'Entrar' })
  await expect(submit).toBeDisabled()

  const ready = await page.evaluate(async () => {
    const result = await fetch('/health/ready')
    return { status: result.status, sameOrigin: new URL(result.url).origin === location.origin }
  })
  expect(ready.status).toBe(200)
  expect(ready.sameOrigin).toBe(true)

  await page.getByLabel('E-mail ou nome de usuário').fill('ci-nonexistent-user')
  await page.getByLabel('Senha', { exact: true }).fill('ci-incorrect-password')
  await expect(submit).toBeEnabled()
  await submit.click()
  await expect(page.getByRole('alert')).toContainText('Não foi possível entrar')

  expect(errors).toEqual([])
})

test('compiled ERP preserves separate administrator and cashier terminal sessions', async ({ browser }) => {
  const origin = 'http://127.0.0.1:18080'
  const adminContext = await browser.newContext({ baseURL: origin })
  const cashierContext = await browser.newContext({ baseURL: origin })
  type Identity = { id: string; tenant_id: string; name: string; roles: string[] }

  async function identity(page: Page, token: string): Promise<Identity> {
    const response = await page.request.get('/api/v1/auth/me', {
      headers: { Authorization: 'Bearer ' + token },
    })
    expect(response.status()).toBe(200)
    return await response.json() as Identity
  }

  async function signIn(page: Page, email: string) {
    await page.goto('/login')
    await page.getByLabel(/E-mail/).fill(email)
    await page.getByLabel('Senha', { exact: true }).fill('admin123')
    const waiting = page.waitForResponse((response) =>
      new URL(response.url()).pathname === '/api/v1/auth/login' && response.request().method() === 'POST',
    )
    await page.getByRole('button', { name: 'Entrar', exact: true }).click()
    const response = await waiting
    expect(response.status()).toBe(200)
    const result = await response.json() as { token: { access_token: string } }
    expect(Boolean(result.token.access_token)).toBe(true)
    await expect(page).toHaveURL(/\/home$/)
    return { token: result.token.access_token, me: await identity(page, result.token.access_token) }
  }

  try {
    const admin = await adminContext.newPage()
    const cashier = await cashierContext.newPage()
    const a = await signIn(admin, 'admin@sistema.local')
    const b = await signIn(cashier, 'caixa@sistema.local')
    expect(a.me.roles).toContain('admin')
    expect(b.me.roles).toContain('cashier')
    expect(b.me.roles).not.toContain('admin')
    expect(a.me.tenant_id).toBeTruthy()
    expect(a.me.tenant_id).toBe(b.me.tenant_id)
    expect(a.me.name).not.toBe(b.me.name)
    expect(a.me.id).not.toBe(b.me.id)

    await adminContext.close()
    await cashier.reload()
    await expect(cashier).toHaveURL(/\/home$/)
    await expect(cashier.getByRole('navigation', { name: /principal/i })).toBeVisible()
    const after = await identity(cashier, b.token)
    expect(after.id).toBe(b.me.id)
    expect(after.roles).toContain('cashier')
    expect(after.roles).not.toContain('admin')
  } finally {
    await adminContext.close().catch(() => {})
    await cashierContext.close()
  }
})
