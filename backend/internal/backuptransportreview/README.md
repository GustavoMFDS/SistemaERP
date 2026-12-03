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
