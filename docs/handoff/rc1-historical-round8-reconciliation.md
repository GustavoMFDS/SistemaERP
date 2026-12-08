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
