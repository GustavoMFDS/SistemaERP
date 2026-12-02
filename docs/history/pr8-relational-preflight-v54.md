# PR #8 — relational reconciliation at schema 54

Historical source: e709e150c41e022a249ae719443c6038161d16a1, migration 0017_tenant_relational_integrity. Current foundation: 5b8b040abbbe000456856e98fd323f851d35e00f; candidate inventory: 265ad48e77f309fb3becab822224247942ab6c7f.

## Already implemented

- Tenant-local membership activation and barcode uniqueness: current 0017 and membership lifecycle migrations.
- Fiscal tenant/company consistency and invoice/XML relationships: 0023.
- Eleven core relational constraints: 0053.
- Financial sale/session links, idempotency sale link, membership role grants: 0054.
- The old cascade for idempotency sale deletion was replaced by RESTRICT in 0054. Do not replay old 0017 or replace the current migration.
- Candidate #251 enforces transactional audit membership; #250 serializes cash opening and membership deactivation; #252–254 cover privacy; #255 covers legacy fiscal XML; #259 tests inventory adjustment rollback.

## Remaining database-level gaps

Nine non-null tenant roots from 0003 have no direct company foreign key: customers, categories, products, cash_registers, ledger_entries, expenses, revenues, accounts_payable, accounts_receivable. The nullable audit_logs tenant is the tenth root; 0010 intentionally permits global/unauthenticated events.

The old migration specified eleven actor membership relationships: inventory_movements.actor_user_id; cash_sessions.opened_by_user_id and closed_by_user_id; sales.created_by_user_id; ledger_entries, expenses, revenues, invoices, cash_movements and data_subject_requests.created_by_user_id; audit_logs.actor_user_id. Current application checks are not equivalent to these eleven database constraints. Failed authentication/audit events may legitimately refer to a user outside the requested tenant, and inactive memberships must remain valid historical associations. Do not add blanket audit actor constraints or backfill membership from historical business rows.

## Read-only preflight

Use scripts/tenant-relational-preflight-v54.sql on an explicitly selected schema-54 disposable restore or approved read-only connection. Run psql -X -v ON_ERROR_STOP=1 -f scripts/tenant-relational-preflight-v54.sql with the operator's existing connection settings. No passwords or connection strings in logs. The script starts a read-only repeatable-read transaction, returns 21 aggregate counts only, and uses bounded statement/lock timeouts. It does not change records, schema, grants or membership. Audit rows with null tenant/actor are excluded from the actor check; inactive memberships count as existing.

A nonzero count is a review finding, not authority to delete, reassign, anonymize or grant access. Even zero counts do not prove historical authorization or absence of races after the snapshot. Before schema changes, agree on historical actor and deletion semantics, test upgrade/rollback on a restored disposable database, and confirm release/installer schema gates. No production dataset has been checked.

Hosted integration runs the preflight against its existing disposable test DB and verifies exactly 21 correctly shaped aggregate rows. This checks executable SQL and scope, not production readiness or a zero finding requirement. Migration creation and enforcement are separate decisions. Historical #8 remains open.

## Synthetic detection contract

The separate hosted CI probe creates a fresh schema-54 database without demo seed, refuses reuse, checks 21 zero baseline counts, then inserts one orphan category, one expense with a foreign actor, and one audit event with a foreign actor. A valid category, inactive historical membership, actorless records and a global audit event are negative controls. Exactly three counters must increase to one; every other counter must remain zero. Two repeated read-only scans must preserve the fingerprints of all rows in the six affected tables. The database is discarded after the test; no production connection or constraint bypass is used. This is representative detection evidence, not positive coverage for every counter or proof that a foreign audit actor is invalid. No new constraints are introduced.

## Business tenant roots v55 candidate

Nine non-null business roots gain validated RESTRICT foreign keys in a single transaction; four non-indexed tenant columns gain indexes. No audit root or actor FK is added. Existing inconsistent data causes atomic refusal; no automatic repair. Hosted CI checks refusal on a synthetic historical orphan, all nine direct insert/update/delete contracts, rollback/reapply and unchanged fixture fingerprints. Production restored-data preflight and operational release validation remain separate.

## Business authorship v56 candidate

Restore ten historical business actor membership FKs: required cash opener and sale author RESTRICT; eight nullable relationships SET NULL (actor column only) on explicit membership deletion. Inactivation preserves attribution and does not itself authorize new actions; application access checks remain mandatory. This restores the historical distinction rather than forcing a universal delete policy. Audit logs retain their separate global/stale-token semantics. Tests require atomic refusal, foreign-member update rejection in every relationship, inactive membership preservation, required deletion refusal, nullable unlink without tenant loss, audit exception and rollback/reapply. No production data repair or implicit grants.
