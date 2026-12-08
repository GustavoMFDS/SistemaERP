const LEGACY_CASH_SESSION_KEY = 'cash_session_id'
const CASH_SESSION_NAMESPACE = 'sistemaemgo:cashSession:v2'

let accessToken = ''

type TokenListener = (token: string) => void
const tokenListeners = new Set<TokenListener>()

function emitToken(): void {
  for (const listener of tokenListeners) listener(accessToken)
}

export function subscribeToken(listener: TokenListener): () => void {
  tokenListeners.add(listener)
  return () => tokenListeners.delete(listener)
}

type AccessClaims = {
  sub?: string
  tenant_id?: string
  exp?: number
  sid?: string
  session_gen?: number
}

export function getToken(): string {
  return accessToken
}

export function setToken(token: string): void {
  accessToken = token
  emitToken()
}

export function clearToken(): void {
  accessToken = ''
  // Revocation of in-memory access must not depend on browser storage.
  try { sessionStorage.removeItem('auth_token') } catch { /* Storage unavailable. */ }
  try { localStorage.removeItem('auth_token') } catch { /* Storage unavailable. */ }
  emitToken()
}

function decodeAccessClaims(token: string): AccessClaims | null {
  const parts = token.split('.')
  if (parts.length < 2) return null
  try {
    const base64 = parts[1].replace(/-/g, '+').replace(/_/g, '/')
    const padded = base64.padEnd(Math.ceil(base64.length / 4) * 4, '=')
    return JSON.parse(atob(padded)) as AccessClaims
  } catch {
    return null
  }
}

export function hasUsableAccessToken(nowMs = Date.now(), token = accessToken): boolean {
  const claims = decodeAccessClaims(token)
  if (!claims?.sub || !claims.tenant_id || typeof claims.exp !== 'number') return false
  return claims.exp * 1000 > nowMs
}

// Identity comparison only; expired claims cannot authorize access.
export function tokenScope(token: string): string {
  const claims = decodeAccessClaims(token)
  if (!claims?.sub || !claims.tenant_id) return ''
  // Legacy claims can only compare with other legacy claims. The new backend
  // rejects legacy credentials; never replay an old request after re-login.
  if (claims.sid === undefined && claims.session_gen === undefined) {
    return JSON.stringify([claims.tenant_id, claims.sub])
  }
  if (typeof claims.sid !== 'string' || !claims.sid ||
      typeof claims.session_gen !== 'number' ||
      !Number.isSafeInteger(claims.session_gen) || claims.session_gen < 1) return ''
  return JSON.stringify([claims.tenant_id, claims.sub, claims.sid, claims.session_gen])
}

export function getSessionScope(): string {
  if (!hasUsableAccessToken()) return ''
  const claims = decodeAccessClaims(accessToken)
  if (!claims?.sub || !claims.tenant_id) return ''
  return `${claims.tenant_id}:${claims.sub}`
}

export function scopedStorageKey(namespace: string): string | null {
  const scope = getSessionScope()
  return scope ? `${namespace}:${encodeURIComponent(scope)}` : null
}

// Only keys in the exact namespace and exact authenticated account are
// eligible. Other accounts, unscoped legacy data and recovery drafts are not.
export function accountScopedStorageKeys(namespace: string): string[] {
  const scope = getSessionScope()
  if (!scope) throw new Error('authenticated tenant/user scope is required')
  const user = decodeAccessClaims(accessToken)?.sub
  if (!user || user.includes(':')) throw new Error('invalid account scope')
  const prefix = namespace + ':'
  const keys: string[] = []
  for (let i = 0; i < localStorage.length; i++) {
    const key = localStorage.key(i)
    if (!key?.startsWith(prefix)) continue
    let decoded: string
    try { decoded = decodeURIComponent(key.slice(prefix.length)) } catch { continue }
    const parts = decoded.split(':')
    if (parts.length === 2 && parts[0] && parts[1] === user) keys.push(key)
  }
  return keys
}

export function accountCashStorageKeys(): string[] {
  return accountScopedStorageKeys(CASH_SESSION_NAMESPACE)
}

export function clearScopedStorage(namespace: string): void {
  const key = scopedStorageKey(namespace)
  if (key) localStorage.removeItem(key)
}

export function getCashSessionId(): string {
  const key = scopedStorageKey(CASH_SESSION_NAMESPACE)
  return key ? (localStorage.getItem(key) ?? '') : ''
}

export function setCashSessionId(id: string): void {
  const key = scopedStorageKey(CASH_SESSION_NAMESPACE)
  if (!key) throw new Error('authenticated tenant/user scope is required')
  localStorage.setItem(key, id)
  localStorage.removeItem(LEGACY_CASH_SESSION_KEY)
}

export function clearCashSessionId(): void {
  clearScopedStorage(CASH_SESSION_NAMESPACE)
  localStorage.removeItem(LEGACY_CASH_SESSION_KEY)
}
