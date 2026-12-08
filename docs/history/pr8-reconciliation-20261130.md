# PR #8: staged historical reconciliation

Baseline 5b8b040abbbe000456856e98fd323f851d35e00f.
Historical head e709e150c41e022a249ae719443c6038161d16a1.
86 changed paths, 69 differing, 17 absent by original name. Do not
reapply migration 0017: the current chain uses that number for barcode
scope; 0053 and 0054 cover parts of the historical relational contract.

This slice addresses only cash opening versus tenant-membership deactivation
through the team and privacy services. Company-row locking and active
membership validation are shared with the existing administrative lock order.
Existing cash must be closed through authorized normal procedures before
deactivating its opener. No data is automatically closed or rewritten.
Other role changes, direct SQL, global user administration and active
requests beyond this opening path are not covered by this claim.

Pending separate reconciliation: audit actor membership constraints;
privacy export before committed audit, consent create/revoke atomic audit;
historical fiscal XML atomicity, inventory and product audit rollback;
all missing historical integration and browser scenarios; remaining tenant
foreign keys and historical migration semantics. Current coverage includes
finance business-day timezone test, cash-close concurrency, all-table
idempotency retention, 28-day offline replay bound, scoped privacy membership,
and migrations 0023/0053/0054. These are not proof of full equivalence.

No schema changes, main merge, live database access or operational acceptance.
Hosted CI required.
