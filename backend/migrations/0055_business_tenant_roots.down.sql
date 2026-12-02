-- Remove only v55 constraints and indexes; preserve all records.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '120s';
DROP INDEX public.core55_expenses_tenant_idx;
DROP INDEX public.core55_revenues_tenant_idx;
DROP INDEX public.core55_accounts_payable_tenant_idx;
DROP INDEX public.core55_accounts_receivable_tenant_idx;
ALTER TABLE public.accounts_receivable DROP CONSTRAINT core55_accounts_receivable_tenant_fk;
ALTER TABLE public.accounts_payable DROP CONSTRAINT core55_accounts_payable_tenant_fk;
ALTER TABLE public.revenues DROP CONSTRAINT core55_revenues_tenant_fk;
ALTER TABLE public.expenses DROP CONSTRAINT core55_expenses_tenant_fk;
ALTER TABLE public.ledger_entries DROP CONSTRAINT core55_ledger_entries_tenant_fk;
ALTER TABLE public.cash_registers DROP CONSTRAINT core55_cash_registers_tenant_fk;
ALTER TABLE public.products DROP CONSTRAINT core55_products_tenant_fk;
ALTER TABLE public.categories DROP CONSTRAINT core55_categories_tenant_fk;
ALTER TABLE public.customers DROP CONSTRAINT core55_customers_tenant_fk;
COMMIT;
