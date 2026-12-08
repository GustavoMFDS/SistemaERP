import { clearToken, getToken, hasUsableAccessToken, setToken, tokenScope } from './auth'

let refreshPromise: Promise<boolean> | null = null
let authTransitionTail: Promise<void> = Promise.resolve()

// A marker carries no credentials or identity. Other tabs must discard
// access state when an explicit login/logout changes the shared session.
const SESSION_CHANGE_KEY = 'esterium:auth-session-change:v1'
const AUTH_LOCK = 'esterium:auth-cookie-transition:v1'
function readSessionChange(): string {
  try { return localStorage.getItem(SESSION_CHANGE_KEY) ?? '' } catch { return '' }
}
let observedSessionChange = readSessionChange()
function syncSessionChange(): void {
  const current = readSessionChange()
  if (current !== observedSessionChange) {
    observedSessionChange = current
    clearToken()
  }
}
window.addEventListener('storage', (event) => {
  if (event.key === SESSION_CHANGE_KEY || event.key === null) syncSessionChange()
})

// Bind deferred browser work to the session that requested it. A refresh in
// the same generation may replace the token while the work is waiting.
export function captureSessionGuard(): () => void {
  const marker = observedSessionChange
  const scope = tokenScope(getToken())
  const usable = hasUsableAccessToken()
  return () => {
    syncSessionChange()
    if (marker !== observedSessionChange || scope !== tokenScope(getToken()) ||
        usable !== hasUsableAccessToken() || (usable && !scope)) {
      throw new Error('A sessão mudou. Confira a empresa ativa antes de tentar novamente.')
    }
  }
}

function publishSessionChange(): void {
  const marker = Array.from(crypto.getRandomValues(new Uint32Array(4))).join('-')
  try {
    localStorage.setItem(SESSION_CHANGE_KEY, marker)
    observedSessionChange = marker
  } catch { /* Storage unavailable: same-tab protection still applies. */ }
}

// Serialize cookie writes in this tab and, where Web Locks is available,
// across tabs of the same origin. Do not share bearer tokens via storage.
export function runAuthTransition<T>(work: () => Promise<T>, kind: 'refresh' | 'login' | 'logout' | 'switch' = 'refresh'): Promise<T> {
  const expected = observedSessionChange
  const execute = async () => {
    syncSessionChange()
    if (kind !== 'login' && expected !== observedSessionChange) {
      throw new Error('Session changed in another tab')
    }
    const value = await work()
    if (kind !== 'refresh') publishSessionChange()
    return value
  }
  const result = authTransitionTail.then(() => {
    if (kind === 'switch' && !navigator.locks) {
      throw new Error('Este navegador não permite sincronizar a sessão entre abas; atualize o navegador antes de trocar de empresa.')
    }
    return navigator.locks ? navigator.locks.request(AUTH_LOCK, execute) : execute()
  })
  authTransitionTail = result.then(() => undefined, () => undefined)
  return result
}
export class APIError extends Error {
  status: number
  bodyText?: string

  constructor(status: number, message: string, bodyText?: string) {
    super(message)
    this.status = status
    this.bodyText = bodyText
  }
}

export function errorMessage(error: unknown): string {
  if (error instanceof APIError) return error.message
  if (error instanceof Error) return error.message
  return String(error)
}

function baseUrl(): string {
  return (import.meta.env.VITE_API_BASE_URL ?? (import.meta.env.DEV ? 'http://localhost:8080' : '')).replace(
    /\/$/,
    '',
  )
}

function buildUrl(path: string): string {
  if (path.startsWith('http://') || path.startsWith('https://')) return path
  const normalized = path.startsWith('/') ? path : `/${path}`
  return `${baseUrl()}${normalized}`
}

// Do not deliver a successful old-session response to a replacement session.
// This also protects permission reads and local download/print side effects.
function assertResponseSession(original: string): void {
  if (!original) return
  syncSessionChange()
  const scope = tokenScope(original)
  if (!scope || tokenScope(getToken()) !== scope) {
    throw new Error('Session changed while request was in flight')
  }
}

function isCookieTransition(path: string): boolean {
  return /\/api\/v1\/auth\/(?:login|refresh|logout|switch-tenant)(?:[?#]|$)/.test(path)
}

export async function apiJson<T>(
  path: string,
  init: Omit<RequestInit, 'body'> & { body?: unknown } = {},
): Promise<T> {
  return apiJsonInternal<T>(path, init, true)
}

async function apiJsonInternal<T>(
  path: string,
  init: Omit<RequestInit, 'body'> & { body?: unknown } = {},
  allowRefresh: boolean,
): Promise<T> {
  const token = getToken()

  const headers = new Headers(init.headers)
  headers.set('Accept', 'application/json')
  if (!headers.has('Content-Type') && init.body !== undefined) {
    headers.set('Content-Type', 'application/json')
  }
  if (token) headers.set('Authorization', `Bearer ${token}`)

  const res = await fetch(buildUrl(path), {
    ...init,
    headers,
    credentials: 'include',
    body:
      init.body === undefined
        ? undefined
        : typeof init.body === 'string'
          ? init.body
          : JSON.stringify(init.body),
  })

  if (!res.ok) {
    if (res.status === 401 && allowRefresh && !path.includes('/api/v1/auth/')) {
      const refreshed = await refreshForRetry(token)
      if (refreshed) return apiJsonInternal<T>(path, init, false)
    }
    const text = await res.text().catch(() => '')
    let message = `HTTP ${res.status}`
    try {
      const parsed = JSON.parse(text) as { message?: string }
      if (parsed.message) message = parsed.message
    } catch {
      // keep fallback
    }
    throw new APIError(res.status, message, text)
  }

  const ct = res.headers.get('content-type') ?? ''
  if (ct.includes('application/json')) {
    const value = (await res.json()) as T
    if (!isCookieTransition(path)) assertResponseSession(token)
    return value
  }

  // Fallback: backend sometimes returns plain text
  const text = await res.text()
  if (!isCookieTransition(path)) assertResponseSession(token)
  return text as unknown as T
}

export function refreshAccessToken(): Promise<boolean> {
  if (refreshPromise) return refreshPromise

  const original = getToken()
  refreshPromise = runAuthTransition(() => getToken() === original ? performRefresh() : Promise.resolve(false)).catch(() => false).finally(() => {
    refreshPromise = null
  })
  return refreshPromise
}

async function refreshForRetry(original: string): Promise<boolean> {
  syncSessionChange()
  const scope = tokenScope(original)
  if (!scope || tokenScope(getToken()) !== scope) return false
  if (getToken() !== original && hasUsableAccessToken()) return true
  return (await refreshAccessToken()) && hasUsableAccessToken() && tokenScope(getToken()) === scope
}

async function performRefresh(): Promise<boolean> {
  const original = getToken()
  const scope = tokenScope(original)
  try {
    const token = await apiJsonInternal<{ access_token: string }>(
      '/api/v1/auth/refresh',
      { method: 'POST' },
      false,
    )
    // A late response must not overwrite a newer login or logout.
    if (getToken() !== original) return false
    if (!hasUsableAccessToken(Date.now(), token.access_token) ||
        (original && (!scope || tokenScope(token.access_token) !== scope))) {
      clearToken()
      return false
    }
    setToken(token.access_token)
    return true
  } catch (error: unknown) {
    // A 401 means the credential is terminal. Backend outages and session
    // conflicts must leave the current access state and HttpOnly cookie alone.
    if (getToken() === original && error instanceof APIError && (error.status === 401 || error.status === 409)) clearToken()
    return false
  }
}

export async function apiDownload(
  path: string,
  fileName: string,
  mime = 'application/octet-stream',
): Promise<void> {
  return apiDownloadInternal(path, fileName, mime, true)
}

async function apiDownloadInternal(
  path: string,
  fileName: string,
  mime: string,
  allowRefresh: boolean,
): Promise<void> {
  const token = getToken()
  const headers = new Headers()
  if (token) headers.set('Authorization', `Bearer ${token}`)

  const res = await fetch(buildUrl(path), { headers, credentials: 'include' })
  if (!res.ok) {
    if (res.status === 401 && allowRefresh) {
      const refreshed = await refreshForRetry(token)
      if (refreshed) return apiDownloadInternal(path, fileName, mime, false)
    }
    const text = await res.text().catch(() => '')
    let message = `HTTP ${res.status}`
    try {
      const parsed = JSON.parse(text) as { message?: string }
      if (parsed.message) message = parsed.message
    } catch {
      // keep fallback
    }
    throw new APIError(res.status, message, text)
  }

  const blob = await res.blob()
  assertResponseSession(token)
  const url = URL.createObjectURL(new Blob([blob], { type: mime }))
  try {
    const a = document.createElement('a')
    a.href = url
    a.download = fileName
    document.body.appendChild(a)
    a.click()
    a.remove()
  } finally {
    URL.revokeObjectURL(url)
  }
}

export async function apiOpenPrintable(path: string, autoPrint = false): Promise<void> {
  const popup = window.open('about:blank', '_blank')
  if (!popup) throw new Error('O navegador bloqueou a nova aba de impressão.')
  popup.opener = null
  try {
    await apiOpenPrintableInternal(path, popup, true, autoPrint)
  } catch (error) {
    popup.close()
    throw error
  }
}

async function apiOpenPrintableInternal(
  path: string,
  popup: Window,
  allowRefresh: boolean,
  autoPrint: boolean,
): Promise<void> {
  const token = getToken()
  const headers = new Headers({ Accept: 'text/html' })
  if (token) headers.set('Authorization', `Bearer ${token}`)

  const res = await fetch(buildUrl(path), { headers, credentials: 'include' })
  if (!res.ok) {
    if (res.status === 401 && allowRefresh) {
      const refreshed = await refreshForRetry(token)
      if (refreshed) return apiOpenPrintableInternal(path, popup, false, autoPrint)
    }
    const text = await res.text().catch(() => '')
    let message = `HTTP ${res.status}`
    try {
      const parsed = JSON.parse(text) as { message?: string }
      if (parsed.message) message = parsed.message
    } catch {
      // keep fallback
    }
    throw new APIError(res.status, message, text)
  }

  const blob = await res.blob()
  assertResponseSession(token)
  const url = URL.createObjectURL(new Blob([blob], { type: 'text/html' }))
  if (autoPrint) {
    // A single user click opens the popup. When the authorized DANFE HTML
    // loads, show the OS printing dialog, never silently print on a device.
    popup.onload = () => {
      popup.onload = null
      popup.focus()
      popup.print()
    }
  }
  popup.location.replace(url)
  window.setTimeout(() => URL.revokeObjectURL(url), 60_000)
}

