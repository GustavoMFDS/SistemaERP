-- 0055: validate business tenant roots without modifying historical data.
-- Global audit events and actor membership semantics are deliberately separate.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '120s';
ALTER TABLE public.customers ADD CONSTRAINT core55_customers_tenant_fk
  FOREIGN KEY (tenant_id) REFERENCES public.companies(id) ON DELETE RESTRICT;
ALTER TABLE public.categories ADD CONSTRAINT core55_categories_tenant_fk
  FOREIGN KEY (tenant_id) REFERENCES public.companies(id) ON DELETE RESTRICT;
ALTER TABLE public.products ADD CONSTRAINT core55_products_tenant_fk
  FOREIGN KEY (tenant_id) REFERENCES public.companies(id) ON DELETE RESTRICT;
ALTER TABLE public.cash_registers ADD CONSTRAINT core55_cash_registers_tenant_fk
  FOREIGN KEY (tenant_id) REFERENCES public.companies(id) ON DELETE RESTRICT;
ALTER TABLE public.ledger_entries ADD CONSTRAINT core55_ledger_entries_tenant_fk
  FOREIGN KEY (tenant_id) REFERENCES public.companies(id) ON DELETE RESTRICT;
ALTER TABLE public.expenses ADD CONSTRAINT core55_expenses_tenant_fk
  FOREIGN KEY (tenant_id) REFERENCES public.companies(id) ON DELETE RESTRICT;
ALTER TABLE public.revenues ADD CONSTRAINT core55_revenues_tenant_fk
  FOREIGN KEY (tenant_id) REFERENCES public.companies(id) ON DELETE RESTRICT;
ALTER TABLE public.accounts_payable ADD CONSTRAINT core55_accounts_payable_tenant_fk
  FOREIGN KEY (tenant_id) REFERENCES public.companies(id) ON DELETE RESTRICT;
ALTER TABLE public.accounts_receivable ADD CONSTRAINT core55_accounts_receivable_tenant_fk
  FOREIGN KEY (tenant_id) REFERENCES public.companies(id) ON DELETE RESTRICT;
CREATE INDEX core55_expenses_tenant_idx ON public.expenses(tenant_id);
CREATE INDEX core55_revenues_tenant_idx ON public.revenues(tenant_id);
CREATE INDEX core55_accounts_payable_tenant_idx ON public.accounts_payable(tenant_id);
CREATE INDEX core55_accounts_receivable_tenant_idx ON public.accounts_receivable(tenant_id);
COMMIT;
