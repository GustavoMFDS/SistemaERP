# Controlled full subject export — proposed contract (PRIV-05)

Status: DESIGN ONLY / NOT IMPLEMENTED / NOT ACCEPTED. The existing synchronous endpoint refuses collections above 200 records with 422 and no partial payload. Do not raise or remove that cap as a shortcut. The historical #8 endpoint also capped collections at 200, silently; this is additional product scope rather than a lost full-export implementation.

## Proposed operational boundary

- An explicit, separately authorized export workflow bound to a single stored, in-progress export request, identified subject, tenant and current actor. No arbitrary subject/table selectors, wildcard export, direct SQL from operators, or use of a production database for tests.
- Define a versioned allowlist and disclosure scope with the privacy owner and legal/accounting reviewers. The existing direct fields, sales/invoice references, requests, consents and actor-event references are a starting point, not a guarantee of complete legal disclosure. Never include passwords/hashes, refresh tokens, unrelated tenant records or raw fiscal XML without a specifically approved procedure.
- Use a consistent database snapshot; deterministic keyset ordering including unique tie breakers, bounded batches, cancellation and deadline checks. Do not assemble an unbounded map in process memory or paginate independently across changing snapshots.
- Explicit configurable limits on rows, bytes, time, concurrency and staging disk, with capacity preflight and fail-closed overflow; larger requests require an approved escalation, not silent truncation. Measure synthetic stress before choosing numeric limits.
- Stage privately with restrictive ACL and encryption at rest, no public link, no secrets or personal payload in logs. Manifest includes schema version, section counts, digests and completion flag. No partial delivery or success audit on failure. Verify counts/digests and commit the authorized success audit before exposing any artifact; design crash reconciliation for staged files versus DB commit. Keep generation, download and delivery authorization separate; revoke or expire access and securely dispose of staged data under an approved retention policy.
- Confirm request/actor/tenant still authorized at the delivery boundary; cancellation before release must deny access. No automatic retry after ambiguous delivery; distinguish generated, available, delivered and acknowledged states.
- Require authenticated, non-cacheable transfer; recipient identity and out-of-band delivery approval belong to the operator process. Do not automatically mark the privacy request completed merely because an export was generated.

## Mandatory evidence before implementation acceptance

Use synthetic disposable fixtures: 0/200/201 rows per section, large multi-section histories, ties in timestamps, concurrent inserts/updates/cancellation, membership/permission revocation, shared identities, unrelated tenant canaries, disk/byte/time cap, interrupted staging, audit failure, crash at each commit/publication boundary, expired and repeated download, digest mismatch, cleanup and backup/restore handling. Confirm no partial data release and no cross-tenant or secret leakage. Validate resource budgets on Windows lab and current-head CI. Legal scope, operational ownership, retention and physical acceptance remain open.

This document does not authorize a new release or any export of real personal data.
