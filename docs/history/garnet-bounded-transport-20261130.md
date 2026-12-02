# Local Garnet transport candidate

Control: pinned Garnet 2.2.3, 16 concurrent refresh/limiter callers, 200 ms limiter deadline, fail-closed TLS ACL and durable AOF. Runs 46359042397 and 46360484843 reproduced persistent transport failure; 2.2.14 comparison 46360103739 also failed. Run 46363351831 passed both write and verify phases with PoolSize=1 and MaxActiveConns=1, original order and unchanged contract. This is evidence for a bounded transport workaround, not an established upstream root cause.

Apply the cap only inside the existing installed Windows production local-startup branch, only for loopback TCP with TLS. Remote clients, plaintext clients, credentials, certificate configuration, deadlines, vendor pins, AOF settings and existing retry settings are unchanged. Native test disables retries as before, asserts the production helper is active, and checks exact counts and repeated 16-call bursts. No diagnostic workflow or raw error logging imported.

A one-connection cap can create head-of-line blocking, especially if optional cache operations are slow. The candidate requires full CI and signed/unsigned applicable Windows setup gates, repeated native recovery tests, and later physical concurrent terminal workload verification. Do not claim throughput or operational readiness from the isolated pass. No merge into main or deployment.
