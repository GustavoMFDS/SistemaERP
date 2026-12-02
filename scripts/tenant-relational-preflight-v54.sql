-- Read-only historical #8 preflight, schema 54. Counts only, no row IDs or PII.
-- Nonzero values require review; never auto-repair or grant membership.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '60s';
SET LOCAL lock_timeout = '3s';
SELECT contract, inconsistent_rows FROM (
SELECT 'root.customers' AS contract, count(*) AS inconsistent_rows FROM public.customers r WHERE r.tenant_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id=r.tenant_id)
UNION ALL
SELECT 'root.categories' AS contract, count(*) AS inconsistent_rows FROM public.categories r WHERE r.tenant_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id=r.tenant_id)
UNION ALL
SELECT 'root.products' AS contract, count(*) AS inconsistent_rows FROM public.products r WHERE r.tenant_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id=r.tenant_id)
UNION ALL
SELECT 'root.cash_registers' AS contract, count(*) AS inconsistent_rows FROM public.cash_registers r WHERE r.tenant_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id=r.tenant_id)
UNION ALL
SELECT 'root.ledger_entries' AS contract, count(*) AS inconsistent_rows FROM public.ledger_entries r WHERE r.tenant_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id=r.tenant_id)
UNION ALL
SELECT 'root.expenses' AS contract, count(*) AS inconsistent_rows FROM public.expenses r WHERE r.tenant_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id=r.tenant_id)
UNION ALL
SELECT 'root.revenues' AS contract, count(*) AS inconsistent_rows FROM public.revenues r WHERE r.tenant_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id=r.tenant_id)
UNION ALL
SELECT 'root.accounts_payable' AS contract, count(*) AS inconsistent_rows FROM public.accounts_payable r WHERE r.tenant_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id=r.tenant_id)
UNION ALL
SELECT 'root.accounts_receivable' AS contract, count(*) AS inconsistent_rows FROM public.accounts_receivable r WHERE r.tenant_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id=r.tenant_id)
UNION ALL
SELECT 'root.audit_logs' AS contract, count(*) AS inconsistent_rows FROM public.audit_logs r WHERE r.tenant_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.companies c WHERE c.id=r.tenant_id)
UNION ALL
SELECT 'actor.inventory_movements.actor_user_id' AS contract, count(*) AS inconsistent_rows FROM public.inventory_movements r WHERE r.tenant_id IS NOT NULL AND r.actor_user_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_tenants m WHERE m.tenant_id=r.tenant_id AND m.user_id=r.actor_user_id)
UNION ALL
SELECT 'actor.cash_sessions.opened_by_user_id' AS contract, count(*) AS inconsistent_rows FROM public.cash_sessions r WHERE r.tenant_id IS NOT NULL AND r.opened_by_user_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_tenants m WHERE m.tenant_id=r.tenant_id AND m.user_id=r.opened_by_user_id)
UNION ALL
SELECT 'actor.cash_sessions.closed_by_user_id' AS contract, count(*) AS inconsistent_rows FROM public.cash_sessions r WHERE r.tenant_id IS NOT NULL AND r.closed_by_user_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_tenants m WHERE m.tenant_id=r.tenant_id AND m.user_id=r.closed_by_user_id)
UNION ALL
SELECT 'actor.sales.created_by_user_id' AS contract, count(*) AS inconsistent_rows FROM public.sales r WHERE r.tenant_id IS NOT NULL AND r.created_by_user_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_tenants m WHERE m.tenant_id=r.tenant_id AND m.user_id=r.created_by_user_id)
UNION ALL
SELECT 'actor.ledger_entries.created_by_user_id' AS contract, count(*) AS inconsistent_rows FROM public.ledger_entries r WHERE r.tenant_id IS NOT NULL AND r.created_by_user_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_tenants m WHERE m.tenant_id=r.tenant_id AND m.user_id=r.created_by_user_id)
UNION ALL
SELECT 'actor.expenses.created_by_user_id' AS contract, count(*) AS inconsistent_rows FROM public.expenses r WHERE r.tenant_id IS NOT NULL AND r.created_by_user_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_tenants m WHERE m.tenant_id=r.tenant_id AND m.user_id=r.created_by_user_id)
UNION ALL
SELECT 'actor.revenues.created_by_user_id' AS contract, count(*) AS inconsistent_rows FROM public.revenues r WHERE r.tenant_id IS NOT NULL AND r.created_by_user_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_tenants m WHERE m.tenant_id=r.tenant_id AND m.user_id=r.created_by_user_id)
UNION ALL
SELECT 'actor.invoices.created_by_user_id' AS contract, count(*) AS inconsistent_rows FROM public.invoices r WHERE r.tenant_id IS NOT NULL AND r.created_by_user_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_tenants m WHERE m.tenant_id=r.tenant_id AND m.user_id=r.created_by_user_id)
UNION ALL
SELECT 'actor.cash_movements.created_by_user_id' AS contract, count(*) AS inconsistent_rows FROM public.cash_movements r WHERE r.tenant_id IS NOT NULL AND r.created_by_user_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_tenants m WHERE m.tenant_id=r.tenant_id AND m.user_id=r.created_by_user_id)
UNION ALL
SELECT 'actor.data_subject_requests.created_by_user_id' AS contract, count(*) AS inconsistent_rows FROM public.data_subject_requests r WHERE r.tenant_id IS NOT NULL AND r.created_by_user_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_tenants m WHERE m.tenant_id=r.tenant_id AND m.user_id=r.created_by_user_id)
UNION ALL
SELECT 'actor.audit_logs.actor_user_id' AS contract, count(*) AS inconsistent_rows FROM public.audit_logs r WHERE r.tenant_id IS NOT NULL AND r.actor_user_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.user_tenants m WHERE m.tenant_id=r.tenant_id AND m.user_id=r.actor_user_id)
) AS findings ORDER BY contract;
COMMIT;
