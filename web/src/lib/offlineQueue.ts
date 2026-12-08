import { APIError, apiJson, captureSessionGuard, errorMessage } from './api'
import { accountScopedStorageKeys, scopedStorageKey } from './auth'

type QueueState = 'pending' | 'attention'
export type AttentionReason = 'expired' | 'request_rejected' | 'legacy_migration' | 'retention_expired' | 'retention_unknown' | 'price_changed' | 'price_snapshot_missing'

export type QueuedRequest = {
  id: string
  createdAt: number
  intentCreatedAt?: number
  method: string
  path: string
  body?: unknown
  headers?: Record<string, string>
  state?: QueueState
  attentionReason?: AttentionReason
  lastError?: string
  lastAttemptAt?: number
}

export type QueueSummary = {
  pending: number
  attention: number
  total: number
}

const LEGACY_QUEUE_KEY = 'sistemaemgo:offlineQueue:v1'
const QUEUE_NAMESPACE = 'sistemaemgo:offlineQueue:v2'
const OFFLINE_QUEUE_LOCK = 'sistemaemgo:offline-queue:v1'
const QUEUE_TTL_MS = 24 * 60 * 60 * 1000
// The backend retains idempotency keys for 30 days. Leave a two-day margin.
const SAFE_REPLAY_MS = 28 * 24 * 60 * 60 * 1000

function queueKey(): string | null {
  return scopedStorageKey(QUEUE_NAMESPACE)
}

// Serialize queue changes and session transitions across tabs. Company switch
// requires Web Locks; ordinary queue use keeps the same-tab fallback.
export async function withOfflineQueueLock<T>(work: () => T | Promise<T>, requireWebLocks = false): Promise<T> {
  if (!navigator.locks) {
    if (requireWebLocks) throw new Error('Este navegador não permite sincronizar a fila entre abas; atualize o navegador antes de trocar de empresa.')
    return await work()
  }
  return navigator.locks.request(OFFLINE_QUEUE_LOCK, async () => await work())
}

export async function withIdleOfflineQueueLock<T>(work: () => Promise<T>): Promise<T> {
  if (!navigator.locks) throw new Error('Este navegador não permite sincronizar a fila entre abas; atualize o navegador antes de trocar de empresa.')
  return navigator.locks.request(OFFLINE_QUEUE_LOCK, { ifAvailable: true }, (lock) => {
    if (!lock) throw new Error('A troca está bloqueada: há uma operação da fila em andamento. Aguarde a conclusão e tente novamente.')
    return work()
  })
}

function withQueueMutation<T>(work: (assertSession: () => void) => T | Promise<T>): Promise<T> {
  const assertSession = captureSessionGuard()
  return withOfflineQueueLock(() => {
    assertSession()
    return work(assertSession)
  })
}

function safeJsonParse<T>(raw: string | null): T | null {
  if (!raw) return null
  try {
    return JSON.parse(raw) as T
  } catch {
    return null
  }
}

function isValidQueueItem(x: unknown): x is QueuedRequest {
  if (!x || typeof x !== 'object') return false
  const item = x as Partial<QueuedRequest>
  return Boolean(
      typeof item.id === 'string' &&
      typeof item.createdAt === 'number' &&
      typeof item.method === 'string' &&
      typeof item.path === 'string',
  )
}

function readLegacyQueueData(): unknown[] {
  const raw = localStorage.getItem(LEGACY_QUEUE_KEY)
  if (raw === null || raw.trim() === '') return []
  try {
    const parsed: unknown = JSON.parse(raw)
    return Array.isArray(parsed) ? parsed : [parsed]
  } catch {
    return [raw]
  }
}

function unreadableQueueCount(): number {
  const key = queueKey()
  if (!key) return 0
  const raw = localStorage.getItem(key)
  if (raw === null || raw.trim() === '') return 0
  const parsed = safeJsonParse<unknown>(raw)
  if (!Array.isArray(parsed)) return 1
  return parsed.filter((item) => !isValidQueueItem(item)).length
}

function retentionBlock(item: QueuedRequest, now: number): AttentionReason | null {
  if (item.attentionReason === 'retention_unknown') return 'retention_unknown'
  if (item.attentionReason === 'retention_expired') return 'retention_expired'
  const original = item.intentCreatedAt
  if (typeof original !== 'number' || !Number.isFinite(original) || original <= 0 ||
      !Number.isFinite(item.createdAt) || item.createdAt <= 0 || original > now || item.createdAt > now) {
    return 'retention_unknown'
  }
  // The earlier timestamp is authoritative if legacy data is inconsistent.
  return now - Math.min(original, item.createdAt) >= SAFE_REPLAY_MS ? 'retention_expired' : null
}

function applyRetentionBlock(item: QueuedRequest, reason: AttentionReason): void {
  item.state = 'attention'
  item.attentionReason = reason
  item.lastError = reason === 'retention_unknown'
    ? 'A idade original da venda não é confiável. Confira no servidor; não reenvie nem vincule a outro caixa.'
    : 'Venda fora do prazo seguro de reenvio (28 dias). Confira no servidor antes de descartar ou ajustar manualmente.'
}

// The current server treats legacy unit_price as deprecated and ignores it.
// Only the original expected_unit_price is an enforceable price assertion.
function saleHasPriceSnapshots(item: QueuedRequest): boolean {
  if (!item.path.includes('/api/v1/sales')) return true
  if (!item.body || typeof item.body !== 'object') return false
  const { items } = item.body as { items?: unknown }
  if (!Array.isArray(items) || items.length === 0) return false
  return items.every((raw: unknown) => {
    if (!raw || typeof raw !== 'object') return false
    const price = (raw as { expected_unit_price?: unknown }).expected_unit_price
    return typeof price === 'number' && Number.isFinite(price) && price > 0
  })
}

function loadQueue(persistChanges = true): QueuedRequest[] {
  const key = queueKey()
  if (!key) return []

  const parsed = safeJsonParse<QueuedRequest[]>(localStorage.getItem(key))
  const raw = localStorage.getItem(key)
  if (!parsed || !Array.isArray(parsed)) {
    if (persistChanges && raw !== null && raw.trim() !== '') {
      throw new Error('A fila contém dados que não podem ser lidos. A troca de empresa foi bloqueada para preservar esses registros.')
    }
    return []
  }

  const unreadable = parsed.some((item) => !isValidQueueItem(item))
  if (unreadable && persistChanges) {
    throw new Error('A fila contém dados que não podem ser lidos. A troca de empresa foi bloqueada para preservar esses registros.')
  }

  const now = Date.now()
  let changed = false
  const valid = parsed.filter((x) => {
    const ok = isValidQueueItem(x)
    if (!ok) changed = true
    return ok
  })

  for (const item of valid) {
    if (!item.state) {
      item.state = 'pending'
      changed = true
    }
    if (item.intentCreatedAt === undefined && item.lastAttemptAt === undefined &&
        item.attentionReason !== 'retention_unknown') {
      item.intentCreatedAt = item.createdAt
      changed = true
    }
    // Older clients reset createdAt on retries. An attempt without an original
    // timestamp is ambiguous: preserve evidence but refuse any replay.
    const blocked = retentionBlock(item, now)
    if (blocked) {
      if (item.state !== 'attention' || item.attentionReason !== blocked) {
        applyRetentionBlock(item, blocked)
        changed = true
      }
      continue
    }
    if (!saleHasPriceSnapshots(item)) {
      if (item.state !== 'attention' || item.attentionReason !== 'price_snapshot_missing') {
        item.state = 'attention'
        item.attentionReason = 'price_snapshot_missing'
        item.lastError = 'Venda sem snapshot confiável de preço. Confira no servidor antes de reenviar ou vincular a outro caixa.'
        changed = true
      }
      continue
    }
    if (item.state === 'pending' && now - item.createdAt > QUEUE_TTL_MS) {
      item.state = 'attention'
      item.attentionReason = 'expired'
      item.lastError = 'Venda offline expirou antes da sincronizacao automatica.'
      changed = true
    }
  }

  if (changed && persistChanges) saveQueue(valid)
  return valid
}

function saveQueue(queue: QueuedRequest[]): void {
  const key = queueKey()
  if (!key) throw new Error('authenticated tenant/user scope is required')
  localStorage.setItem(key, JSON.stringify(queue))
}

export function getQueueItems(): QueuedRequest[] {
  return loadQueue(false)
    .slice()
    .sort((a, b) => a.createdAt - b.createdAt)
}

export function getQueueSummary(): QueueSummary {
  const queue = loadQueue(false)
  const pending = queue.filter((item) => item.state !== 'attention').length
  const attention = queue.filter((item) => item.state === 'attention').length + unreadableQueueCount()
  return { pending, attention, total: queue.length + unreadableQueueCount() }
}

export function getQueueSummaryForCashSession(cashSessionId: string): QueueSummary {
  const normalized = cashSessionId.trim()
  if (!normalized) return { pending: 0, attention: 0, total: 0 }

  const queue = loadQueue(false).filter((item) => {
    if (!item.path.includes('/api/v1/sales') || !item.body || typeof item.body !== 'object') {
      return false
    }
    const body = item.body as { cash_session_id?: unknown }
    return body.cash_session_id === normalized
  })
  const pending = queue.filter((item) => item.state !== 'attention').length
  const attention = queue.filter((item) => item.state === 'attention').length + unreadableQueueCount()
  return { pending, attention, total: queue.length + unreadableQueueCount() }
}

export function getQueueCount(): number {
  return getQueueSummary().total
}

// Read all account queues without rewriting or claiming another tenant's
// records. Malformed nonempty storage is a pending record, not an empty queue.
export function accountQueueLogoutState(): { total: number; emptyQueues: { key: string; raw: string }[] } {
  let total = 0
  const emptyQueues: { key: string; raw: string }[] = []
  for (const key of accountScopedStorageKeys(QUEUE_NAMESPACE)) {
    const raw = localStorage.getItem(key)
    if (raw === null) continue
    // Match loadQueue/unreadableQueueCount: whitespace alone contains
    // no serialized intent. Nonblank malformed storage still blocks logout.
    if (raw.trim() === '') {
      emptyQueues.push({ key, raw })
      continue
    }
    const parsed = safeJsonParse<unknown>(raw)
    if (!Array.isArray(parsed)) {
      total++
    } else if (parsed.length > 0) {
      total += parsed.length
    } else {
      emptyQueues.push({ key, raw })
    }
  }
  return { total, emptyQueues }
}

export function getLegacyQueueCount(): number {
  return readLegacyQueueData().length
}

export function claimLegacyQueue(): Promise<number> {
  return withQueueMutation(claimLegacyQueueLocked)
}

function claimLegacyQueueLocked(): number {
  const key = queueKey()
  if (!key) throw new Error('authenticated tenant/user scope is required')

  const legacyData = readLegacyQueueData()
  const legacy = legacyData.filter(isValidQueueItem)
  if (legacy.length === 0) {
    return 0
  }

  const current = loadQueue()
  for (const old of legacy) {
    const headers = sanitizeQueuedHeaders(old.headers)
    if (old.path.includes('/api/v1/sales') && !headers['Idempotency-Key']) {
      headers['Idempotency-Key'] = old.id
    }
    current.push({
      id: crypto.randomUUID(),
      createdAt: old.createdAt,
      intentCreatedAt: old.intentCreatedAt ?? (old.lastAttemptAt === undefined ? old.createdAt : undefined),
      lastAttemptAt: old.lastAttemptAt,
      method: old.method,
      path: old.path,
      body: sanitizeQueuedBody(old.path, old.body),
      headers,
      state: 'attention',
      attentionReason: 'legacy_migration',
      lastError:
        'Item importado da fila anterior ao isolamento por tenant. Revise e tente novamente manualmente.',
    })
  }

  saveQueue(current)
  const unreadable = legacyData.filter((item) => !isValidQueueItem(item))
  if (unreadable.length === 0) localStorage.removeItem(LEGACY_QUEUE_KEY)
  else localStorage.setItem(LEGACY_QUEUE_KEY, JSON.stringify(unreadable))
  return legacy.length
}

export function discardLegacyQueue(): Promise<void> {
  return withQueueMutation(discardLegacyQueueLocked)
}

function discardLegacyQueueLocked(): void {
  localStorage.removeItem(LEGACY_QUEUE_KEY)
}

export function enqueueRequest(req: Omit<QueuedRequest, 'id' | 'createdAt' | 'intentCreatedAt' | 'state'>): Promise<string> {
  return withQueueMutation(() => enqueueRequestLocked(req))
}

function enqueueRequestLocked(req: Omit<QueuedRequest, 'id' | 'createdAt' | 'intentCreatedAt' | 'state'>): string {
  const key = queueKey()
  if (!key) throw new Error('authenticated tenant/user scope is required')

  const id = crypto.randomUUID()
  const headers = sanitizeQueuedHeaders(req.headers)
  if (req.path.includes('/api/v1/sales') && !headers['Idempotency-Key']) {
    headers['Idempotency-Key'] = id
  }
  const createdAt = Date.now()
  const next: QueuedRequest = {
    id,
    createdAt,
    intentCreatedAt: createdAt,
    method: req.method,
    path: req.path,
    body: sanitizeQueuedBody(req.path, req.body),
    headers,
    state: 'pending',
  }
  const queue = loadQueue()
  queue.push(next)
  saveQueue(queue)
  return id
}

export function isPriceChanged(error: unknown): boolean {
  if (!(error instanceof APIError) || error.status !== 409 || !error.bodyText) return false
  try {
    return JSON.parse(error.bodyText)?.code === 'price_changed'
  } catch {
    return false
  }
}

export function retryQueueItem(id: string): Promise<boolean> {
  return withQueueMutation(() => retryQueueItemLocked(id))
}

function retryQueueItemLocked(id: string): boolean {
  const queue = loadQueue()
  const item = queue.find((candidate) => candidate.id === id)
  if (!item || item.state !== 'attention' || item.attentionReason === 'price_changed' || item.attentionReason === 'price_snapshot_missing' || retentionBlock(item, Date.now())) return false

  item.state = 'pending'
  item.createdAt = Date.now()
  item.lastAttemptAt = Date.now()
  delete item.attentionReason
  delete item.lastError
  saveQueue(queue)
  return true
}

export function discardQueueItem(id: string): Promise<boolean> {
  return withQueueMutation(() => discardQueueItemLocked(id))
}

function discardQueueItemLocked(id: string): boolean {
  const queue = loadQueue()
  const next = queue.filter((item) => item.id !== id)
  if (next.length === queue.length) return false
  saveQueue(next)
  return true
}

export function markQueueItemAttention(
  id: string,
  reason: AttentionReason,
  message: string,
): Promise<boolean> {
  return withQueueMutation(() => markQueueItemAttentionLocked(id, reason, message))
}

function markQueueItemAttentionLocked(
  id: string,
  reason: AttentionReason,
  message: string,
): boolean {
  const queue = loadQueue()
  const item = queue.find((candidate) => candidate.id === id)
  if (!item) return false
  if (retentionBlock(item, Date.now())) return false
  item.state = 'attention'
  item.attentionReason = reason
  item.lastError = message
  item.lastAttemptAt = Date.now()
  saveQueue(queue)
  return true
}

export function rebindQueueItemToCashSession(id: string, cashSessionId: string): Promise<boolean> {
  return withQueueMutation(() => rebindQueueItemToCashSessionLocked(id, cashSessionId))
}

function rebindQueueItemToCashSessionLocked(id: string, cashSessionId: string): boolean {
  const normalizedCashSessionId = cashSessionId.trim()
  if (!normalizedCashSessionId) return false

  const queue = loadQueue()
  const item = queue.find((candidate) => candidate.id === id)
  if (!item || item.state !== 'attention' || item.attentionReason === 'price_changed' || item.attentionReason === 'price_snapshot_missing' || !item.path.includes('/api/v1/sales') || retentionBlock(item, Date.now())) return false
  if (!item.body || typeof item.body !== 'object') return false

  const body = item.body as Record<string, unknown>
  item.body = { ...body, cash_session_id: normalizedCashSessionId }
  const headers = sanitizeQueuedHeaders(item.headers)
  // Preserve the original key. If the old request was already committed,
  // the backend will return an idempotency conflict for the changed payload
  // instead of accepting a duplicate sale under a new key.
  if (!headers['Idempotency-Key']) headers['Idempotency-Key'] = item.id
  item.headers = headers
  item.state = 'pending'
  item.createdAt = Date.now()
  item.lastAttemptAt = Date.now()
  delete item.attentionReason
  delete item.lastError
  saveQueue(queue)
  return true
}

function sanitizeQueuedHeaders(headers?: Record<string, string>): Record<string, string> {
  const out: Record<string, string> = {}
  for (const [key, value] of Object.entries(headers ?? {})) {
    const normalized = key.toLowerCase()
    if (normalized === 'authorization' || normalized === 'cookie' || normalized.includes('token')) {
      continue
    }
    out[key] = value
  }
  return out
}

function sanitizeQueuedBody(path: string, body: unknown): unknown {
  if (!path.includes('/api/v1/sales') || !body || typeof body !== 'object') {
    return body
  }
  const sale = body as {
    cash_session_id?: unknown
    customer_id?: unknown
    discount_value?: unknown
    items?: unknown
    payments?: unknown
  }
  return {
    cash_session_id: sale.cash_session_id,
    customer_id: sale.customer_id ?? null,
    discount_value: sale.discount_value ?? 0,
    items: sale.items,
    payments: sale.payments,
  }
}

function isPermanentQueueError(error: unknown): boolean {
  if (!(error instanceof APIError)) return false
  if (error.status < 400 || error.status >= 500) return false
  return ![401, 408, 425, 429].includes(error.status)
}

export type FlushResult =
  | { ok: true; processed: number; remaining: number; attention: number }
  | { ok: false; processed: number; remaining: number; attention: number; error: string }

export async function flushQueue(): Promise<FlushResult> {
  try {
    return await withQueueMutation(flushQueueLocked)
  } catch (error: unknown) {
    const summary = getQueueSummary()
    return {
      ok: false, processed: 0, remaining: summary.total, attention: summary.attention,
      error: errorMessage(error),
    }
  }
}

async function flushQueueLocked(assertSession: () => void): Promise<FlushResult> {
  if (!navigator.onLine) {
    const summary = getQueueSummary()
    return { ok: true, processed: 0, remaining: summary.total, attention: summary.attention }
  }

  const queue = loadQueue().sort((a, b) => a.createdAt - b.createdAt)
  let processed = 0

  for (const queued of queue) {
    // Reload before every network send: the previous request may have taken
    // us past the absolute deadline, or an operator may have discarded it.
    assertSession()
    const item = loadQueue().find((candidate) => candidate.id === queued.id)
    if (!item || item.state === 'attention' || retentionBlock(item, Date.now())) continue

    try {
      await apiJson(item.path, {
        method: item.method,
        body: item.body,
        headers: item.headers,
      })

      assertSession()
      const current = loadQueue().filter((x) => x.id !== item.id)
      saveQueue(current)
      processed += 1
    } catch (e: unknown) {
      assertSession()
      const msg = errorMessage(e)
      if (isPermanentQueueError(e)) {
        const current = loadQueue()
        const failed = current.find((x) => x.id === item.id)
        if (failed && !retentionBlock(failed, Date.now())) {
          failed.state = 'attention'
          failed.attentionReason = isPriceChanged(e) ? 'price_changed' : 'request_rejected'
          failed.lastError = msg
          failed.lastAttemptAt = Date.now()
          saveQueue(current)
        }
        continue
      }

      const summary = getQueueSummary()
      return {
        ok: false,
        processed,
        remaining: summary.total,
        attention: summary.attention,
        error: msg,
      }
    }
  }

  const summary = getQueueSummary()
  return { ok: true, processed, remaining: summary.total, attention: summary.attention }
}
