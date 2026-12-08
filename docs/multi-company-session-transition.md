# Multi-company session transition contract (#270 / #8)

Status (2026-12-08): implemented and integrated through PR #275; automated lab validation passed, owner manual acceptance still pending, not a released feature. Foundation #216 is frozen at 7ab986fc19078386df3a623b787079dba0fee19e. Separate successor #292 at 6639ebccffd8e573887e44bac486f6c18e90a64c passed CI 47993001766 (21/21) and Setup 47993001735 (6 applicable, 4 conditional skips). The owner scope and manual checklist remain open under #270/#8.

Current router registers GET /api/v1/auth/tenants and POST /api/v1/auth/switch-tenant. The latter is authenticated, rate limited and requires strict trusted origin. The session-family contract below records intended requirements; evidence for the integrated feature and remaining manual gates is in [the VM handoff](handoff/multi-company-final-vm-validation.md). Sections recording earlier SHAs are historical, not the current Foundation status.

#292 also contains the account-wide logout guard: pending/unreadable queue entries across the current user's company scopes block logout; after confirmed server revocation, own account cash/product cache and empty queue keys are cleaned best-effort. Other accounts and unowned recovery data are preserved. No automatic cash close, discard or replay. Storage failure and recovery of pending data for revoked memberships remain separate operational risks.

## Findings at PR #271 discovery baseline

- AuthService.ValidateToken checks signature, issuer, type, user auth version and current tenant membership. Access claims have no session identifier/generation. Consuming a refresh JTI does not invalidate its already issued bearer. Switching by refresh rotation alone leaves an old tab able to issue requests in its original tenant.
- RefreshTokenStore.Consume atomically deletes a single JTI in Redis/Garnet; Save is separate. It stores only user ID. User-level auth_version is shared across devices and is used by password reset; do not increment it to switch a single browser session.
- UsersRepo.UserHasTenant can use legacy fallback. Selection must require explicit active user_tenants rows and an active user, not fallback; do not use a client-discovered list as authorization.
- web/src/lib/api.ts serializes cookie transitions through AUTH_LOCK and publishes a credential-free storage marker for login/logout. Refresh retry checks tenant/user scope. Neither storage events nor Web Locks are server authorization. In-flight successful responses also need scope/generation protection when updating UI.
- web/src/lib/auth.ts and offlineQueue.ts scope queue and cash identifiers by tenant/user. Layout guards normal logout with pending/legacy queue checks. Switching must preserve those invariants and must not close cash.

## Required transition behavior

Use a server-authoritative per-session family and generation, not a global user version bump. Introduce the family on login; keep it during normal refresh; rotate generation on explicit switch. Validate access against active family/generation and tenant on every authenticated request. Bind refresh to family, generation, subject, source tenant and JTI. Atomic compare-and-transition must permit exactly one refresh/switch winner. Revoke/logout must not invalidate another family. Store outages fail closed; no silent fallback to process-local memory in production. Preserve password-reset and membership revocation checks. Define migration/expiry for old JWTs before deployment (reject legacy tokens with explicit re-login rather than accepting tokens that cannot be safely invalidated); test real Garnet and test-store semantics.

Required endpoint contract: POST /api/v1/auth/switch-tenant accepts only target tenant ID, requires trusted origin, authenticated bearer and matching HttpOnly refresh cookie; no-store. Server verifies both credentials, exact same family/generation/user/source, explicit active source and destination memberships and destination authorization. Reject same tenant, malformed target, stale/cross-session credentials and forbidden targets without changing valid cookie. Complete atomic generation/tenant/refresh transition before returning destination-bound access token and replacement cookie. Do not reuse old roles or permissions; fetch destination /auth/me. Audit source and destination IDs/outcome without token material. If response delivery fails after transition, require safe recovery/re-login rather than replaying a write. At the discovery checkpoint this route was not yet integrated; PR #275 subsequently integrated it. See the current status above.

UI runs explicit switch under existing cookie-transition lock, rechecks original scope and queue state inside lock, blocks unsynced/attention/legacy items or in-flight offline replay, and never automatically discards, rebinds, replays or closes cash. Fail closed if cross-tab coordination cannot establish safe transition. Publish credential-free marker only for committed transition; invalidate old view/query state, late responses, permissions and navigation. Other tabs must stop old-scope mutations; explicit recovery must not replay them in new scope. On return to original company, recover only its own cash/queue data. Server fencing must work with delayed/unavailable storage events. Requests admitted before transition may finish in their original tenant; never retarget them. Document and test this boundary.

## Implementation sequence and acceptance gates

1. Session family port, atomic store operations, memory/Redis parity and tests; verify migration and TTL behavior, fail closed on store errors.
2. Bind login/refresh/logout/ValidateToken to family without enabling switch. Re-run existing login, password reset, cookie order, real tabs, refresh concurrency and scope-replay suites.
3. Strict membership lookup, switch service and trusted-origin endpoint; test invalid input, unrelated/disabled company, inactive user, legacy fallback, mismatched bearer/cookie, replay, race refresh vs switch/logout and stale bearer after switch. Assert no cross-tenant permission escalation or token leakage.
4. UI discovery/explicit selection and guard under lock; E2E two tenants, two tabs and two independent sessions, source open cash, offline pending/attention/legacy, delayed responses and recovery. Assert rejected switch does not alter valid session, source queue and cash remain recoverable, independent session remains valid.
5. Official current-head CI and applicable Windows installer gates; document support scope, rollout/recovery and remaining #8 obligations. No live fiscal or commercial data.

No code changes to auth, token behavior, UI, migrations or authorization are made by this contract alone. Keep #270 and #8 open until executable evidence covers all acceptance obligations.


## Historical Foundation session-family wiring at 2601ec3e (before tenant switch)

At that historical Foundation SHA, authentication uses SessionStore instead of the
refresh-only store.
Login creates a fresh random family; access and refresh JWTs carry sid and session_gen.
Normal refresh atomically replaces the current JTI without changing scope or generation.
Logout compares the exact refresh state and invalidates the family's access tokens.
A competing stale refresh returns 401 without Set-Cookie; a stale logout returns 409
without Set-Cookie. A backend failure is fail-closed; refresh/logout return 503 without
clearing the cookie. Malformed/expired credentials retain the existing invalid-cookie
behavior. The Foundation does not register a tenant-switch route.

Migration: JWTs without sid and session_gen are rejected, requiring explicit re-login.
Do not combine old/new server replicas during rollout; validate upgrade/recovery and
preservation of pending offline work before a release. No database migration or
automatic offline replay/discard/closure is introduced.

The startup and dependency-preflight gates check create, duplicate rejection, scope
isolation, atomic four-caller generation transition, stale revoke rejection, current
revocation and independent-family preservation. They use bounded synthetic keys,
retain the prior security checks and emit only allowlisted diagnostics. Foundation CI
run [46573227390](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46573227390)
passed 21/21 jobs, including disposable integration and E2E, native Garnet AOF
recovery and Windows EDB smoke coverage. Windows Setup run
[46573227458](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46573227458)
passed 6 jobs and skipped 4 optional jobs. Those runs validate Foundation SHA
`2601ec3e`, not the local tenant-switch candidate.

Browser protections in the Foundation: request retry and late successful response checks compare tenant/user/family/generation. Legacy-to-new credentials cannot replay an old request. Cash and offline storage keys remain tenant/user scoped. Tests cover same-family refresh, changed family/generation, legacy upgrade and late permission responses; full real-backend migration and offline recovery remain required.

## Historical local implementation candidate (before publication)

Branch `codex/pr270-multicompany-final-20261201` adds the tenant-switch
service/route and UI on top of the Foundation. At code SHA
`2ba5e18203e6a407f565642f6a4134869e1924ee`, local Go tests/vet, web build/lint,
and the tagged integration suite compilation passed; the real integration
fixture skipped because disposable PostgreSQL/Redis services were unavailable.
The mocked tenant-switch Playwright spec passed 6/6 on Chromium, Firefox, and
WebKit (18/18 total). These local results do not replace current-head GitHub CI,
EDB/ZIP/OSS gates, real PostgreSQL/Redis/Garnet integration, or Windows setup
validation. At that checkpoint the candidate had not been published or reviewed. PR #275 later integrated the feature; the manual Windows VM checklist remains pending. See
[`docs/handoff/multi-company-final-vm-validation.md`](handoff/multi-company-final-vm-validation.md)
for the evidence boundary and homologation checklist.
