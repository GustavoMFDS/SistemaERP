import { useEffect, useState } from 'react'
import { Link, NavLink, Outlet, useLocation, useNavigate } from 'react-router-dom'
import { APIError, apiJson, captureSessionGuard, errorMessage, runAuthTransition } from '../lib/api'
import { accountCashStorageKeys, accountScopedStorageKeys, clearScopedStorage, clearToken, getToken, hasUsableAccessToken, setToken, tokenScope } from '../lib/auth'
import { accountQueueLogoutState, getLegacyQueueCount, getQueueSummary, withIdleOfflineQueueLock, withOfflineQueueLock } from '../lib/offlineQueue'
import { useInstallApp } from '../lib/installApp'
import { APP_BRAND_NAME } from '../lib/brand'

const PRODUCTS_CACHE_NAMESPACE = 'sistemaemgo:productsCache:v2'

type MeResponse = {
  id: string
  email: string
  name: string
  tenant_id: string
  roles: string[]
  permissions: string[]
}

type Tenant = { id: string; legal_name: string; cnpj?: string }
type TenantListResponse = { items: Tenant[]; current_tenant_id: string }
type SwitchTenantResponse = { access_token: string; tenant_id: string }

function classNames(...xs: Array<string | false | undefined>): string {
  return xs.filter(Boolean).join(' ')
}

export default function Layout() {
  const navigate = useNavigate()
  const location = useLocation()
  const isPDV = location.pathname === '/pdv'
  const appInstall = useInstallApp()
  const [me, setMe] = useState<MeResponse | null>(null)
  const [meError, setMeError] = useState<string>('')
  const [logoutError, setLogoutError] = useState('')
  const [loggingOut, setLoggingOut] = useState(false)
  const [tenants, setTenants] = useState<Tenant[]>([])
  const [selectedTenantID, setSelectedTenantID] = useState('')
  const [tenantSwitchError, setTenantSwitchError] = useState('')
  const [switchingTenant, setSwitchingTenant] = useState(false)

  useEffect(() => {
    let cancelled = false
    Promise.all([
      apiJson<MeResponse>('/api/v1/auth/me'),
      apiJson<TenantListResponse>('/api/v1/auth/tenants'),
    ])
      .then(([data, tenantList]) => {
        if (!cancelled) {
          setMe(data)
          setTenants(tenantList.items)
          setSelectedTenantID(data.tenant_id || tenantList.current_tenant_id)
        }
      })
      .catch(() => {
        if (!cancelled) setMeError('Não foi possível carregar seus acessos. Atualize a página para tentar novamente.')
      })
    return () => {
      cancelled = true
    }
  }, [])

  const permissionSet = new Set(me?.permissions ?? [])
  const nav = [
    { to: '/home', label: 'Início', section: 'Principal', permission: null },
    { to: '/pdv', label: 'PDV', section: 'Vendas e clientes', permission: 'sale:write' },
    { to: '/customers', label: 'Clientes', section: 'Vendas e clientes', permission: 'customer:read' },
    { to: '/returns', label: 'Devoluções/Trocas', section: 'Vendas e clientes', permission: 'sale:return' },
    { to: '/products', label: 'Produtos', section: 'Produtos e estoque', permission: 'product:read' },
    { to: '/inventory', label: 'Estoque', section: 'Produtos e estoque', permission: 'inventory:read' },
    { to: '/stock-movements', label: 'Movimentações', section: 'Produtos e estoque', permission: 'inventory:read' },
    { to: '/imports', label: 'Histórico de importações', section: 'Produtos e estoque', permission: 'imports:history' },
    { to: '/purchases', label: 'Compras', section: 'Produtos e estoque', permission: 'procurement:read' },
    { to: '/finance', label: 'Financeiro', section: 'Administração', permission: 'finance:read' },
    { to: '/reports', label: 'Relatórios', section: 'Administração', permission: 'finance:read' },
    { to: '/staff', label: 'Funcionários', section: 'Administração', permission: 'team:manage' },
    { to: '/fiscal', label: 'Fiscal', section: 'Administração', permission: 'invoice:read' },
    { to: '/setup', label: 'Configurar loja', section: 'Administração', permission: null },
  ].filter((item) => item.permission === null ||
    (item.permission === 'imports:history'
      ? permissionSet.has('product:write') || permissionSet.has('inventory:adjust')
      : permissionSet.has(item.permission)))
  const mainPaths = new Set(['/home', '/pdv', '/products', '/inventory'])
  const mainLinks = nav.filter((item) => mainPaths.has(item.to))
  const extraLinks = nav.filter((item) => !mainPaths.has(item.to))

  async function logout() {
    if (loggingOut) return
    setLogoutError('')
    setLoggingOut(true)
    try {
      const assertSession = captureSessionGuard()
      const loggedOut = await withOfflineQueueLock(async () => {
        // Keep queue -> auth lock order consistent with company switching.
        return runAuthTransition(async () => {
          assertSession()
          const legacyPending = getLegacyQueueCount()
          if (legacyPending > 0) {
            throw new Error(`Há ${legacyPending} registro(s) antigo(s) neste dispositivo que precisam de atenção. Abra o PDV e escolha “Importar para revisão” ou descarte esses registros antes de sair.`)
          }
          const pending = accountQueueLogoutState()
          if (pending.total > 0) {
            throw new Error(`Há ${pending.total} venda(s) guardada(s) neste dispositivo. Confira as pendências de todos os CNPJs desta conta antes de sair.`)
          }
          const keys = [
            ...accountCashStorageKeys(),
            ...accountScopedStorageKeys(PRODUCTS_CACHE_NAMESPACE),
          ]
          // Capture exact account keys before revocation. Never delete carts,
          // import recovery, legacy/unowned data, or another account's records.
          await apiJson('/api/v1/auth/logout', { method: 'POST' })
          for (const key of keys) {
            try { localStorage.removeItem(key) } catch {
              // Server revocation succeeded. Do not retain live access or
              // pretend it failed because local storage cleanup was blocked.
              console.warn('Logout confirmado; limpeza local indisponível.')
            }
          }
          // A legacy writer may not honor Web Locks. Never delete a queue
          // that changed while the server confirmed revocation. This is a
          // best-effort check, not a cross-tab atomic compare-and-delete.
          for (const { key, raw } of pending.emptyQueues) {
            try {
              if (localStorage.getItem(key) === raw) localStorage.removeItem(key)
            } catch {
              console.warn('Logout confirmado; limpeza local indisponível.')
            }
          }
          clearToken()
          return true
        }, 'logout')
      }, true)
      if (loggedOut) navigate('/login', { replace: true })
    } catch (error) {
      const message = error instanceof Error ? error.message : ''
      setLogoutError(message.startsWith('Há ') ? message : 'Não foi possível confirmar a saída com segurança. Confira sua conexão e tente novamente.')
    } finally {
      setLoggingOut(false)
    }
  }

  async function switchTenant() {
    if (switchingTenant || !me) return
    const destination = tenants.find((tenant) => tenant.id === selectedTenantID)
    if (!destination || destination.id === me.tenant_id) return
    const source = tenants.find((tenant) => tenant.id === me.tenant_id)
    if (!window.confirm(`Trocar de ${source?.legal_name ?? 'empresa atual'} para ${destination.legal_name}? Caixas e dados locais permanecem separados por empresa.`)) return

    setTenantSwitchError('')
    setSwitchingTenant(true)
    try {
      const switched = await withIdleOfflineQueueLock(async () => {
        const legacy = getLegacyQueueCount()
        const queued = getQueueSummary().total
        if (legacy > 0 || queued > 0) {
          throw new Error(`A troca está bloqueada: há ${queued} registro(s) na fila atual e ${legacy} registro(s) legado(s). Envie, revise ou descarte cada registro no PDV antes de trocar de empresa.`)
        }

        return runAuthTransition(async () => {
          const previous = JSON.parse(tokenScope(getToken())) as [string, string, string, number]
          const result = await apiJson<SwitchTenantResponse>('/api/v1/auth/switch-tenant', {
            method: 'POST',
            body: { target_tenant_id: destination.id },
          })
          if (!hasUsableAccessToken(Date.now(), result.access_token)) {
            throw new Error('O servidor retornou uma sessão inválida para a empresa selecionada.')
          }
          const next = JSON.parse(tokenScope(result.access_token)) as [string, string, string, number]
          if (result.tenant_id !== destination.id || next[0] !== destination.id ||
              next[1] !== previous[1] || next[2] !== previous[2] || next[3] !== previous[3] + 1) {
            throw new Error('A sessão retornada não corresponde à troca solicitada.')
          }
          setToken(result.access_token)
          clearScopedStorage(PRODUCTS_CACHE_NAMESPACE)
          return result
        }, 'switch')
      })

      setMe(null)
      navigate('/home', { replace: true })
      const [nextMe, nextTenants] = await Promise.all([
        apiJson<MeResponse>('/api/v1/auth/me'),
        apiJson<TenantListResponse>('/api/v1/auth/tenants'),
      ])
      if (nextMe.tenant_id !== switched.tenant_id || nextTenants.current_tenant_id !== switched.tenant_id) {
        throw new Error('A empresa ativa não corresponde à sessão atual. Atualize a página para sincronizar.')
      }
      setMe(nextMe)
      setTenants(nextTenants.items)
      setSelectedTenantID(switched.tenant_id)
      setMeError('')
    } catch (error: unknown) {
      const message = error instanceof APIError && error.status === 409
        ? 'A sessão mudou em outra aba. Atualize a página antes de trocar de empresa.'
        : errorMessage(error)
      setTenantSwitchError(message)
    } finally {
      setSwitchingTenant(false)
    }
  }

  const activeTenant = tenants.find((tenant) => tenant.id === me?.tenant_id)

  return (
    <div className="min-h-full">
      <a
        href="#conteudo-principal"
        className="sr-only focus:not-sr-only focus:fixed focus:left-4 focus:top-4 focus:z-50 focus:rounded-md focus:bg-white focus:px-4 focus:py-2 focus:text-sm focus:font-semibold focus:shadow-lg"
      >
        Pular para o conteúdo
      </a>
      <header className="border-b bg-white">
        <div className="mx-auto flex max-w-[1680px] flex-wrap items-center justify-between gap-3 px-4 py-3 lg:px-6">
          <Link to="/home" className="text-sm font-semibold">
            <span aria-hidden="true" className="mr-1.5 text-blue-600">✦</span>
            {APP_BRAND_NAME}
          </Link>
          <div className="flex flex-wrap items-center gap-2 sm:gap-3">
            {appInstall.available ? (
              <button type="button" onClick={() => void appInstall.install()}
                className="rounded-md border px-2 py-1 text-xs hover:bg-gray-50">
                Instalar aplicativo
              </button>
            ) : null}
            <details className="relative text-xs">
              <summary className="cursor-pointer rounded-md border px-2 py-1 hover:bg-gray-50">
                Usar como app
              </summary>
              <div className="absolute right-0 z-20 mt-2 w-64 rounded-md border bg-white p-3 text-gray-700 shadow-lg">
                <p className="font-semibold">Instalar no seu dispositivo</p>
                <p className="mt-1">Android/Chrome: menu ⋮ → Instalar aplicativo ou Adicionar à tela inicial.</p>
                <p className="mt-1">iPhone/Safari: Compartilhar → Adicionar à Tela de Início.</p>
                <p className="mt-1">Computador: ícone de instalação na barra do navegador, quando disponível.</p>
                <p className="mt-2 text-amber-800">Para usar a loja, o servidor precisa estar configurado e acessível. Não desinstale ou limpe dados com vendas offline pendentes.</p>
              </div>
            </details>
            <div className="hidden text-xs text-gray-600 sm:block">
              {me ? (
                <span>{me.name}{me.email ? ' · ' + me.email : ''}</span>
              ) : meError ? (
                <span className="text-red-600">Acessos indisponíveis</span>
              ) : (
                <span>Carregando...</span>
              )}
            </div>
            <div className="text-xs text-gray-700" aria-label="Empresa ativa">
              <span className="text-gray-500">Empresa: </span>
              <span className="font-semibold">{activeTenant?.legal_name ?? (me ? me.tenant_id : 'Carregando…')}</span>
            </div>
            {tenants.length > 1 ? (
              <div className="flex items-center gap-1">
                <label htmlFor="tenant-switch" className="sr-only">Selecionar empresa</label>
                <select id="tenant-switch" value={selectedTenantID}
                  onChange={(event) => setSelectedTenantID(event.target.value)}
                  disabled={switchingTenant || !me}
                  className="max-w-44 rounded-md border px-2 py-1 text-xs disabled:opacity-60">
                  {tenants.map((tenant) => <option key={tenant.id} value={tenant.id}>{tenant.legal_name}</option>)}
                </select>
                <button type="button" onClick={() => void switchTenant()}
                  disabled={switchingTenant || !me || selectedTenantID === me.tenant_id}
                  className="rounded-md border px-2 py-1 text-xs hover:bg-gray-50 disabled:opacity-60">
                  {switchingTenant ? 'Trocando…' : 'Trocar'}
                </button>
              </div>
            ) : null}
            <button
              type="button"
              onClick={() => void logout()}
              disabled={loggingOut}
              className="rounded-md border px-2 py-1 text-xs hover:bg-gray-50 disabled:opacity-60"
            >
              {loggingOut ? 'Saindo…' : 'Sair'}
            </button>
          </div>
        </div>
      </header>

      {meError ? (
        <div role="alert" className="mx-auto mt-3 max-w-6xl rounded-md border border-amber-300 bg-amber-50 px-4 py-3 text-sm text-amber-900">
          {meError}
        </div>
      ) : null}
      {logoutError ? (
        <div role="alert" className="mx-auto mt-3 max-w-6xl rounded-md border border-red-200 bg-red-50 px-4 py-3 text-sm text-red-700">
          {logoutError}
        </div>
      ) : null}
      {tenantSwitchError ? (
        <div role="alert" className="mx-auto mt-3 max-w-6xl rounded-md border border-amber-300 bg-amber-50 px-4 py-3 text-sm text-amber-900">
          {tenantSwitchError}
        </div>
      ) : null}

      <div className={classNames(
        'mx-auto grid max-w-[1680px] grid-cols-1 items-start gap-5 px-4 py-5 lg:grid-cols-[210px_minmax(0,1fr)] lg:gap-6 lg:px-6',
      )}>
        <aside className="min-w-0 lg:sticky lg:top-5">
          <nav aria-label="Navegação principal" aria-busy={!me && !meError} className="rounded-xl border border-slate-200 bg-white p-3 shadow-sm">
            <p className="px-2 pb-2 text-xs font-bold text-slate-500">Acessos principais</p>
            <div className="grid grid-cols-2 gap-1 sm:grid-cols-4 lg:grid-cols-1">
              {mainLinks.map((item) => (
                <NavLink key={item.to} to={item.to}
                  className={({ isActive }) => classNames(
                    'block rounded-lg px-3 py-2.5 text-center text-sm font-medium transition-colors focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-slate-700 lg:text-left',
                    isActive ? 'bg-slate-900 font-semibold text-white' : 'text-slate-700 hover:bg-slate-100',
                  )}
                >
                  {item.label}
                </NavLink>
              ))}
            </div>
            {extraLinks.length > 0 ? (
              <details key={location.pathname} open={extraLinks.some((item) => item.to === location.pathname)} className="mt-3 border-t border-slate-200 pt-3">
                <summary className="cursor-pointer rounded-lg px-3 py-2 text-sm font-semibold text-slate-700 hover:bg-slate-50 focus-visible:outline focus-visible:outline-2 focus-visible:outline-slate-700">
                  Mais áreas do sistema
                </summary>
                <div className="mt-2 grid grid-cols-2 gap-1 sm:grid-cols-3 lg:grid-cols-1">
                  {extraLinks.map((item) => (
                    <NavLink key={item.to} to={item.to}
                      className={({ isActive }) => classNames(
                        'block rounded-lg px-3 py-2 text-sm transition-colors focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-slate-700',
                        isActive ? 'bg-slate-900 font-semibold text-white' : 'text-slate-700 hover:bg-slate-100',
                      )}
                    >
                      {item.label}
                    </NavLink>
                  ))}
                </div>
              </details>
            ) : null}
          </nav>
        </aside>
        <main id="conteudo-principal" tabIndex={-1} className="min-w-0" inert={switchingTenant}>
          <div className={isPDV
            ? 'min-w-0'
            : 'min-w-0 rounded-xl border border-slate-200 bg-white p-4 shadow-sm sm:p-6'}>
            <Outlet />
          </div>
        </main>
      </div>
    </div>
  )
}
