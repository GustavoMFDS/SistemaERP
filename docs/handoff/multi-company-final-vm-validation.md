# Handoff: multi-company final VM validation

**Status: BLOCKED — NOT READY FOR FINAL VM VALIDATION**

PR #275 is open as a draft against the Foundation. Its description holds the validation receipt for the published head, including the exact commit, workflow runs, installer identity and hashes. Match the receipt to the PR head before using the checklist. The project owner conducts the final manual VM validation.

## Candidate identification

| Item | Value |
|---|---|
| Repository | [`GustavoMFDS/SistemaERP`](https://github.com/GustavoMFDS/SistemaERP) |
| Integration branch | `codex/integration-212-215-20261101` |
| Published candidate branch | `codex/pr270-multicompany-final-20261201` |
| Product and test commit | `de89f3b5570d33551e08f47be3acd733bb41a631` |
| Current candidate SHA and gate results | [Validation receipt on PR #275](https://github.com/GustavoMFDS/SistemaERP/pull/275) |
| Existing auth candidate preserved | `agent/pr270-session-auth-wiring-local-20261201` at `467c505b9c8e878fe5bfb2c85f914bcd11de86eb` is an ancestor of this candidate. |
| Playwright tenant-switch spec SHA tested locally | `253c544c` |
| Playwright cross-engine selection SHA | `2605ca87` |
| Foundation base | `2601ec3e0026fae9016d07fabdff8798bac2c650` |
| Candidate PR | [#275 — secure multi-company session switch](https://github.com/GustavoMFDS/SistemaERP/pull/275), open draft; base `codex/integration-212-215-20261101`. |
| Application version | `APP_VERSION` defaults to `dev`; release version not assigned |
| CI installer artifact | The PR receipt links the temporary VirtualBox VM-LAB archive for the tested head and records both the archive digest and the packaged EXE hash from the EDB job. |
| Main branch | Untouched |

PRs already integrated into the Foundation:

- [#271 — active company membership listing](https://github.com/GustavoMFDS/SistemaERP/pull/271), merge commit `7b325067c81ecf29b028c5479450a1522c31b82f`.
- [#274 — bounded Garnet diagnostics](https://github.com/GustavoMFDS/SistemaERP/pull/274), merge commit `b2032caf4fa894a1e3dc1e934805241f1daa16fa`.
- [#272 — atomic independent session store](https://github.com/GustavoMFDS/SistemaERP/pull/272), merge commit `2601ec3e0026fae9016d07fabdff8798bac2c650`.

The published candidate adds session authentication wiring, explicit tenant
switching, cookie rotation, browser coordination, queue protection, and
per-company cash-context checks on top of that Foundation.

## Automated validation evidence

### Current Foundation SHA `2601ec3e`

- [CI run 46573227390](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46573227390): 21/21 jobs passed. This includes the disposable integration and E2E jobs, native Garnet AOF recovery, and Windows EDB smoke coverage.
- [Windows Setup run 46573227458](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46573227458): 6 passed, 4 skipped. EDB first install, ZIP first install, ZIP preview, app-update verification, and aggregate OSS component gate passed. Skipped: `postgresql-oss-binaries-smoke`, `garnet-oss-real-tls-aof-smoke`, `postgres-oss-tls-schema-smoke`, and `unsigned-real-readonly-plan`.

These results validate the Foundation SHA above, not the published candidate.

### Earlier candidate code SHA `30832a2e`

- [CI run 46699806147](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46699806147): 21/21 jobs succeeded. This includes backend, frontend, security, disposable PostgreSQL/Redis integration, and both E2E jobs.
- Both browser jobs passed 229 tests with 6 skips each. The queue test observed one record in each tab and zero switch requests on all three engines. A later WebKit run on `7fd9624e` observed a switch request. The earlier result does not establish a cause for the intermittent failure.
- [Windows Setup run 46699806102](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46699806102): 6 passed, 4 skipped. EDB first install, ZIP first install, integrated ZIP preview, app-update verification, and the aggregate OSS component gate passed. Skipped: `postgresql-oss-binaries-smoke`, `garnet-oss-real-tls-aof-smoke`, `postgres-oss-tls-schema-smoke`, and `unsigned-real-readonly-plan`.
- The real PostgreSQL/Redis auth lifecycle passed in CI. Security reported zero npm audit vulnerabilities. These workflow results validate candidate code SHA `30832a2e`, not the separate manual Windows VM procedure below.

### Subsequent queue and installer evidence

- The installed-browser smoke test at `7fd9624e` accepted a staff invitation in a separate browser context. The admin page retained its session for the rest of the installed-service checks. The Garnet deadline recorded on an earlier EDB run remains unexplained.
- At `1f51d6affde9bbf9e1a12de36471a2be43f67e78`, CI passed 21 jobs after retrying E2E 2 following a dependency-install timeout. Windows Setup passed 6 jobs and skipped 4. The three standalone OSS probes require manual workflow dispatch. The read-only experimental plan also requires explicit opt-in. [CI](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46721586443) · [Windows Setup](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46721586486).
- At `de89f3b5570d33551e08f47be3acd733bb41a631`, a company switch refuses a busy queue lock. A mutation waiting behind a successful switch checks its initiating session before touching the queue. The local tenant-switch suite passed all seven cases per engine on Chromium, Firefox and WebKit (21/21) with mocked API routes. Production build and lint completed with zero errors and the existing PDV hook warning.

### Earlier local validation code SHA `2ba5e182`

| Check | Result | Scope / limit |
|---|---|---|
| `go test ./...` | Pass | Full Go unit/package suite. |
| `go vet ./...` | Pass | Earlier local candidate code SHA shown in this section. |
| `go test -tags=integration -v ./tests/integration/...` | Compiled; fixture skipped | No disposable PostgreSQL/Redis pair was available. Docker client 29.4.0 could not connect to its Linux engine; installed `redis-server.exe` failed to start with a Windows DLL relocation error. The native Garnet smoke is restricted to disposable hosted Windows CI, and its pinned .NET 10.0.14 runtime/Garnet bundle is not staged locally. The PostgreSQL/Redis auth lifecycle and HTTP-route scenario did not execute locally; CI exercised those fixtures on the SHAs identified above. |
| `npm run build` | Pass | Production Vite build. |
| `npm run lint` | Pass with one warning | Zero errors; existing `PDVPage.tsx:434` hook dependency warning for `refreshCashSession`. |
| Chromium, Firefox, and WebKit `tenant-switch.spec.ts` | 6/6 per engine (18/18 total) | Local Playwright using mocked API routes; covers switch/return, permission view, cash-key isolation, stale tab, queue guard with a queued cross-tab mutation, refresh/switch outages, and no-Web-Locks fail-closed behavior. It is not backend E2E evidence. |
The tables above retain the commit to which each observation belongs. The latest PR receipt identifies the candidate to hand to the VM operator.

## Open risks and issues

- [Issue #270](https://github.com/GustavoMFDS/SistemaERP/issues/270) and [issue #8](https://github.com/GustavoMFDS/SistemaERP/issues/8) remain open pending final manual homologation.
- [Issue #273](https://github.com/GustavoMFDS/SistemaERP/issues/273) remains open. EDB/ZIP first-install and update gates passed on the recorded earlier candidate, but the earlier Garnet deadline root cause is still unknown. Do not claim it is fixed.
- No owner-run Windows VM setup, service recovery, backup, or restore result exists. Automated EDB/ZIP and app-update checks do not substitute for that homologation.
- No local PostgreSQL/Redis runtime validation was possible: Docker engine was unavailable, the installed Redis executable failed before startup with a Windows DLL relocation error, and no pinned Garnet bundle was staged. The tagged fixture compiled but skipped; do not treat that as integration evidence.
- PR #275 remains a draft; no review or merge decision exists.
- Old JWTs without session family/generation claims require an explicit login. Do not mix old and new backend replicas during rollout. Preserve offline sales and cash state through an upgrade; never clear or replay them to recover authentication.

## Windows VM preparation

Use a clean, disposable Windows x64 VM with a restorable snapshot and no store
or fiscal data. A previous lab profile used Windows 11 x64, 4 vCPU, 8 GiB RAM,
and an 80 GiB disk; verify the candidate installer manifest's supported OS and
resource requirements before use. Keep Secure Boot enabled where supported.

Obtain the approved candidate Setup artifact, its SHA-256, Authenticode
publisher thumbprint, and workflow provenance only after current-head CI and
Windows Setup gates pass. Verify these against an independent approved source.
Do not install an unsigned technical preview or use a workflow artifact whose
provenance is not approved for the VM test.

Use only installer-pinned PostgreSQL and Garnet components. Keep local TLS,
PostgreSQL SCRAM, Garnet ACL, AOF, and fail-closed rate limiting enabled. Do not
disable security controls or enlarge timeouts to make a gate pass. Create two
synthetic companies with synthetic CNPJs, one user explicitly linked to both,
and a second user linked to only one. Give the first user different permissions
in each company. Keep all transactions synthetic and do not transmit fiscal
documents to SEFAZ.

Prepare a second isolated database/VM for restore testing, a separate backup
destination, and a way to capture screenshots and sanitized logs. Never include
passwords, JWTs, refresh cookies, private keys, customer information, or real
business records in evidence.

For service setup, first access, update, and recovery, follow the applicable
repository runbooks alongside the checks below:

- [`docs/esterium-local-one-command-first-install.md`](../esterium-local-one-command-first-install.md)
- [`docs/esterium-local-unattended-dependencies.md`](../esterium-local-unattended-dependencies.md)
- [`docs/esterium-local-service-registration.md`](../esterium-local-service-registration.md)
- [`docs/esterium-local-secret-files.md`](../esterium-local-secret-files.md)
- [`docs/esterium-local-update-recovery.md`](../esterium-local-update-recovery.md)
- [`docs/backup-restore-runbook.md`](../backup-restore-runbook.md)
- [`docs/multi-company-session-transition.md`](../multi-company-session-transition.md)
- [`docs/offline-pdv.md`](../offline-pdv.md)

## Manual homologation checklist

Record an operator, UTC/local time, candidate artifact hash, VM snapshot ID,
result, and evidence path for every row. Each row passes only when its expected
result is observed and the evidence contains no credentials or real data.

| # | Preconditions and steps | Expected result | Evidence and pass criterion |
|---:|---|---|---|
| 1 | Start from the clean VM snapshot. Verify installer signature, approved publisher thumbprint, SHA-256, and workflow provenance; install the approved package. | Installer accepts the approved package and completes without bypassing a gate. | Save sanitized installer log, artifact hash, OS/build, and screenshot. Pass only if all integrity checks match. |
| 2 | Start the installed services and perform the first access with a synthetic administrator created through the documented bootstrap flow. | Health/readiness succeeds; login creates a company-scoped session and HttpOnly refresh cookie. | Save service status and sanitized login result. Pass only if no token/cookie is captured and the correct company is active. |
| 3 | Create two synthetic companies with distinct test CNPJs using the supported setup flow. | Both companies exist as separate tenants. | Save company IDs/CNPJs in a private test record and UI evidence. Pass only if each company is independently selectable and stored. |
| 4 | Create one user explicitly linked to both companies and one user linked only to the source company. | Memberships are explicit and active; no implicit account linking occurs. | Save membership screen and sanitized tenant-list results. Pass only if the single-company user sees only its one company. |
| 5 | Assign different roles/permissions to the multi-company user in each company. | Permission set follows the active tenant and is reloaded after switching. | Save role setup and before/after permission screens. Pass only if a permission granted in one company is not inherited in the other. |
| 6 | Open a source-company cash register with a synthetic opening amount. | Source cash session is open and associated with the source company. | Save register/session IDs and opening screen. Pass only if no other company's register is changed. |
| 7 | Create one synthetic sale in the source company using a test product and payment. | Sale, payment, stock effect, and audit record remain in the source tenant. | Save synthetic sale ID and sanitized UI/API evidence. Pass only if totals reconcile and no fiscal transmission occurs. |
| 8 | With no pending/review queue records, select the destination company and confirm the switch. | Server rotates refresh token and session generation atomically; destination session and permissions load. | Save from/to tenant IDs, generation delta, response status, and UI screenshot without credential values. Pass only if the prior generation is rejected. |
| 9 | Search source sale/product/customer IDs while in destination; then search destination records while back in source. | No cross-company records or permissions are visible or writable. | Save sanitized query results for both directions. Pass only if all foreign-tenant reads/writes are denied or absent. |
| 10 | Return to the source company after recording its open cash context. | Source cash session and source-only cached context are recovered; destination cash remains separate. | Save source/destination cash session IDs before and after return. Pass only if neither session is reassigned or closed automatically. |
| 11 | Disconnect network, prepare a synthetic source sale, and let the application persist it offline. Attempt a company switch. | Sale remains in the source-scoped queue; switch is blocked. | Save queue summary and blocked-switch screenshot. Pass only if the sale bytes/key/state are unchanged. |
| 12 | Create pending, attention/review, and legacy unowned queue records. Attempt a company switch from another tab. | Every unresolved or legacy record blocks the switch; no record is discarded or transferred. | Save before/after counts and sanitized tab screenshots. Pass only if switch endpoint is not called and all records remain intact. |
| 13 | Restore network and explicitly review/flush the source queue. | The original idempotency key is used once; the sale appears only in its source company. | Save request correlation ID and resulting sale ID without credentials. Pass only if there is no duplicate and no destination-company copy. |
| 14 | Open two tabs in one session and a second independent session for the same user. Switch the first session while the other tab and independent session are active. | Same-family stale tabs lose old access; independent family stays valid in its original company. | Save sanitized tab/session status and family-generation fingerprints only. Pass only if no bearer from the old generation succeeds. |
| 15 | Suspend a destination membership and separately revoke one role while sessions are open. Attempt switch and protected operations. | Suspended membership cannot be selected; changed permissions take effect without a global session escalation. | Save role/membership before/after and sanitized 401/403/API outcomes. Pass only if valid unrelated sessions remain correctly scoped. |
| 16 | Restart the backend service while a valid session exists. | Session state remains authoritative in Garnet; stale generations remain invalid. | Save service logs with secrets redacted and post-restart status. Pass only if startup security probes succeed and no memory fallback is used. |
| 17 | Restart Windows using the normal shutdown flow. | PostgreSQL, Garnet, and Esterium services recover with TLS/ACL/AOF policy intact; company/cash state is preserved. | Save service status, health/readiness, and synthetic record checks. Pass only if no manual security bypass is required. |
| 18 | Create and verify a synthetic backup, then restore it to the separate isolated database/VM using the documented procedure. | Restore completes without touching the source database; company and transaction counts reconcile. | Save backup/restore hashes, migration version, duration, and comparison report. Pass only if the restore target is isolated and integrity checks match. |
| 19 | Apply the approved application update using the supported plan/apply process while retaining the pre-update backup. | Old/new replica mixing is avoided; incompatible legacy JWTs require explicit login; offline queue and cash are preserved. | Save before/after versions, approved package hash, migration state, and sanitized login/queue/cash checks. Pass only if no pending sale or cash session is lost or replayed. |
| 20 | Run final integrity checks: versions, hashes, TLS, ACL, AOF, migration state, service health, tenant tests, and backup status. | All gates and manual checks are green; residual #273 status is accurately recorded. | Attach a signed checklist with evidence links. Pass only if every mandatory row passes and no unresolved critical failure remains. |

## Final acceptance boundary

Mark **READY FOR FINAL VM VALIDATION** when the candidate is integrated into the Foundation, its applicable gates are green, and the installer and provenance match the approved candidate. Record the validated code SHA and the Foundation integration SHA separately. The owner performs the manual VM checklist after readiness. Keep #270 and #8 open until manual homologation is complete. Keep #273 open while its cause remains unknown.
