# Handoff: multi-company final VM validation

**Status: BLOCKED — NOT READY FOR FINAL VM VALIDATION**

This handoff documents physical validation of the multi-company/session feature.
PR #275 was merged into the Foundation at `baeb6cbb741afd7d109b780f7e31b0fbb46fc523`;
its artifacts and run receipts below are historical evidence for that feature commit. The Foundation
closeout and its current draft candidate are tracked separately in
[`foundation-final-acceptance.md`](foundation-final-acceptance.md). The manual
VM checklist below has not been run.

## Candidate identification

| Item | Value |
|---|---|
| Repository | [`GustavoMFDS/SistemaERP`](https://github.com/GustavoMFDS/SistemaERP) |
| Integration branch | `codex/integration-212-215-20261101` |
| Published candidate branch | `codex/pr270-multicompany-final-20261201` |
| Product and test commit | `de89f3b5570d33551e08f47be3acd733bb41a631` |
| Application and dependency candidate head built by Windows Setup | `b333a0f993d94b53e5c0c28b9ca8529039304724` |
| Foundation base tested | `2601ec3e0026fae9016d07fabdff8798bac2c650` |
| Windows Setup merge checkout | `fba09bc10d9320268c6cc44d2a9d134b7a457281`, GitHub's synthetic merge of the PR head and Foundation base; recorded in the VM-LAB manifest |
| Current candidate SHA and gate results | [Validation receipt on PR #275](https://github.com/GustavoMFDS/SistemaERP/pull/275) |
| Existing auth candidate preserved | `agent/pr270-session-auth-wiring-local-20261201` at `467c505b9c8e878fe5bfb2c85f914bcd11de86eb` is an ancestor of this candidate. |
| Playwright tenant-switch spec SHA tested locally | `253c544c` |
| Playwright cross-engine selection SHA | `2605ca87` |
| Source PR | [#275 — secure multi-company session switch](https://github.com/GustavoMFDS/SistemaERP/pull/275), merged into `codex/integration-212-215-20261101` at `baeb6cbb741afd7d109b780f7e31b0fbb46fc523`. |
| Application version | `APP_VERSION` defaults to `dev`; release version not assigned |
| VM-LAB executable | `EsteriumERP-Setup-VM-LAB.exe`, SHA-256 `71fdcd39b8bcde7bde047b092256cbcc375632b0e373370a89c3c1647c030e4e`, recorded by Get-FileHash and the package manifest in the [EDB job](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46734103823/job/142953411807) |
| VM-LAB artifact archive | [esterium-vm-lab-installer, artifact 15535378007](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46734103823/artifacts/15535378007), archive SHA-256 `4f64d26a901e0b1efe1e1577227578ebae7042516199760187b01fb1139cef45`, expires 2026-12-08 20:23 UTC |
| App-update evidence archive | [Artifact 15536327658](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46734103823/artifacts/15536327658), archive SHA-256 `8c9aa28f92f43562002de2dc09fab0045c838727d244267257365805aad93b59`, expires 2026-12-08 20:23 UTC |
| Validation receipt | [PR #275](https://github.com/GustavoMFDS/SistemaERP/pull/275) |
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

### Current candidate PR head `b333a0f9`

- [CI run 46734103815](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46734103815) passed 21/21 jobs, including backend, frontend, security, disposable PostgreSQL/Redis integration, and both E2E runs. The real PostgreSQL/Redis session-auth lifecycle passed. Go vulnerability scanning found zero reachable vulnerabilities and npm audit found zero vulnerabilities.
- Each E2E run passed 232 tests with 6 skips. On all three browser engines, the cross-tab queue guard logged one pending item in both tabs and zero switch requests. The new test also covers a source sale whose queue write waits while a tenant switch completes.
- [Windows Setup run 46734103823](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46734103823) passed 6 jobs and skipped 4. EDB first install, ZIP first install, integrated ZIP preview, app-update verification, unsigned preview, and the aggregate OSS gate passed.
- The four skipped jobs require manual workflow dispatch. Three are the standalone PostgreSQL/Garnet OSS probes. `unsigned-real-readonly-plan` also requires explicit experimental opt-in.
- The EDB job recorded executable SHA-256 `71fdcd39b8bcde7bde047b092256cbcc375632b0e373370a89c3c1647c030e4e`. The archive digest identifies the GitHub artifact ZIP above, not the contained EXE. Verify the EXE hash, Authenticode signature, and disposable publisher thumbprint against the included manifest inside the owner's isolated VM before use. This package is VirtualBox-only VM-LAB media, not a retail release.

### Subsequent queue and installer evidence

- The installed-browser smoke test at `7fd9624e` accepted a staff invitation in a separate browser context. The admin page retained its session for the rest of the installed-service checks. The Garnet deadline recorded on an earlier EDB run remains unexplained.
- On `7fd9624e`, WebKit observed an unexpected switch request while a queue write was waiting. Its root cause was not established from that run alone. Review then identified a separate unsafe interleaving: a queued sale could acquire its storage key after the initiating session changed. The current code refuses a switch when the queue lock is occupied and validates the initiating session before a deferred queue mutation can read or write scoped data.
- At `de89f3b5`, the local tenant-switch suite passed all seven cases per engine on Chromium, Firefox and WebKit (21/21) with mocked API routes. The production build passed. Lint reported zero errors and the existing PDV hook warning. On the following dependency-lock update, `minimatch` was raised from vulnerable 11.0.3 to 11.0.10. Clean `npm ci` and `npm audit` reported zero vulnerabilities.

### Earlier local validation code SHA `2ba5e182`

| Check | Result | Scope / limit |
|---|---|---|
| `go test ./...` | Pass | Full Go unit/package suite. |
| `go vet ./...` | Pass | Earlier local candidate code SHA shown in this section. |
| `go test -tags=integration -v ./tests/integration/...` | Compiled; fixture skipped | No disposable PostgreSQL/Redis pair was available. Docker client 29.4.0 could not connect to its Linux engine; installed `redis-server.exe` failed to start with a Windows DLL relocation error. The native Garnet smoke is restricted to disposable hosted Windows CI, and its pinned .NET 10.0.14 runtime/Garnet bundle is not staged locally. The PostgreSQL/Redis auth lifecycle and HTTP-route scenario did not execute locally; CI exercised those fixtures on the SHAs identified above. |
| `npm run build` | Pass | Production Vite build. |
| `npm run lint` | Pass with one warning | Zero errors; existing `PDVPage.tsx:434` hook dependency warning for `refreshCashSession`. |
| Chromium, Firefox, and WebKit `tenant-switch.spec.ts` | 6/6 per engine (18/18 total) | Historical local Playwright run using mocked API routes on an earlier test revision. The later 21/21 revision and current-head hosted E2E results are recorded above. |
The tables above retain the commit to which each observation belongs. The latest PR receipt identifies the candidate to hand to the VM operator.

## Open risks and issues

- [Issue #270](https://github.com/GustavoMFDS/SistemaERP/issues/270) and [issue #8](https://github.com/GustavoMFDS/SistemaERP/issues/8) remain open pending final manual homologation.
- [Issue #273](https://github.com/GustavoMFDS/SistemaERP/issues/273) remains open. EDB/ZIP first-install and update gates passed on the current candidate, but the earlier Garnet deadline root cause remains unknown. Do not claim it is fixed.
- No owner-run Windows VM setup, service recovery, backup, or restore result exists. Automated EDB/ZIP and app-update checks do not substitute for that homologation.
- No local PostgreSQL/Redis runtime validation was possible: Docker engine was unavailable, the installed Redis executable failed before startup with a Windows DLL relocation error, and no pinned Garnet bundle was staged. The tagged fixture compiled but skipped; do not treat that as integration evidence.
- PR #275 is integrated. This owner-run VM homologation remains unexecuted.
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

For the multi-company fixture, bootstrap the first company with the exact
base identity and run the signed `Plan`/`Provision` commands in the [Foundation
acceptance handoff](foundation-final-acceptance.md). Accepted profiles are the
exact bootstrap placeholder, the marked synthetic base, or the exact prior lab
identity only when its unique administrator is `final-admin@esterium.invalid`.
The legacy profile requires the pinned signed-install receipt and live service
dependency check. The tool creates company B, the shared user, the
company-A-only user, roles, and minimal catalog/stock fixtures transactionally.
Do not create these records with SQL.

The fixture CLI is deliberately stricter than normal application operations.
After provision, its Plan/lifecycle gate accepts only the six identified seed
table sets. A real test cash session, sale, or unrelated operational row causes
it to refuse; it will not clean or rewrite those records. Prepare independent
isolated copies from the same clean, approved baseline before running the cash,
sale, unrelated-data, and lifecycle CLI scenarios. Never restore over the
source. The physical clone/restore gate remains pending under #239, so these
manual scenarios are PREPARED / NOT RUN until the owner has an approved isolated
target.

Automated evidence for the current code is [Windows Setup run #536](https://github.com/GustavoMFDS/SistemaERP/actions/runs/46934753678)
on `de77cbf9f169aac4e0bebdb3b9b81eaf029d56ac`: ZIP and EDB disposable install
labs, installed-browser acceptance, fixture override refusals, normal app-role
DML blocking/resume, and suspend/activate preservation passed. This run used
GitHub-hosted disposable runners; it did not access the owner's VM. It does not
mark the four physical-copy scenarios above as executed.

Use one isolated copy per scenario and save table counts/record IDs before and
after each CLI attempt:

- `cash`: open a B cash session through the application; `Suspend` and `Revoke`
  must both refuse with the open-cash result and leave membership unchanged.
  Close cash through the application, then verify the closed session remains;
  do not run another lifecycle command on this populated copy.
- `sale`: create one synthetic non-fiscal sale through the application. The
  fixture CLI must refuse the populated state; sale, stock, and membership
  records must remain unchanged.
- `unrelated-data`: create a record outside the fixture through a supported
  application flow. `Plan`/`Apply` must refuse without deleting or rewriting it.
- `lifecycle`: keep operational tables at the exact fixture seed state; run the
  suspend/activate/revoke/activate-refusal sequence below and compare company A
  and all business fixture records before and after.

Never use SQL or cleanup to make any scenario pass. Recreate a scenario only
from its separately approved clean copy.

## Manual homologation checklist

Record an operator, UTC/local time, candidate artifact hash, VM snapshot ID,
result, and evidence path for every row. Each row passes only when its expected
result is observed and the evidence contains no credentials or real data.

| # | Preconditions and steps | Expected result | Evidence and pass criterion |
|---:|---|---|---|
| 1 | Start from the clean VM snapshot. Verify installer signature, approved publisher thumbprint, SHA-256, and workflow provenance; install the approved package. | Installer accepts the approved package and completes without bypassing a gate. | Save sanitized installer log, artifact hash, OS/build, and screenshot. Pass only if all integrity checks match. |
| 2 | Start the installed services and perform the first access with a synthetic administrator created through the documented bootstrap flow. | Health/readiness succeeds; login creates a company-scoped session and HttpOnly refresh cookie. | Save service status and sanitized login result. Pass only if no token/cookie is captured and the correct company is active. |
| 3 | Run the signed fixture `Plan`, confirm the exact clean base profile and protected signed-install evidence, then run `Provision` as described in the Foundation handoff. | The base company and distinct synthetic company B exist as separate tenants; no existing business rows were present or changed. | Save sanitized Plan/Provision output, profile, audit event for legacy adoption when applicable, and company identifiers. Pass only if the base is an exact allowlisted profile and no SQL was run manually. |
| 4 | Verify the fixture's explicitly linked shared user and the user linked only to company A. | Memberships are explicit and active; the shared user's memberships are A+B and the second user's membership is A only. | Save membership screen and sanitized tenant-list results. Pass only if the single-company user sees only A. |
| 5 | Verify the manager role on company A and cashier role on company B for the shared user. | Permission set follows the active tenant and is reloaded after switching. | Save role setup and before/after permission screens. Pass only if a permission granted in one company is not inherited in the other. |
| 6 | On the isolated `cash` copy, open and then close a source-company cash register with a synthetic opening amount. Confirm the recorded session and cash movement after close. | The open session belongs to the source company; close persists its records. An open target cash blocks fixture Suspend/Revoke without mutation. After close, fixture lifecycle remains refused because cash records now exist. | Save register/session IDs, open/close screens, sanitized CLI refusal, and before/after row fingerprints from supported diagnostics. Pass only if no record is deleted, reassigned, reopened, or changed by the refused CLI operation. |
| 7 | On a separate isolated `sale` copy, create one synthetic sale in the source company using a test product and payment. Attempt fixture lifecycle only to confirm fail-closed refusal, then inspect the sale state. | Sale, payment, stock effect, and audit record remain in the source tenant; fixture CLI refuses additional operational rows and does not alter them. | Save synthetic sale ID, sanitized UI/API evidence, refusal, and before/after record fingerprints. Pass only if totals reconcile, data remains unchanged, and no fiscal transmission occurs. |
| 8 | With no pending/review queue records, select the destination company and confirm the switch. | Server rotates refresh token and session generation atomically; destination session and permissions load. | Save from/to tenant IDs, generation delta, response status, and UI screenshot without credential values. Pass only if the prior generation is rejected. |
| 9 | Search source sale/product/customer IDs while in destination; then search destination records while back in source. | No cross-company records or permissions are visible or writable. | Save sanitized query results for both directions. Pass only if all foreign-tenant reads/writes are denied or absent. |
| 10 | Return to the source company after recording its open cash context. | Source cash session and source-only cached context are recovered; destination cash remains separate. | Save source/destination cash session IDs before and after return. Pass only if neither session is reassigned or closed automatically. |
| 11 | Disconnect network, prepare a synthetic source sale, and let the application persist it offline. Attempt a company switch. | Sale remains in the source-scoped queue; switch is blocked. | Save queue summary and blocked-switch screenshot. Pass only if the sale bytes/key/state are unchanged. |
| 12 | Create pending, attention/review, and legacy unowned queue records. Attempt a company switch from another tab. | Every unresolved or legacy record blocks the switch; no record is discarded or transferred. | Save before/after counts and sanitized tab screenshots. Pass only if switch endpoint is not called and all records remain intact. |
| 13 | Restore network and explicitly review/flush the source queue. | The original idempotency key is used once; the sale appears only in its source company. | Save request correlation ID and resulting sale ID without credentials. Pass only if there is no duplicate and no destination-company copy. |
| 14 | Open two tabs in one session and a second independent session for the same user. Switch the first session while the other tab and independent session are active. | Same-family stale tabs lose old access; independent family stays valid in its original company. | Save sanitized tab/session status and family-generation fingerprints only. Pass only if no bearer from the old generation succeeds. |
| 15 | Use the product's supported membership/role administration flow to suspend a destination membership and separately revoke one role while sessions are open. This is distinct from the fixture CLI lifecycle commands. | Suspended membership cannot be selected; changed permissions take effect without a global session escalation. | Save role/membership before/after and sanitized 401/403/API outcomes. Pass only if valid unrelated sessions remain correctly scoped. |
| 16 | Restart the backend service while a valid session exists. | Session state remains authoritative in Garnet; stale generations remain invalid. | Save service logs with secrets redacted and post-restart status. Pass only if startup security probes succeed and no memory fallback is used. |
| 17 | Restart Windows using the normal shutdown flow. | PostgreSQL, Garnet, and Esterium services recover with TLS/ACL/AOF policy intact; company/cash state is preserved. | Save service status, health/readiness, and synthetic record checks. Pass only if no manual security bypass is required. |
| 18 | Create and verify a synthetic backup, then restore it to the separate isolated database/VM using the documented procedure. | Restore completes without touching the source database; company and transaction counts reconcile. | Save backup/restore hashes, migration version, duration, and comparison report. Pass only if the restore target is isolated and integrity checks match. |
| 19 | Apply the approved application update using the supported plan/apply process while retaining the pre-update backup. | Old/new replica mixing is avoided; incompatible legacy JWTs require explicit login; offline queue and cash are preserved. | Save before/after versions, approved package hash, migration state, and sanitized login/queue/cash checks. Pass only if no pending sale or cash session is lost or replayed. |
| 20 | Run final integrity checks: versions, hashes, TLS, ACL, AOF, migration state, service health, tenant tests, and backup status. | All gates and manual checks are green; residual #273 status is accurately recorded. | Attach a signed checklist with evidence links. Pass only if every mandatory row passes and no unresolved critical failure remains. |

### Fixture lifecycle CLI — separate isolated scenario

On a separate `lifecycle` copy with a freshly provisioned fixture and no
operational cash/sale data, run the signed commands in this order:

1. `Plan` must report B as active.
2. `Suspend` then `Activate`; each returns the expected state and preserves
   company A.
3. `Revoke`; `Plan` must report B as revoked.
4. `Activate` must fail with the terminal-revocation message, and a second
   `Plan` must still report revoked. No cashier role or active membership may
   reappear.

Do not run any further fixture lifecycle command on the `cash`, `sale`, or
`unrelated-data` copies. The fixture transaction locks application tables in
PostgreSQL `SHARE` mode; normal DML waits until validation/Apply releases the
locks. A lock timeout is a refusal, not a partial PASS.

## Final acceptance boundary

The feature is integrated into the Foundation. Keep this handoff **BLOCKED**
until the current Foundation candidate's applicable gates are green, provenance
is independently approved, and the owner completes the manual checklist.
Record validated code and Foundation integration SHAs separately. Keep #270
and #8 open until manual homologation is complete; keep #273 open while its
cause remains unknown.
