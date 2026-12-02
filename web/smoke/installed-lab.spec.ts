import { expect, test as base, type Browser, type Page } from '@playwright/test'
import { mkdirSync } from 'node:fs'
import { join } from 'node:path'

const rateLimitWindowWaitedProjects = new Set<string>()

const screens = [
  ['/login', 'Bem-vindo de volta'],
  ['/accept-invite', 'Ativar acesso à loja'],
  ['/reset-password', 'Recuperar meu acesso'],
  ['/home', 'O ritmo da loja'],
  ['/setup', 'Vamos preparar sua loja'],
  ['/staff', 'Funcionários e permissões'],
  ['/products', 'Produtos da loja'],
  ['/inventory', 'Estoque da loja'],
  ['/stock-movements', 'Movimentações de estoque'],
  ['/imports', 'Histórico de importações'],
  ['/purchases', 'Compras e fornecedores'],
  ['/customers', 'Clientes da loja'],
  ['/returns', 'Devoluções e trocas'],
  ['/pdv', 'PDV'],
  ['/finance', 'Finanças da loja'],
  ['/reports', 'Relatórios da loja'],
  ['/fiscal', 'Nota fiscal da loja'],
] as const

const evidenceAreaByRoute: Record<string, string> = {
  '/login': '16-login',
  '/accept-invite': '17-ativacao',
  '/reset-password': '16-login',
  '/home': '01-inicio',
  '/setup': '12-configuracao',
  '/staff': '11-funcionarios',
  '/products': '04-produtos',
  '/inventory': '05-estoque',
  '/stock-movements': '13-movimentacoes',
  '/imports': '14-historico-importacoes',
  '/purchases': '06-compras-fornecedores',
  '/customers': '07-clientes',
  '/returns': '10-devolucoes',
  '/pdv': '02-pdv',
  '/finance': '08-financeiro',
  '/reports': '15-relatorios',
  '/fiscal': '09-fiscal',
}

function areaEvidencePath(area: string, projectName: string, state: string, evidenceDir: string): string {
  const areaDir = join(evidenceDir, area)
  mkdirSync(areaDir, { recursive: true })
  return join(areaDir, `${state}-${projectName}.png`)
}

function screenEvidencePath(projectName: string, route: string, evidenceDir: string): string {
  const routeName = route.replace(/^\/+/, '').replace(/[^a-z0-9-]+/gi, '-') || 'root'
  const area = evidenceAreaByRoute[route]
  if (!area) throw new Error(`Missing evidence area for route: ${route}`)
  return areaEvidencePath(area, projectName, routeName, evidenceDir)
}

type JsonRecord = Record<string, unknown>
type ApiResult = { status: number; body: unknown; text: string }

async function browserApi(
  page: Page,
  path: string,
  token: string,
  options: { method?: string; body?: unknown; idempotencyKey?: string } = {},
): Promise<ApiResult> {
  return page.evaluate(async ({ path, token, options }) => {
    const headers: Record<string, string> = {}
    if (token) headers.Authorization = `Bearer ${token}`
    if (options.body !== undefined) headers['Content-Type'] = 'application/json'
    if (options.idempotencyKey) headers['Idempotency-Key'] = options.idempotencyKey
    const response = await fetch(path, {
      method: options.method ?? 'GET',
      credentials: 'include',
      headers,
      body: options.body === undefined ? undefined : JSON.stringify(options.body),
    })
    const text = await response.text()
    let body: unknown = null
    if (text) {
      try { body = JSON.parse(text) as unknown } catch { body = text }
    }
    return { status: response.status, body, text }
  }, { path, token, options })
}

async function closeCurrentCashSession(browser: Browser, token: string, notes: string): Promise<void> {
  const context = await browser.newContext({ ignoreHTTPSErrors: false })
  try {
    const page = await context.newPage()
    await page.goto(process.env.E2E_BASE_URL ?? 'https://esterium.ci.invalid:8443', {
      waitUntil: 'domcontentloaded',
    })
    const currentResponse = await browserApi(page, '/api/v1/cash/sessions/current', token)
    if (currentResponse.status === 404) return
    if (currentResponse.status < 200 || currentResponse.status >= 300) {
      throw new Error(`Installed lab cash cleanup query failed (${currentResponse.status}).`)
    }
    const current = currentResponse.body as {
      id?: string
      status?: string
      expected_cash?: number
    }
    if (current.status !== 'open' || !current.id) {
      throw new Error('Installed lab cash cleanup received an invalid open-session response.')
    }
    const expectedCash = current.expected_cash
    if (typeof expectedCash !== 'number' || !Number.isFinite(expectedCash) || expectedCash < 0) {
      throw new Error('Installed lab cash cleanup received no valid expected cash balance.')
    }
    const closeResponse = await browserApi(
      page,
      `/api/v1/cash/sessions/${encodeURIComponent(current.id)}/close`,
      token,
      { method: 'POST', body: { closing_amount: expectedCash, notes } },
    )
    if (closeResponse.status < 200 || closeResponse.status >= 300) {
      throw new Error(`Installed lab cash cleanup close failed (${closeResponse.status}).`)
    }
    const closeResult = closeResponse.body as { status?: string; closing_difference?: number }
    if (closeResult.status !== 'closed' || closeResult.closing_difference !== 0) {
      throw new Error('Installed lab cash cleanup did not close at the expected balance.')
    }
  } finally {
    await context.close()
  }
}

// The installed-lab runner uses a fresh synthetic database and one worker.
// Give cleanup its own fixture teardown budget, including after a test timeout.
// Arm only after proving no pre-existing drawer, never adopt an unknown session.
const test = base.extend<{
  cashCleanup: (page: Page, token: string, notes: string) => Promise<void>
}>({
  cashCleanup: [async ({ browser }, runFixture) => {
    let armed: { token: string; notes: string } | undefined
    try {
      await runFixture(async (page, token, notes) => {
        if (armed) throw new Error('Cash cleanup already armed.')
        const current = await browserApi(page, '/api/v1/cash/sessions/current', token)
        expect(current.status, 'Fresh synthetic drawer required before writing').toBe(404)
        armed = { token, notes }
      })
    } finally {
      if (armed) await closeCurrentCashSession(browser, armed.token, armed.notes)
    }
  }, { timeout: 60_000 }],
})

function expectBody<T>(result: ApiResult, label: string): T {
  expect(result.status, `${label}: ${result.text}`).toBeGreaterThanOrEqual(200)
  expect(result.status, `${label}: ${result.text}`).toBeLessThan(300)
  return result.body as T
}

async function assertNoHorizontalOverflow(page: Page, label: string): Promise<void> {
  const widths = await page.evaluate(() => ({
    viewport: document.documentElement.clientWidth,
    content: document.documentElement.scrollWidth,
  }))
  expect(widths.content, `${label} overflows ${widths.viewport}px viewport`).toBeLessThanOrEqual(widths.viewport + 1)
}

async function loginApi(page: Page, email: string, password: string): Promise<string> {
  const result = await browserApi(page, '/api/v1/auth/login', '', {
    method: 'POST', body: { email, password },
  })
  const payload = expectBody<{ token?: { access_token?: string } }>(result, 'login API')
  const token = payload.token?.access_token ?? ''
  expect(token).not.toBe('')
  return token
}

async function loginUi(page: Page): Promise<string> {
  const projectName = test.info().project.name
  if (projectName !== 'chromium' && !rateLimitWindowWaitedProjects.has(projectName)) {
    // The installed service keeps its production login limits; let the one-minute window expire before another browser project reuses the seeded admin.
    rateLimitWindowWaitedProjects.add(projectName)
    test.info().setTimeout(Math.max(test.info().timeout, 180_000))
    await page.waitForTimeout(65_000)
  }
  const email = process.env.ESTERIUM_LAB_ADMIN_EMAIL ?? ''
  const password = process.env.ESTERIUM_LAB_ADMIN_PASSWORD ?? ''
  expect(process.env.ESTERIUM_INSTALLED_LAB).toBe('1')
  expect(process.env.E2E_IGNORE_HTTPS_ERRORS).toBe('0')
  expect(email).toBe('ci-admin@esterium.invalid')
  expect(password).toMatch(/^CIonly-[0-9a-f]{32}$/)
  await page.goto('/login')
  await page.getByLabel(/E-mail/).fill(email)
  await page.getByLabel('Senha', { exact: true }).fill(password)
  const loginResponsePromise = page.waitForResponse((response) =>
    response.request().method() === 'POST' && response.url().endsWith('/api/v1/auth/login'),
  )
  await page.getByRole('button', { name: 'Entrar', exact: true }).click()
  const loginResponse = await loginResponsePromise
  let loginErrorCode = 'none'
  if (loginResponse.status() !== 200) {
    const body: unknown = await loginResponse.json().catch(() => null)
    if (typeof body === 'object' && body !== null && 'code' in body) {
      loginErrorCode = String(body.code)
    }
  }
  expect(loginResponse.status(), `Installed UI login response: ${loginErrorCode}`).toBe(200)
  try {
    await expect(page).toHaveURL(/\/home$/)
  } catch (error) {
    const loginAlert = await page.getByRole('alert').textContent().catch(() => '')
    const message = error instanceof Error ? error.message : String(error)
    throw new Error(`Installed UI login did not reach home (HTTP ${loginResponse.status()}, URL ${page.url()}, alert ${loginAlert || '(none)'}): ${message}`)
  }
  await expect(page.getByRole('heading', { name: 'O ritmo da loja' })).toBeVisible()
  const loginPayload = await loginResponse.json() as { token?: { access_token?: string } }
  const token = loginPayload.token?.access_token ?? ''
  expect(token).not.toBe('')
  return token
}

async function loginSyntheticUi(page: Page, email: string, password: string): Promise<string> {
  await page.goto('/login')
  await page.getByLabel(/E-mail/).fill(email)
  await page.getByLabel('Senha', { exact: true }).fill(password)
  const loginResponsePromise = page.waitForResponse((response) =>
    response.request().method() === 'POST' && response.url().endsWith('/api/v1/auth/login'),
  )
  await page.getByRole('button', { name: 'Entrar', exact: true }).click()
  const loginResponse = await loginResponsePromise
  expect(loginResponse.status(), 'Synthetic installed-lab UI login').toBe(200)
  await expect(page).toHaveURL(/\/home$/)
  const payload = await loginResponse.json() as { token?: { access_token?: string } }
  const token = payload.token?.access_token ?? ''
  expect(token).not.toBe('')
  return token
}

test('installed HTTPS login opens all 17 screens and both route redirects', async ({ page }) => {
  const evidenceDir = process.env.ESTERIUM_LAB_EVIDENCE_DIR ?? ''
  expect(evidenceDir).not.toBe('')
  mkdirSync(evidenceDir, { recursive: true })
  const pageErrors: string[] = []
  page.on('pageerror', (error) => pageErrors.push(error.message))

  await page.goto('/login')
  await expect(page.getByRole('heading', { name: 'Bem-vindo de volta' })).toBeVisible()
  await page.screenshot({
    path: screenEvidencePath(test.info().project.name, '/login', evidenceDir),
    fullPage: true,
  })
  const adminToken = await loginUi(page)
  await expect(page.getByRole('navigation', { name: 'Navegação principal' })).toBeVisible()
  await expect(page.getByRole('region', { name: 'Resumo da semana' })).toBeVisible()

  const emptyProductList = expectBody<{ items: unknown }>(
    await browserApi(
      page,
      `/api/v1/products?query=${encodeURIComponent(`esterium-empty-${crypto.randomUUID()}`)}&limit=1&offset=0`,
      adminToken,
    ),
    'empty product list',
  )
  expect(emptyProductList.items, 'empty product lists must serialize as arrays').toEqual([])

  for (const [path, heading] of screens.slice(1)) {
    await page.goto(path)
    await expect(page.getByRole('heading', { name: heading, exact: true }).first()).toBeVisible()
    if (path === '/purchases' || path === '/pdv') {
      await expect(page.locator('body')).not.toContainText('Cannot read properties of null')
    }
    await page.screenshot({
      path: screenEvidencePath(test.info().project.name, path, evidenceDir),
      fullPage: true,
    })
  }
  await page.goto('/')
  await expect(page).toHaveURL(/\/home$/)
  await expect(page.getByRole('heading', { name: 'O ritmo da loja' })).toBeVisible()
  await page.goto('/esterium-unknown-route')
  await expect(page).toHaveURL(/\/home$/)
  await expect(page.getByRole('heading', { name: 'O ritmo da loja' })).toBeVisible()
  expect(pageErrors).toEqual([])
})

test('installed mobile routes remain usable without horizontal overflow', async ({ page }) => {
  test.skip(test.info().project.name !== 'chromium-mobile', 'only runs on the Chromium mobile viewport')
  await loginUi(page)
  const evidenceDir = process.env.ESTERIUM_LAB_EVIDENCE_DIR ?? ''
  expect(evidenceDir).not.toBe('')
  mkdirSync(evidenceDir, { recursive: true })
  for (const [path, heading] of screens) {
    await page.goto(path)
    await expect(page.getByRole('heading', { name: heading, exact: true }).first()).toBeVisible()
    await assertNoHorizontalOverflow(page, path)
    await page.screenshot({
      path: screenEvidencePath(test.info().project.name, path, evidenceDir),
      fullPage: true,
    })
  }
})

test('installed mobile and desktop navigation, staff activation, cash, safe errors, and sale confirmation work with real services', async ({ page, browser, cashCleanup }) => {
  test.skip(!['chromium', 'chromium-mobile'].includes(test.info().project.name), 'screen 18-19 confirmation smoke runs on Chromium desktop and mobile')
  // Mobile may spend 65 seconds waiting for the shared login rate-limit window.
  test.setTimeout(240_000)
  const adminToken = await loginUi(page)
  const fiscalReminder = page.getByRole('dialog', { name: 'Sua configuração fiscal ainda não está concluída' })
  await expect(fiscalReminder).toBeVisible()
  await assertNoHorizontalOverflow(page, 'screen 18 fiscal reminder')
  const projectName = test.info().project.name
  const evidenceDir = process.env.ESTERIUM_LAB_EVIDENCE_DIR ?? ''
  expect(evidenceDir).not.toBe('')
  mkdirSync(evidenceDir, { recursive: true })
  await page.screenshot({
    path: areaEvidencePath('18-navegacao', projectName, 'fiscal-reminder', evidenceDir),
    fullPage: true,
  })
  await fiscalReminder.getByRole('button', { name: 'Agora não' }).click()
  await expect(fiscalReminder).not.toBeVisible()

  const navigation = page.getByRole('navigation', { name: 'Navegação principal' })
  await expect(navigation).toBeVisible()
  await navigation.getByText('Mais áreas do sistema', { exact: true }).click()
  await expect(navigation.getByRole('link', { name: 'Financeiro' })).toBeVisible()
  await expect(navigation.getByRole('link', { name: 'Relatórios' })).toBeVisible()
  await expect(navigation.getByRole('link', { name: 'Fiscal' })).toBeVisible()

  const attention = page.getByRole('region', { name: 'Central de atenção' })
  await expect(attention.getByText('Avisos reais das áreas que você tem permissão para consultar.')).toBeVisible()
  await attention.getByRole('button', { name: 'Atualizar avisos' }).click()
  await expect(attention.getByRole('button', { name: 'Atualizar avisos' })).toBeEnabled()
  await expect(attention.getByText(
    /Nenhuma pendência encontrada|obrigação fiscal pendente|Contas vencidas em aberto|produto\(s\) em reposição|Cópia de segurança/,
  ).first()).toBeVisible()
  await assertNoHorizontalOverflow(page, 'screen 18 navigation and attention alerts')
  await page.screenshot({
    path: areaEvidencePath('18-navegacao', projectName, 'navigation-alerts', evidenceDir),
    fullPage: true,
  })

  const suffix = crypto.randomUUID().replace(/-/g, '').slice(0, 14)

  const cashierName = `Synthetic Screen Cashier ${suffix}`
  const cashierEmail = `ci-screen-cashier-${suffix}@esterium.invalid`
  const cashierUsername = `ci.cashier.${suffix}`
  const cashierPassword = `LabCashier-${suffix}!`
  await page.goto('/staff')
  await expect(page.getByRole('heading', { name: 'Funcionários e permissões' })).toBeVisible()
  await page.getByText('Adicionar outro funcionário', { exact: true }).click()
  await page.getByLabel('Nome completo', { exact: true }).fill(cashierName)
  await page.getByLabel('Nome de usuário', { exact: true }).fill(cashierUsername)
  await page.getByLabel('E-mail do funcionário (opcional)', { exact: true }).fill(cashierEmail)
  await page.getByLabel(/Função inicial/).selectOption('cashier')
  await page.getByRole('button', { name: 'Criar acesso individual', exact: true }).click()
  const activationLinkField = page.getByLabel('Link de ativação', { exact: true })
  await expect(activationLinkField).toHaveValue(/\/accept-invite#token=[a-f0-9]{64}$/)
  const activationLink = await activationLinkField.inputValue()
  await page.screenshot({
    path: areaEvidencePath('11-funcionarios', projectName, 'access-created', evidenceDir),
    fullPage: true,
    mask: [activationLinkField],
  })

  // Staff accepts the invite in its own browser context. Keep the admin tab's
  // in-memory session intact for the remaining installed-service checks.
  const activationContext = await browser.newContext({ ignoreHTTPSErrors: false })
  try {
    const activationPage = await activationContext.newPage()
    await activationPage.goto(activationLink)
    await expect(activationPage.getByRole('heading', { name: 'Ativar acesso à loja' })).toBeVisible()
    await activationPage.getByLabel('Criar senha', { exact: true }).fill(cashierPassword)
    await activationPage.getByLabel('Confirmar nova senha', { exact: true }).fill(cashierPassword)
    await activationPage.getByRole('button', { name: 'Ativar minha conta', exact: true }).click()
    await expect(activationPage.getByRole('status')).toContainText('Conta ativada.')
    await activationPage.screenshot({
      path: areaEvidencePath('17-ativacao', projectName, 'activated-access', evidenceDir),
      fullPage: true,
    })
  } finally {
    await activationContext.close()
  }

  const staffAfterActivation = expectBody<{ members: Array<{ email: string; role: string }> }>(
    await browserApi(page, '/api/v1/staff', adminToken), 'staff list after GUI activation',
  )
  expect(staffAfterActivation.members.some((member) => member.email === cashierEmail && member.role === 'cashier')).toBe(true)

  const cashierContext = await browser.newContext({ ignoreHTTPSErrors: false })
  try {
    const cashierPage = await cashierContext.newPage()
    await cashierPage.goto(new URL('/login', page.url()).href)
    await cashierPage.getByLabel(/E-mail/).fill(cashierEmail)
    await cashierPage.getByLabel('Senha', { exact: true }).fill(cashierPassword)
    const cashierLoginResponsePromise = cashierPage.waitForResponse((response) =>
      response.request().method() === 'POST' && response.url().endsWith('/api/v1/auth/login'))
    await cashierPage.getByRole('button', { name: 'Entrar', exact: true }).click()
    const cashierLoginResponse = await cashierLoginResponsePromise
    expect(cashierLoginResponse.status()).toBe(200)
    const cashierLoginPayload = await cashierLoginResponse.json() as { token?: { access_token?: string } }
    const cashierToken = cashierLoginPayload.token?.access_token ?? ''
    expect(cashierToken).not.toBe('')
    await expect(cashierPage).toHaveURL(/\/home$/)
    const cashierMe = expectBody<{ roles?: string[]; permissions?: string[] }>(
      await browserApi(cashierPage, '/api/v1/auth/me', cashierToken), 'cashier profile after GUI login',
    )
    expect(cashierMe.roles).toContain('cashier')
    expect(cashierMe.permissions).not.toContain('finance:read')
    expect((await browserApi(cashierPage, '/api/v1/finance/accounts?limit=1', cashierToken)).status).toBe(403)
    const cashierNavigation = cashierPage.getByRole('navigation', { name: 'Navegação principal' })
    await expect(cashierNavigation).toBeVisible()
    await cashierNavigation.getByText('Mais áreas do sistema', { exact: true }).click()
    await expect(cashierNavigation.getByRole('link', { name: 'PDV' })).toBeVisible()
    await expect(cashierNavigation.getByRole('link', { name: 'Financeiro' })).toHaveCount(0)
    await cashierPage.screenshot({
      path: areaEvidencePath('18-navegacao', projectName, 'cashier-profile', evidenceDir),
      fullPage: true,
    })

    await cashierPage.goto('/reports')
    const restrictedReportsMessage = cashierPage.getByRole('alert')
    await expect(restrictedReportsMessage).toHaveText(
      'Sua função não permite consultar relatórios financeiros desta loja. Peça acesso ao responsável.',
    )
    await expect(cashierPage.getByRole('region', { name: 'Relatórios operacionais' })).toHaveCount(0)
    await expect(cashierPage.getByRole('region', { name: 'Produtos mais vendidos' })).toHaveCount(0)
    await cashierPage.screenshot({
      path: areaEvidencePath('19-mensagens', projectName, 'reports-access-denied', evidenceDir),
      fullPage: true,
    })
  } finally {
    await cashierContext.close()
  }

  await page.goto('/home')
  await expect(page.getByRole('heading', { name: 'O ritmo da loja' })).toBeVisible()
  const productName = `Synthetic confirmation ${suffix}`
  const product = expectBody<{ id: string }>(await browserApi(page, '/api/v1/products', adminToken, {
    method: 'POST', body: {
      category_id: null, sku: `CI-SCREEN-${suffix}`, barcode: null, name: productName,
      description: 'Synthetic installed-lab confirmation product', unit: 'UN', ncm: '00000000', cost_price: 3,
      price_cash: 10, promo_price: null, min_stock: 0, active: true,
    },
  }), 'screen 19 synthetic product create')
  expectBody<JsonRecord>(await browserApi(page, '/api/v1/inventory/adjust', adminToken, {
    method: 'POST',
    body: { product_id: product.id, delta: 1, reason: 'Synthetic confirmation screen stock', type: 'adjustment' },
  }), 'screen 19 opening stock')
  let openSessionId = ''
  let closingAmount = 0
  await cashCleanup(page, adminToken, 'Synthetic screen 19 cleanup')
  {
    await page.getByRole('link', { name: 'PDV', exact: true }).click()
    await expect(page.getByText('Abra o caixa para começar.')).toBeVisible()
    await page.getByLabel('Abertura (R$)').fill('0')
    const openCashResponsePromise = page.waitForResponse((response) =>
      response.url().includes('/api/v1/cash/sessions/open') && response.request().method() === 'POST')
    await page.getByRole('button', { name: 'Abrir', exact: true }).click()
    const openCashResponse = await openCashResponsePromise
    expect(openCashResponse.status()).toBeGreaterThanOrEqual(200)
    expect(openCashResponse.status()).toBeLessThan(300)
    const openedCash = await openCashResponse.json() as { id: string }
    openSessionId = openedCash.id
    await expect(page.getByText('Caixa pronto para atender.')).toBeVisible()
    const currentCash = expectBody<{ id: string; expected_cash: number }>(
      await browserApi(page, '/api/v1/cash/sessions/current', adminToken), 'cash opened through GUI',
    )
    expect(currentCash.id).toBe(openSessionId)
    expect(currentCash.expected_cash).toBe(0)
    await page.screenshot({
      path: areaEvidencePath('03-caixa', projectName, 'open', evidenceDir),
      fullPage: true,
    })

    await page.getByLabel('Busca rápida por nome ou código').fill(productName)
    await expect(page.getByRole('button', { name: `Adicionar ${productName} à venda` })).toBeVisible()
    const saleProductSelect = page
      .getByRole('region', { name: 'Produtos da venda', exact: true })
      .getByRole('combobox')
      .first()
    await expect(saleProductSelect).toBeVisible()
    await saleProductSelect.selectOption(product.id)
    await page.getByLabel('Qtd', { exact: true }).fill('0')
    await page.getByRole('button', { name: 'Adicionar', exact: true }).click()
    const invalidQuantityAlert = page.getByRole('alert').filter({ hasText: 'Informe uma quantidade maior que zero.' })
    await expect(invalidQuantityAlert).toHaveCount(1)
    await expect(invalidQuantityAlert).toHaveText('Informe uma quantidade maior que zero.')
    await page.screenshot({
      path: areaEvidencePath('19-mensagens', projectName, 'invalid-quantity', evidenceDir),
      fullPage: true,
    })

    await page.goto('/home')
    await page.getByRole('link', { name: 'PDV', exact: true }).click()
    await expect(page.getByText('Caixa pronto para atender.')).toBeVisible()

    await page.getByText('Movimentar dinheiro (entrada ou retirada)', { exact: true }).click()
    const movementAmount = page.getByLabel('Movimento (R$)')
    await movementAmount.fill('10')
    const supplyResponsePromise = page.waitForResponse((response) =>
      response.url().includes(`/api/v1/cash/sessions/${openSessionId}/movements`) && response.request().method() === 'POST')
    await page.getByRole('button', { name: 'Suprimento', exact: true }).click()
    const supplyResponse = await supplyResponsePromise
    expect(supplyResponse.status()).toBeGreaterThanOrEqual(200)
    expect(supplyResponse.status()).toBeLessThan(300)
    closingAmount = 10
    await expect(movementAmount).toHaveValue('0')
    const afterSupply = expectBody<{ expected_cash: number }>(
      await browserApi(page, '/api/v1/cash/sessions/current', adminToken), 'cash supply through GUI',
    )
    expect(afterSupply.expected_cash).toBe(10)
    await movementAmount.fill('2')
    const withdrawalResponsePromise = page.waitForResponse((response) =>
      response.url().includes(`/api/v1/cash/sessions/${openSessionId}/movements`) && response.request().method() === 'POST')
    await page.getByRole('button', { name: 'Sangria', exact: true }).click()
    const withdrawalResponse = await withdrawalResponsePromise
    expect(withdrawalResponse.status()).toBeGreaterThanOrEqual(200)
    expect(withdrawalResponse.status()).toBeLessThan(300)
    closingAmount = 8
    await expect(movementAmount).toHaveValue('0')
    const afterWithdrawal = expectBody<{ expected_cash: number }>(
      await browserApi(page, '/api/v1/cash/sessions/current', adminToken), 'cash withdrawal through GUI',
    )
    expect(afterWithdrawal.expected_cash).toBe(8)
    await page.screenshot({
      path: areaEvidencePath('03-caixa', projectName, 'movements', evidenceDir),
      fullPage: true,
    })

    await page.getByLabel('Busca rápida por nome ou código').fill(productName)
    await page.getByRole('button', { name: `Adicionar ${productName} à venda` }).click()
    await page.getByLabel('Forma de pagamento').selectOption('cash')
    await page.getByLabel('Valor recebido em dinheiro (R$)').fill('10')
    await expect(page.getByRole('button', { name: 'Finalizar venda' })).toBeEnabled()
    await page.screenshot({
      path: areaEvidencePath('02-pdv', projectName, 'sale-ready', evidenceDir),
      fullPage: true,
    })
    await page.getByRole('button', { name: 'Finalizar venda' }).click()
    closingAmount = 18

    const completed = page.getByRole('dialog', { name: 'Venda concluída' })
    await expect(completed).toBeVisible()
    await assertNoHorizontalOverflow(page, 'screen 19 sale confirmation')
    await expect(completed.getByText(/Pagamento registrado\. Total: R\$\s*10,00/)).toBeVisible()
    await expect(completed.getByText(/A nota fiscal é conferida separadamente\. O comprovante não fiscal não a substitui\./)).toBeVisible()
    await completed.getByRole('button', { name: 'Continuar no caixa' }).click()
    await expect(page.getByRole('status').filter({
      hasText: 'Obrigação fiscal registrada. A emissão só é concluída após autorização fiscal.',
    })).toBeVisible()
    await assertNoHorizontalOverflow(page, 'screen 19 post-sale status')
    await page.screenshot({
      path: areaEvidencePath('19-mensagens', projectName, 'sale-confirmation', evidenceDir),
      fullPage: true,
    })

    await page.getByLabel('Dinheiro declarado').fill(String(closingAmount))
    const closeCashResponsePromise = page.waitForResponse((response) =>
      response.url().includes(`/api/v1/cash/sessions/${openSessionId}/close`) && response.request().method() === 'POST')
    await page.getByRole('button', { name: 'Fechar caixa', exact: true }).click()
    const closeCashResponse = await closeCashResponsePromise
    expect(closeCashResponse.status()).toBeGreaterThanOrEqual(200)
    expect(closeCashResponse.status()).toBeLessThan(300)
    openSessionId = ''
    const closeCashResult = await closeCashResponse.json() as { status: string; expected_cash: number }
    expect(closeCashResult.status).toBe('closed')
    expect(closeCashResult.expected_cash).toBe(closingAmount)
    await expect(page.getByText('Conciliação do último fechamento')).toBeVisible()
    await page.screenshot({
      path: areaEvidencePath('03-caixa', projectName, 'close', evidenceDir),
      fullPage: true,
    })
  }
})

test('installed ERP completes synthetic retail operations, checks the fiscal gate and races two terminals', async ({ page, browser, browserName, cashCleanup }) => {
  test.skip(test.info().project.name !== 'chromium', 'business write smoke runs once on Chromium')
  test.setTimeout(240_000)
  expect(browserName).toBe('chromium')
  const email = process.env.ESTERIUM_LAB_ADMIN_EMAIL ?? ''
  const suffix = crypto.randomUUID().replace(/-/g, '').slice(0, 14)
  const evidenceDir = process.env.ESTERIUM_LAB_EVIDENCE_DIR ?? ''
  expect(evidenceDir).not.toBe('')
  mkdirSync(evidenceDir, { recursive: true })

  const cashierContext = await browser.newContext({ ignoreHTTPSErrors: false })
  const cashierPage = await cashierContext.newPage()
  let adminToken = ''
  try {
    adminToken = await loginUi(page)
    const me = expectBody<{ roles?: string[]; permissions?: string[] }>(
      await browserApi(page, '/api/v1/auth/me', adminToken), 'admin profile',
    )
    expect(me.roles).toContain('admin')
    expect(me.permissions).toContain('team:manage')
    expect(me.permissions).toContain('product:write')

    const staffBefore = expectBody<{ members: Array<{ email: string }> }>(
      await browserApi(page, '/api/v1/staff', adminToken), 'staff list',
    )
    expect(staffBefore.members.some((member) => member.email === email)).toBe(true)
    const cashierEmail = `ci-cashier-${suffix}@esterium.invalid`
    const cashierPassword = `LabCashier-${suffix}!`
    const invitation = expectBody<{ token: string; invitation: { email: string } }>(
      await browserApi(page, '/api/v1/staff/invitations', adminToken, {
        method: 'POST', body: { name: 'Synthetic CI Cashier', email: cashierEmail, username: '', role: 'cashier' },
      }), 'staff invitation',
    )
    expect(invitation.invitation.email).toBe(cashierEmail)
    expect(invitation.token).toMatch(/^[0-9a-f]{64}$/)
    expectBody<JsonRecord>(await browserApi(page, '/api/v1/staff/accept-invite', '', {
      method: 'POST', body: { token: invitation.token, password: cashierPassword },
    }), 'staff invitation acceptance')
    const staffAfter = expectBody<{ members: Array<{ email: string; role: string }> }>(
      await browserApi(page, '/api/v1/staff', adminToken), 'staff list after invite',
    )
    expect(staffAfter.members.some((member) => member.email === cashierEmail && member.role === 'cashier')).toBe(true)

    await cashierPage.goto('/login')
    const cashierToken = await loginApi(cashierPage, cashierEmail, cashierPassword)
    const cashierMe = expectBody<{ roles?: string[] }>(
      await browserApi(cashierPage, '/api/v1/auth/me', cashierToken), 'cashier profile',
    )
    expect(cashierMe.roles).toContain('cashier')
    expect((await browserApi(cashierPage, '/api/v1/finance/accounts?limit=1', cashierToken)).status).toBe(403)

    const productName = `Synthetic product ${suffix}`
    const product = expectBody<{ id: string }>(await browserApi(page, '/api/v1/products', adminToken, {
      method: 'POST', body: {
        category_id: null, sku: `CI-${suffix}`, barcode: null, name: productName,
        description: 'Synthetic installed-lab product', unit: 'UN', ncm: '00000000', cost_price: 4,
        price_cash: 10, promo_price: null, min_stock: 0, active: true,
      },
    }), 'product create')
    const variant = expectBody<{ id: string; parent_id: string }>(
      await browserApi(page, `/api/v1/products/${product.id}/variations`, adminToken, {
        method: 'POST', body: {
          option_label: 'Azul',
          product: {
            category_id: null, sku: `CI-V-${suffix}`, barcode: null, name: `${productName} Azul`,
            description: null, unit: 'UN', cost_price: 4, price_cash: 10,
            promo_price: null, min_stock: 0, active: true,
          },
        },
      }), 'product variation create',
    )
    expect(variant.parent_id).toBe(product.id)
    await expectBody<JsonRecord>(await browserApi(page, '/api/v1/inventory/adjust', adminToken, {
      method: 'POST', body: { product_id: product.id, delta: 2, reason: 'Synthetic lab opening stock', type: 'adjustment' },
    }), 'opening inventory adjustment')

    const imageBase64 = await page.evaluate(() => {
      const canvas = document.createElement('canvas')
      canvas.width = 2; canvas.height = 2
      const context = canvas.getContext('2d')
      if (!context) throw new Error('Canvas unavailable for synthetic JPEG fixture')
      context.fillStyle = '#2463eb'; context.fillRect(0, 0, 2, 2)
      return canvas.toDataURL('image/jpeg').split(',')[1]
    })
    const photo = expectBody<{ id: string }>(await browserApi(page, `/api/v1/products/${product.id}/images`, adminToken, {
      method: 'POST', idempotencyKey: crypto.randomUUID(), body: { image_base64: imageBase64 },
    }), 'product photo upload')
    await browserApi(page, `/api/v1/products/${product.id}/images/${photo.id}/caption`, adminToken, {
      method: 'PATCH', body: { caption: 'Synthetic lab photo' },
    }).then((result) => expectBody<JsonRecord>(result, 'photo caption'))

    const customer = expectBody<{ id: string }>(await browserApi(page, '/api/v1/customers', adminToken, {
      method: 'POST', body: {
        name: `Synthetic Customer ${suffix}`, email: `ci-customer-${suffix}@esterium.invalid`, phone: '31999990000',
      },
    }), 'customer create')
    const supplier = expectBody<{ id: string }>(await browserApi(page, '/api/v1/suppliers', adminToken, {
      method: 'POST', idempotencyKey: crypto.randomUUID(), body: {
        name: `Synthetic Supplier ${suffix}`, document: `CI-${suffix}`, email: null,
        phone: '31999990001', contact_name: null, notes: 'Synthetic installed-lab supplier', active: true,
      },
    }), 'supplier create')
    const dueDate = new Date(Date.now() + 7 * 86_400_000).toISOString().slice(0, 10)
    const purchase = expectBody<{ id: string }>(await browserApi(page, '/api/v1/purchases', adminToken, {
      method: 'POST', idempotencyKey: crypto.randomUUID(), body: {
        supplier_id: supplier.id, invoice_number: `CI-${suffix}`, payment_due_date: dueDate,
        notes: 'Synthetic purchase receipt', items: [{ product_id: product.id, qty: 4, unit_cost: 4 }],
      },
    }), 'purchase create')
    const purchaseDetail = expectBody<{ items: Array<{ id: string }>; purchase: { status: string } }>(
      await browserApi(page, `/api/v1/purchases/${purchase.id}`, adminToken), 'purchase detail',
    )
    const receipt = expectBody<{ status: string }>(await browserApi(page, `/api/v1/purchases/${purchase.id}/receive`, adminToken, {
      method: 'POST', idempotencyKey: crypto.randomUUID(), body: {
        items: [{ purchase_item_id: purchaseDetail.items[0].id, qty: 4 }], notes: 'Synthetic full receipt',
      },
    }), 'purchase receipt')
    expect(receipt.status).toBe('received')

    await cashCleanup(page, adminToken, 'Synthetic installed-lab operations cleanup')
    const cash = expectBody<{ id: string }>(await browserApi(page, '/api/v1/cash/sessions/open', adminToken, {
      method: 'POST', body: { opening_amount: 100, notes: 'Synthetic installed-lab drawer' },
    }), 'cash session open')
    for (const [movement_type, amount] of [['supply', 10], ['withdrawal', 2]] as const) {
      expectBody<JsonRecord>(await browserApi(page, `/api/v1/cash/sessions/${cash.id}/movements`, adminToken, {
        method: 'POST', idempotencyKey: crypto.randomUUID(),
        body: { movement_type, amount, notes: `Synthetic ${movement_type}` },
      }), `cash ${movement_type}`)
    }

    const saleBody = {
      cash_session_id: cash.id, customer_id: customer.id, discount_value: 0,
      items: [{ product_id: product.id, qty: 1, discount_value: 0 }],
      payments: [{ method: 'cash', amount: 10, cash_received: 20, installments: 1 }],
    }
    const saleKey = crypto.randomUUID()
    const sale = expectBody<{ id: string; total: number }>(await browserApi(page, '/api/v1/sales', adminToken, {
      method: 'POST', idempotencyKey: saleKey, body: saleBody,
    }), 'cash sale')
    expect(sale.total).toBe(10)
    const saleReplay = expectBody<{ id: string; replayed: boolean }>(await browserApi(page, '/api/v1/sales', adminToken, {
      method: 'POST', idempotencyKey: saleKey, body: saleBody,
    }), 'idempotent sale replay')
    expect(saleReplay.id).toBe(sale.id)
    expect(saleReplay.replayed).toBe(true)

    const fiscalGeneration = await browserApi(page, '/api/v1/fiscal/nfe/xml', adminToken, {
      method: 'POST', body: { sale_id: sale.id },
    })
    if (fiscalGeneration.status === 405) {
      expect(fiscalGeneration.status, 'Fiscal generation must stay disabled in the installed CI service').toBe(405)
    } else {
      const invoice = expectBody<{ invoice_id: string; xml_file_id: string }>(
        fiscalGeneration, 'local synthetic invoice XML generation',
      )
      expect(invoice.invoice_id).not.toBe('')
      const xmlList = expectBody<{ items: Array<{ id: string; invoice_id: string }> }>(
        await browserApi(page, '/api/v1/fiscal/nfe/xml?limit=200&offset=0', adminToken), 'local XML list',
      )
      expect(xmlList.items.some((item) => item.id === invoice.xml_file_id && item.invoice_id === invoice.invoice_id)).toBe(true)
      const xmlDownload = await browserApi(page, `/api/v1/fiscal/nfe/xml/${invoice.xml_file_id}/download`, adminToken)
      expect(xmlDownload.status, `preview XML download: ${xmlDownload.text}`).toBe(200)
      expect(String(xmlDownload.body)).toContain('<NFe')
      expect(String(xmlDownload.body)).toContain('PREVIEW NFC-e 65 NAO FISCAL / NAO TRANSMITIR')
      const parsedXML = await page.evaluate((xml) => {
        const document = new DOMParser().parseFromString(xml, 'application/xml')
        return { root: document.documentElement.localName, parserError: document.querySelector('parsererror')?.textContent ?? '' }
      }, String(xmlDownload.body))
      expect(parsedXML.root).toBe('NFe')
      expect(parsedXML.parserError).toBe('')
    }

    const saleDetail = expectBody<{
      items: Array<{ id: string }>
      payments?: Array<{ cash_received?: number; cash_change?: number }>
    }>(
      await browserApi(page, `/api/v1/sales/${sale.id}`, adminToken), 'sale detail',
    )
    expect(saleDetail.payments?.[0]?.cash_received).toBe(20)
    expect(saleDetail.payments?.[0]?.cash_change).toBe(10)
    const returned = expectBody<{ id: string; refund_due: number }>(
      await browserApi(page, `/api/v1/sales/${sale.id}/returns`, adminToken, {
        method: 'POST', idempotencyKey: crypto.randomUUID(), body: {
          kind: 'return', reason: 'Synthetic lab return',
          items: [{ sale_item_id: saleDetail.items[0].id, qty: 1, restock: true }],
        },
      }), 'product return',
    )
    expect(returned.refund_due).toBe(10)
    const refund = expectBody<{ status: string }>(await browserApi(
      page, `/api/v1/finance/returns/${returned.id}/refunds`, adminToken,
      { method: 'POST', idempotencyKey: crypto.randomUUID(), body: {
        method: 'cash', amount: 10, provider: null, external_ref: null,
        cash_session_id: cash.id, notes: 'Synthetic cash refund',
      } },
    ), 'cash refund')
    expect(refund.status).toBe('settled')

    const account = expectBody<{ id: string }>(await browserApi(page, '/api/v1/finance/accounts', adminToken, {
      method: 'POST', idempotencyKey: crypto.randomUUID(), body: {
        kind: 'payable', description: `Synthetic supplier payable ${suffix}`, amount: 25.5, due_date: dueDate,
      },
    }), 'manual payable create')
    expectBody<JsonRecord>(await browserApi(page, `/api/v1/finance/accounts/payable/${account.id}/settle`, adminToken, {
      method: 'POST', idempotencyKey: crypto.randomUUID(), body: { method: 'transfer', note: 'Synthetic lab settlement' },
    }), 'manual payable settle')
    const from = new Date(Date.now() - 3 * 86_400_000).toISOString().slice(0, 10)
    const to = new Date(Date.now() + 86_400_000).toISOString().slice(0, 10)
    const report = expectBody<{ from: string; to: string; hourly: unknown[] }>(
      await browserApi(page, `/api/v1/finance/operational-reports?from=${from}&to=${to}`, adminToken), 'operational report',
    )
    expect(report.hourly.length).toBeGreaterThan(0)

    const close = expectBody<{ status: string; expected_cash: number; closing_difference: number }>(
      await browserApi(page, `/api/v1/cash/sessions/${cash.id}/close`, adminToken, {
        method: 'POST', body: { closing_amount: 107, notes: 'Synthetic cash count with difference' },
      }), 'cash close with declared difference',
    )
    expect(close.status).toBe('closed')
    expect(Number.isFinite(close.expected_cash)).toBe(true)
    expect(Number.isFinite(close.closing_difference)).toBe(true)
    expect(close.closing_difference).toBeCloseTo(107 - close.expected_cash, 2)

    const scarce = expectBody<{ id: string }>(await browserApi(page, '/api/v1/products', adminToken, {
      method: 'POST', body: {
        category_id: null, sku: `CI-RACE-${suffix}`, barcode: null, name: `Synthetic last unit ${suffix}`,
        description: null, unit: 'UN', cost_price: 4, price_cash: 10,
        promo_price: null, min_stock: 0, active: true,
      },
    }), 'concurrency product create')
    expectBody<JsonRecord>(await browserApi(page, '/api/v1/inventory/adjust', adminToken, {
      method: 'POST', body: { product_id: scarce.id, delta: 1, reason: 'Synthetic last-unit race', type: 'adjustment' },
    }), 'concurrency stock adjustment')
    const raceCash = expectBody<{ id: string }>(await browserApi(page, '/api/v1/cash/sessions/open', adminToken, {
      method: 'POST', body: { opening_amount: 0, notes: 'Synthetic two-terminal race' },
    }), 'concurrency cash session open')
    const raceBody = {
      cash_session_id: raceCash.id, customer_id: null, discount_value: 0,
      items: [{ product_id: scarce.id, qty: 1, discount_value: 0 }],
      payments: [{ method: 'cash', amount: 10, cash_received: 10, installments: 1 }],
    }
    const keyA = crypto.randomUUID()
    const keyB = crypto.randomUUID()
    const [raceA, raceB] = await Promise.all([
      browserApi(page, '/api/v1/sales', adminToken, { method: 'POST', idempotencyKey: keyA, body: raceBody }),
      browserApi(cashierPage, '/api/v1/sales', cashierToken, { method: 'POST', idempotencyKey: keyB, body: raceBody }),
    ])
    const winnerIndex = raceA.status >= 200 && raceA.status < 300 ? 0 : raceB.status >= 200 && raceB.status < 300 ? 1 : -1
    const loser = winnerIndex === 0 ? raceB : raceA
    expect(winnerIndex).not.toBe(-1)
    expect([409, 422]).toContain(loser.status)
    const winnerResult = expectBody<{ id: string }>(winnerIndex === 0 ? raceA : raceB, 'two-terminal winning sale')
    const winnerPage = winnerIndex === 0 ? page : cashierPage
    const winnerToken = winnerIndex === 0 ? adminToken : cashierToken
    const winnerKey = winnerIndex === 0 ? keyA : keyB
    const replay = expectBody<{ id: string; replayed: boolean }>(await browserApi(
      winnerPage, '/api/v1/sales', winnerToken,
      { method: 'POST', idempotencyKey: winnerKey, body: raceBody },
    ), 'two-terminal sale replay')
    expect(replay.id).toBe(winnerResult.id)
    expect(replay.replayed).toBe(true)
    const finalStock = expectBody<{ qty_on_hand: number }>(
      await browserApi(page, `/api/v1/products/${scarce.id}`, adminToken), 'concurrency final stock',
    )
    expect(finalStock.qty_on_hand).toBe(0)
    expectBody<JsonRecord>(await browserApi(page, `/api/v1/cash/sessions/${raceCash.id}/close`, adminToken, {
      method: 'POST', body: { closing_amount: 10, notes: 'Synthetic two-terminal close' },
    }), 'two-terminal cash close')

    await page.screenshot({ path: join(evidenceDir, 'installed-real-operations.png'), fullPage: true })
  } finally {
    await cashierContext.close()
  }
})

test('installed synthetic users switch companies and stay inside their memberships and roles', async ({ page, browser }) => {
  const sharedEmail = process.env.ESTERIUM_LAB_SHARED_EMAIL ?? ''
  const sharedPassword = process.env.ESTERIUM_LAB_SHARED_PASSWORD ?? ''
  const firstEmail = process.env.ESTERIUM_LAB_FIRST_EMAIL ?? ''
  const firstPassword = process.env.ESTERIUM_LAB_FIRST_PASSWORD ?? ''
  expect(process.env.ESTERIUM_INSTALLED_LAB).toBe('1')
  if (!sharedEmail || sharedPassword.length < 12 || !firstEmail || firstPassword.length < 12) {
    if (process.env.ESTERIUM_LAB_MULTI_COMPANY_REQUIRED === '1') {
      throw new Error('The signed disposable multi-company fixture credentials were not provided.')
    }
    test.skip(true, 'This installed-runtime job does not provision the signed multi-company fixture.')
  }

  const sharedToken = await loginSyntheticUi(page, sharedEmail, sharedPassword)
  const sharedMe = expectBody<{ tenant_id: string; roles: string[]; permissions: string[] }>(
    await browserApi(page, '/api/v1/auth/me', sharedToken), 'shared user company A identity',
  )
  expect(sharedMe.roles).toContain('manager')
  expect(sharedMe.permissions).toContain('product:write')
  const sharedTenants = expectBody<{ items: { id: string; legal_name: string }[] }>(
    await browserApi(page, '/api/v1/auth/tenants', sharedToken), 'shared user company membership list',
  )
  expect(sharedTenants.items).toHaveLength(2)
  const companyA = sharedTenants.items.find((tenant) => tenant.id === sharedMe.tenant_id)
  const companyB = sharedTenants.items.find((tenant) => tenant.legal_name === 'Esterium Homologation Synthetic Company [SYNTHETIC-2CO-01]')
  expect(companyA, 'shared user current company is an active listed membership').toBeDefined()
  expect(companyB).toBeDefined()

  await page.getByLabel('Selecionar empresa').selectOption(companyB!.id)
  const switchResponsePromise = page.waitForResponse((response) =>
    response.request().method() === 'POST' && response.url().endsWith('/api/v1/auth/switch-tenant'),
  )
  page.once('dialog', (dialog) => { void dialog.accept() })
  await page.getByRole('button', { name: 'Trocar', exact: true }).click()
  const switchResponse = await switchResponsePromise
  expect(switchResponse.status(), 'Shared user company B switch').toBe(200)
  const switched = await switchResponse.json() as { access_token?: string; tenant_id?: string }
  const companyBToken = switched.access_token ?? ''
  expect(switched.tenant_id).toBe(companyB!.id)
  expect(companyBToken).not.toBe('')
  await expect(page.getByLabel('Empresa ativa')).toContainText(companyB!.legal_name)

  const companyBMe = expectBody<{ tenant_id: string; roles: string[]; permissions: string[] }>(
    await browserApi(page, '/api/v1/auth/me', companyBToken), 'shared user company B identity',
  )
  expect(companyBMe.tenant_id).toBe(companyB!.id)
  expect(companyBMe.roles).toEqual(['cashier'])
  expect(companyBMe.permissions).toContain('sale:write')
  expect(companyBMe.permissions).not.toContain('product:write')
  expect(companyBMe.permissions).not.toContain('finance:read')
  expect(companyBMe.permissions).not.toContain('team:manage')
  const deniedProductWrite = await browserApi(page, '/api/v1/products', companyBToken, {
    method: 'POST', body: {},
  })
  expect(deniedProductWrite.status, 'Company B cashier cannot create a product').toBe(403)

  await page.goto('/products')
  await expect(page.getByRole('heading', { name: 'Produtos da loja' })).toBeVisible()
  await expect(page.getByText('Produto Sintético B', { exact: true })).toBeVisible()
  await expect(page.getByText('Produto Sintético A', { exact: true })).toHaveCount(0)
  await expect(page.getByText('Adicionar produto manualmente', { exact: true })).toHaveCount(0)

  const firstContext = await browser.newContext({ ignoreHTTPSErrors: false })
  try {
    const firstPage = await firstContext.newPage()
    const firstToken = await loginSyntheticUi(firstPage, firstEmail, firstPassword)
    const firstMe = expectBody<{ tenant_id: string; roles: string[]; permissions: string[] }>(
      await browserApi(firstPage, '/api/v1/auth/me', firstToken), 'company A only user identity',
    )
    const firstTenants = expectBody<{ items: { id: string; legal_name: string }[] }>(
      await browserApi(firstPage, '/api/v1/auth/tenants', firstToken), 'company A only user memberships',
    )
    expect(firstTenants.items).toHaveLength(1)
    expect(firstTenants.items[0].id).toBe(companyA!.id)
    expect(firstMe.tenant_id).toBe(companyA!.id)
    expect(firstMe.roles).toEqual(['cashier'])
    expect(firstMe.permissions).toContain('sale:write')
    expect(firstMe.permissions).not.toContain('product:write')
    await expect(firstPage.locator('#tenant-switch')).toHaveCount(0)
    await firstPage.goto('/products')
    await expect(firstPage.getByText('Produto Sintético A', { exact: true })).toBeVisible()
    await expect(firstPage.getByText('Produto Sintético B', { exact: true })).toHaveCount(0)
    const deniedSwitch = await browserApi(firstPage, '/api/v1/auth/switch-tenant', firstToken, {
      method: 'POST', body: { target_tenant_id: companyB!.id },
    })
    expect([400, 403]).toContain(deniedSwitch.status)

    const evidenceDir = process.env.ESTERIUM_LAB_EVIDENCE_DIR
    if (evidenceDir) {
      await page.screenshot({ path: join(evidenceDir, 'installed-multicompany-company-b-cashier.png'), fullPage: true })
      await firstPage.screenshot({ path: join(evidenceDir, 'installed-multicompany-company-a-only.png'), fullPage: true })
    }
  } finally {
    await firstContext.close()
  }
})
