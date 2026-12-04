# Administrative recovery — initial security contract

Status: design and pure synthetic classification only; no executable reset path.

The installed build's ordinary staff recovery intentionally excludes administrator accounts. A valid administrator identity, active membership, and HTTP 200 readiness have been observed in the final VM; this does not establish that the supplied password is correct. No recovery operation on that VM is authorized by this document.

## Separate recovery modes

* Production: require an independently established owner-recovery authority (for example an owner-held recovery factor provisioned at enrollment). Design enrollment, revocation, loss, multi-company impact and rate limiting before implementing a public recovery surface. Do not weaken staff reset or expose an anonymous administrator reset endpoint.
* Synthetic final laboratory: exact fixture identity and a single active administrator/membership only. Classification merely permits further review, never authorizes a reset. Require explicit owner approval, trusted installation evidence, signed maintenance tooling and an independently verified local operator authorization mechanism. Missing or ambiguous proof means refuse.

## Transaction contract, pending implementation

Require verified backup and an isolated restore before a live credential mutation. Bind approved operation to installation, immutable company and user IDs, observed credential version, and a unique operation ID. Recheck authorization and scope within the transaction; use the existing company-before-user lock order. Change only the designated credential and version, revoke outstanding recovery requests, and record a truthful recovery-specific audit event in the same transaction. No changes to roles, memberships, business data or other credentials. Never impersonate the account in audit. Verify old access and refresh credentials fail and new login succeeds. No secret in command-line arguments, logs, evidence, or chat. If commit is uncertain, reconcile from audit and state before any retry. Do not rerun first-admin bootstrap.

## Required validation

Test the exact synthetic profile and rejection of all mismatched, suspended, incomplete or multiple-identity states. Before admission, add transactional rollback, concurrent change, single-use authorization, old-session invalidation, scope changes, replay, lost commit, signed tool provenance, and hosted disposable Windows EDB/ZIP tests. No production implementation or VM credential change is included in this commit.

## Review-only signature and replay contract

The experimental local contract uses Ed25519 and a fixed-width domain-separated message binding installation, independently verified backup and restore receipts, company and user UUIDs, unique operation UUID, credential version, issue time and expiry. The maximum lifetime is ten minutes, a provisional design choice. Version zero is valid under migration 0051; negative and maximum signed 64-bit versions are refused. A trusted public key must be independently enrolled and authenticated before this mechanism can be considered for admission. Self-issued approvals and new keys enrolled after lockout are not proof of ownership. The signature verifier returns review-only, never permission to mutate. Replay classification refuses repetition of committed and aborted IDs, and requires reconciliation of unknown/in-progress states. There is no durable ledger or transaction lock yet; replay resistance is not proven. All signing keys in the unit tests are public deterministic test fixtures.

The current VM has no product images and no verified pre-recovery backup/restore. Avoid the circular dependency between administrator recovery and the final image-bearing update backup: a separately approved and verified baseline backup/restore without photos can serve only as a pre-recovery safety artifact; it cannot satisfy the later image-bearing update gate. Retain that later gate unchanged. Offline PDV reconciliation remains required before quiescence. No backup, restoration or reset is performed by this code.

## Persistent replay experiment (review branch only)

A dedicated hosted PostgreSQL 16 fixture tests a primary-key reservation committed before a hypothetical effect, identical-operation races, digest mismatch, terminal-state replay and reconnect/rollback behavior. It does not access application tables, reset passwords, or add a production migration. The ledger's production placement, privilege model, atomic effect/audit transaction and independent owner authority are unresolved. Restoring an older database could rewind a ledger; admission will require independent non-rewindable recovery evidence or an independently verified installation generation change. A successful fixture is not proof of end-to-end replay prevention. The diagnostic workflow is temporary and must not be included in a release.
