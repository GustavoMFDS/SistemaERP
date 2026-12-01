# EDB first-install Garnet deadline investigation (#273)

Baseline Foundation 7b325067, PR #272 d8ec6f29. The EDB installer
failed on both heads, before the new session store was wired. Foundation
job 142347769595 recorded auth_login success at 181.7713 ms followed
by auth_login_identifier deadline at 200.0943 ms; both had the
point-in-time pool label available. The startup contract succeeded
on that run. PR #272 job 142353747941 recorded redis-security /
rate-limit-atomic / deadline during startup. The standalone native
Garnet recovery passed on the corrected PR head. These observations
do not establish a root cause or establish an EDB-specific causal effect.

This candidate records completed wait, pool timeout, miss, unusable,
stale and none observations for failed limiter calls and adds numeric
client-wide pool deltas and elapsed time to startup failure evidence.
The installer accepts only the new fixed metric labels and numeric event
format. No keys, arguments, addresses, user identifiers, credentials or
raw error strings are collected. Existing deadlines, retries, transport,
TLS, ACL, AOF, rate-limit policy and acceptance gates remain unchanged.

Limitations: go-redis counts successful waits and pool-specific timeouts,
not context-canceled waits. Concurrent calls can observe the same
client-wide deltas; absence of a signal does not prove absence of waiting.
A miss is not proof of a new successful connection. These observations
cannot independently distinguish TLS, server execution, scheduling,
or storage latency. Compare EDB and ZIP first-install evidence and the
native recovery test before changing any runtime policy. If the evidence
is insufficient, isolate and measure the transport and server phases
in disposable CI, rather than increasing the 200 ms budget blindly.
