# Historical #8 residual reconciliation — checkpoint 2026-12-08

Status: partial reconciliation, not final acceptance. Historical head e709e150c41e022a249ae719443c6038161d16a1, historical base bd1de27a24d3561e7d611f924bf3f693ef74f76f; 86 changed paths. Frozen Foundation RC1 7ab986fc19078386df3a623b787079dba0fee19e. Do not merge the historical branch wholesale or transplant migration 0017.

## Validated candidate before this test-only delta

PR #287 e072b24b4c14905cb49ef0a8f1084b0b3b02a71a: CI 47982636923 (21 successful jobs), Windows Setup 47982636838 (6 successful, 4 conditional skips). Disposable browser jobs 147195360546 and 147195360634 each reported 234 passed, 6 skipped. These are executions, not distinct tests or physical acceptance. PR #286 CI 47982098754 passed all 21 jobs.

## Historical test path reconciliation

| Historical evidence | Current evidence / classification |
|---|---|
| hardening-round4/5, pdv-offline, prodlike | Existing successor specs; lost committed response restored in #286, account-wide logout restored in #287. Shared cash deliberately remains open after logout. |
| hardening-round7 | tenant-switch, pdv-cash-recovery, pdv-cash-logout successor specs; owner scope/manual checklist remains pending. |
| hardening-round8 | audit-privacy-boundaries and retail-input-validation; payload and route UUIDs restored in #285/#286; duplicate SKU conflict regression added in this delta, not yet validated. |
| hardening-round9 | pdv-cent-rounding and price-drift-queue successor specs; not a claim of full assertion equivalence. |
| offline-integrity | Current retention tests preserve original intent age, refuse ambiguous and expired replay; #286/#287 address missing historical scenarios. |
| finance_timezone_round9_test.go | finance_business_day_test.go verifies day boundaries independent of DB session timezone; exact assertion reconciliation still open. |
| fiscal_integrity_round9_test.go / inventory_integrity_round9_test.go | Current same-name files exist; not yet compared assertion by assertion in this checkpoint. |
| idempotency_retention_test.go | internal/app/idempotency_retention_ci_test.go TestIdempotencyRetentionAllTables covers four current migrated tables, >2000 expired keys, recent keys and second-tenant canary. Source reviewed; independent log attribution still required. |
| products_audit_round9_test.go | product_audit_actor_membership_test.go verifies foreign actor create/update refusal, product/balance/audit counts. |
| privacy_*_round9_test.go | privacy_tenant_membership_test.go, privacy_export_limit_test.go, application/handler/repo tests; #282–#284 restore identified consent, lifecycle, atomic completion, actor guard and export concurrency. Full export scope remains design only. |
| tenant_integrity_round7_test.go | Multi-tenant repo/session/team tests and newer schema controls; relationship-by-relationship equivalence still open. |

## Remaining boundaries

This inventory covers named historical integration/browser paths, not all 86 paths and not a legal guarantee. Continue exact assertion comparison of retained tests, schema constraints and historical docs against current code, without reintroducing unsafe legacy behavior. Full export >200 needs an approved disclosure/operational scope. No physical two-PC, backup restore/reboot, fiscal provider, commercial signature or owner multi-company acceptance is implied. New candidate must pass its exact-head applicable checks; never reuse #287 CI as evidence for changed bytes. Foundation/main/Fresh untouched by this delta.

## Follow-up — relational and integration evidence

Source comparison against historical migration 0017 and historical fiscal/inventory test blobs:

| Historical requirement | Current migration / evidence |
|---|---|
| Tenant-local barcode uniqueness | 0017 tenant-scoped product barcode; TestProductsRepo_TenantIsolation checks same barcode across tenants, same-tenant duplicate refusal and separate lookup. |
| 11 core catalog, inventory, cash and sale relationships | 0053; core_tenant_relationships.sql checks each constraint and nullable category/customer deletion semantics. |
| Ledger sale/cash, idempotency sale, membership role grants | 0054; idempotency sale uses RESTRICT rather than historical CASCADE (retention protection). |
| Fiscal sale, company equality, invoice XML ownership | 0023 NFC-e foundation. |
| Nine business tenant roots | 0055; validated FKs, insert/update/delete refusal and upgrade/rollback/reapply gate. |
| Ten business actor memberships | 0056; historical attribution constraints and migration gate. |
| Audit tenant root and actor membership FK | Not transplanted: audit is intentionally separate, supports unauthenticated/global events (0010), and RecordTx checks membership for tenant+actor business events. Nontransactional security audit and historical attribution differ; this is not DB-wide equivalence. |

The historical 0017 number is occupied; no replacement or new migration is justified by the matched business constraints. Existing 0053–0056 gate deliberately refuses inconsistent historical data instead of repairing it silently. No blanket audit actor FK is proposed. This is a scoped semantic reconciliation, not proof of every database write path.

Exact #288 integration job 147207403709 (run 47986281011) passed: TestFinanceBusinessDayIgnoresDatabaseSessionTimezone, TestFiscalGenerationCommitsInvoiceXMLAndAuditTogether, TestInventoryAdjustmentIsTenantScopedAndAuditedAtomically, TestProductsRepo_TenantIsolation and TestProductMutationRollsBackWhenAuditActorIsOutsideTenant each passed twice; TestIdempotencyRetentionAllTables passed and the v53–56 migration checks completed. The logged FK errors in those migration checks are expected refusal evidence, not failed jobs. Fiscal current test additionally rejects inactive/foreign actors and verifies download hash; inventory current test adds foreign product with/without balance, inactive/foreign actors and exact audit attribution. No real fiscal authorization implied.

The historical repository cross-tenant product update exact ErrNotFound assertion is restored as TestHistoricalProductUpdateTenantBoundary, also testing missing product and a positive same-tenant update. Fixtures are transaction-scoped and require hosted disposable PostgreSQL. This new test is NOT_RUN until exact-head CI. No runtime change in this follow-up. Remaining: assertion-level comparison of finance dates, privacy status/consent actor guards and remaining historical docs/config/code, separate audit-scope decision, owner/manual/physical gates.

## Follow-up — privacy actor authorization

CreateRequest and consent create/revoke previously read active membership without a row lock; status update relied on historical membership in RecordTx. The new candidate takes RequireActiveActorTx for all four paths, with company FK lock before actor on inserts, request row before actor on status mutation, and no change to historical RecordTx semantics. An inactive membership in A remains usable in B only. Integration adds refusal/no committed mutation or audit for the four operations and active positive controls. New evidence pending. This fences concurrent membership/global-user revocation, not every possible concurrent role-permission change. No migration or historical row rewrite.

#288 Setup run 47986281025 failed EDB installed-service Playwright acceptance with sales_create rate-limit backend deadline; component aggregate consequently failed. #289 exact-head CI/Setup 27 applicable jobs passed, but the deadline cause is not established or resolved. No timeout or protection relaxation.

## Concurrent revocation follow-up

#290 exact integration job 147224827268 passed TestPrivacyUserActionsRespectTenantMembership and TestHistoricalProductUpdateTenantBoundary twice. The new hosted-only subtest tests the revocation-wins interleaving for each of the four privacy mutations. It observes the worker's actual blocker via pg_blocking_pids, commits the synthetic membership revocation, requires ErrForbidden, and compares request/consent/audit counts and original status/withdrawal. No fixed-delay inference of lock acquisition. This does not test every role-change or opposite interleaving. Exact-head evidence pending.

Garnet #273: #288 EDB sales_create deadline at 200.2895 ms, pool available snapshot, stale signal. Existing diagnostic notes explicitly distinguish observations from causation; stale is client-wide and does not prove stale connection caused the deadline. #289 Setup passed. No deadline, retry, TLS, ACL or fail-closed changes. Further transport/server phase isolation remains pending.

## Opposite interleaving and role policy

#291 exact integration job 147226722917 passed all four revocation-first subtests twice. This successor adds four mutation-first controls. On the hosted disposable database only, a short bounded SHARE lock on audit_logs pauses each operation before audit insert; pg_blocking_pids observes operation -> audit gate and revocation -> operation. Release gate, require successful audited mutation and subsequent membership revocation with exact record counts and status/withdrawal checks. No application code changes. Exact-head execution pending. The fixture deliberately does not run in a store or external database.

Role review: migration 0009 assigns privacy:read/write to admin; router checks these permissions via LoadPermissions/RequirePermission for every request. Team UpdateMember accepts manager/cashier, rejects changing an existing admin and locks the company before membership mutations; 0033 restricts team:manage to admin. Thus no supported team role downgrade of the seeded privacy administrator was identified. Do not add an independent hardcoded admin restriction or claim custom role/controlled provisioning changes are transaction-fenced. External SQL/permission changes and session-family invalidation during an already-authorized operation remain separate policy questions. No runtime role policy change.

## Exact-head reconciliation receipt — #292

All preceding NOT_RUN / pending CI statements describe their historical checkpoint, not the final candidate status. Exact head 6639ebccffd8e573887e44bac486f6c18e90a64c: [CI 47993001766](https://github.com/GustavoMFDS/SistemaERP/actions/runs/47993001766) 21/21; [Setup 47993001735](https://github.com/GustavoMFDS/SistemaERP/actions/runs/47993001735) 6/6 applicable, four conditional skips. Both disposable E2E runs reported 235 passed and six skipped (470 successful test executions, not 470 unique tests). E2E_DISPOSABLE_DATABASE=1 confirmed, duplicate SKU guard enabled. Integration job 147229487916 passed eight LGPD concurrency interleavings twice (16 successful subtest executions). Product cross-tenant update test passed in earlier exact-head integration logs, and the successor CI is green.

Historical BUSINESS_TIMEZONE setting was configurable; current finance queries use America/Sao_Paulo explicitly. Current test covers inclusive start/exclusive end, UTC session independence, 30.00 net and two payment rows. Fixed-zone scope is not equivalent to arbitrary timezone configuration; owner scope decision remains open. Historical audit FK and idempotency cascade are intentionally not transplanted. Full export >200 design is not implementation. This is still not an exhaustive 86-path acceptance.

Host custody: both #292 archive hashes and 394 listed app-update bundle files verified independently; 112 SQL manifest entries match previous archives, not installed schema. Backup #239: 5 December archive hash verified, age exceeds the 30h update gate. Fresh isolated PostgreSQL 16.15 is initialized, listener 127.0.0.1:55432, pg_isready passed; TLS verify-full reaches authentication without credentials and plaintext is refused. [Recovery checkpoint](https://github.com/GustavoMFDS/SistemaERP/issues/239#issuecomment-7525298766) is not authenticated restore evidence. No restored rows, source equivalence, current backup, VM Final update or commercial approval. #273 Garnet cause unresolved. No promotion.

This documentation-only successor is separate from the frozen #292 artifact source. Its own checks, if run, do not retroactively change the provenance of #292 artifacts.
