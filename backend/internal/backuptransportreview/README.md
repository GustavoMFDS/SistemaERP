# PR278 transport admission review

This is a design checkpoint, not an authorization to use a maintenance tool.

## Evidence

- Baseline: PR278 at 2a501e00e9fac8c244402c079bfd4e3ed88fee70.
- Local rollback fix: 56ae5fe114fd2a966fb497b7be5ad2055bcc082e.
- Pinned pgx v5.9.2: configuration parsing merges environment and service settings; the authentication dispatcher accepts AuthenticationOk, cleartext, MD5, SASL and GSS. ChannelBinding=require is checked inside scramAuth, not before every authentication branch.
- Review-only characterization uses generated TLS certificates, net.Pipe, no listening socket, no real credential, and a synthetic identity. Verified TLS plus AuthenticationOk without SCRAM is accepted; unrelated CA and wrong hostname are rejected. Three cases repeated ten times.

## Decision

Do not admit direct pgx replacement on the strength of TLS and channel binding alone. Preserve mandatory SCRAM and the existing role/transaction/ACL gates. Do not add a home-grown authentication implementation just to pass CI.

Evaluate the installed PostgreSQL 16 client library's explicit authentication-method policy and bounded native API as a separate design, including version and binary provenance, isolation from ambient connection settings, certificate verification, sanitized errors, and actual protocol tests on disposable EDB and ZIP runners. If not demonstrably supported, retain the manual procedure rather than weakening authentication policy.

Acceptance requires rejection before transmitting any credential to a peer requesting an unapproved authentication method, positive SCRAM/TLS test, wrong CA/hostname, no-auth/MD5/cleartext negative cases, immutable target identity, ACL and rollback regression, and uncertain-commit recovery. No operational execution is authorized by these tests.

No production implementation, package signing, release, or live database change.

## Native client characterization on Windows

The local opt-in test exercises the installed psql 16.13 executable against an ephemeral TLS loopback protocol fixture, never a database. With require_auth=scram-sha-256 and verify-full, the native client rejects no-auth, cleartext, MD5, wrong CA and wrong hostname. No credential is provided and no response bytes are observed after rejected authentication challenges. Ten repeated runs of the two characterization tests yielded 80/80 expected outcomes. Go vet passed. This qualifies the negative behavior of this observed client, not positive SCRAM, native API integration, or binary provenance. Host libpq SHA256 71327EB6812462BB4219B63EF0B9ACBD17A9DDB6CC6E366F27FE781C2D3E29B9; psql SHA256 94ED79890A1951FA8797C59D8F231A3162744D63814D5FD74AD87821FCFDD27E. Both NotSigned. The release uses pinned PostgreSQL 16.15 EDB/ZIP packages; repeat on those exact hosted runner binaries. No admission or update.
## Pinned release ZIP characterization

The archived PostgreSQL 16.15-5 EDB ZIP was found in earlier PR232 lab evidence and matched the existing repository pin (SHA256 43BB45F173A6F08CF1D29A97A6D8DEB119E8E8093A24C00D2D1001A0CCAA8281). The opt-in test verifies this digest before materializing 74 direct binary entries in a test-owned temporary directory, verifies psql 16.15, and limits the child PATH to its staged binary directory and Windows System32. All five negative native cases pass on the exact ZIP, and ten repetitions of the combined pgx/native characterization produce 80/80 expected outcomes. Go vet and diff check pass. This is a client-only fixture without database access or credentials; it does not prove positive SCRAM, EDB EXE parity, API integration, rollback under uncertain commit, or operational approval. The original archive and installed PostgreSQL remain untouched.