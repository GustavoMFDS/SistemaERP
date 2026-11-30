-- Restore historical business authorship membership constraints; audit events are separate.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '120s';
ALTER TABLE public.inventory_movements ADD CONSTRAINT core56_inventory_movements_actor_user_id_fk
  FOREIGN KEY (actor_user_id, tenant_id) REFERENCES public.user_tenants(user_id, tenant_id) ON DELETE SET NULL (actor_user_id);
ALTER TABLE public.cash_sessions ADD CONSTRAINT core56_cash_sessions_opened_by_user_id_fk
  FOREIGN KEY (opened_by_user_id, tenant_id) REFERENCES public.user_tenants(user_id, tenant_id) ON DELETE RESTRICT;
ALTER TABLE public.cash_sessions ADD CONSTRAINT core56_cash_sessions_closed_by_user_id_fk
  FOREIGN KEY (closed_by_user_id, tenant_id) REFERENCES public.user_tenants(user_id, tenant_id) ON DELETE SET NULL (closed_by_user_id);
ALTER TABLE public.sales ADD CONSTRAINT core56_sales_created_by_user_id_fk
  FOREIGN KEY (created_by_user_id, tenant_id) REFERENCES public.user_tenants(user_id, tenant_id) ON DELETE RESTRICT;
ALTER TABLE public.ledger_entries ADD CONSTRAINT core56_ledger_entries_created_by_user_id_fk
  FOREIGN KEY (created_by_user_id, tenant_id) REFERENCES public.user_tenants(user_id, tenant_id) ON DELETE SET NULL (created_by_user_id);
ALTER TABLE public.expenses ADD CONSTRAINT core56_expenses_created_by_user_id_fk
  FOREIGN KEY (created_by_user_id, tenant_id) REFERENCES public.user_tenants(user_id, tenant_id) ON DELETE SET NULL (created_by_user_id);
ALTER TABLE public.revenues ADD CONSTRAINT core56_revenues_created_by_user_id_fk
  FOREIGN KEY (created_by_user_id, tenant_id) REFERENCES public.user_tenants(user_id, tenant_id) ON DELETE SET NULL (created_by_user_id);
ALTER TABLE public.invoices ADD CONSTRAINT core56_invoices_created_by_user_id_fk
  FOREIGN KEY (created_by_user_id, tenant_id) REFERENCES public.user_tenants(user_id, tenant_id) ON DELETE SET NULL (created_by_user_id);
ALTER TABLE public.cash_movements ADD CONSTRAINT core56_cash_movements_created_by_user_id_fk
  FOREIGN KEY (created_by_user_id, tenant_id) REFERENCES public.user_tenants(user_id, tenant_id) ON DELETE SET NULL (created_by_user_id);
ALTER TABLE public.data_subject_requests ADD CONSTRAINT core56_data_subject_requests_created_by_user_id_fk
  FOREIGN KEY (created_by_user_id, tenant_id) REFERENCES public.user_tenants(user_id, tenant_id) ON DELETE SET NULL (created_by_user_id);
CREATE INDEX core56_inventory_movements_actor_user_id_idx ON public.inventory_movements(actor_user_id, tenant_id) WHERE actor_user_id IS NOT NULL;
CREATE INDEX core56_cash_sessions_opened_by_user_id_idx ON public.cash_sessions(opened_by_user_id, tenant_id) WHERE opened_by_user_id IS NOT NULL;
CREATE INDEX core56_cash_sessions_closed_by_user_id_idx ON public.cash_sessions(closed_by_user_id, tenant_id) WHERE closed_by_user_id IS NOT NULL;
CREATE INDEX core56_sales_created_by_user_id_idx ON public.sales(created_by_user_id, tenant_id) WHERE created_by_user_id IS NOT NULL;
CREATE INDEX core56_ledger_entries_created_by_user_id_idx ON public.ledger_entries(created_by_user_id, tenant_id) WHERE created_by_user_id IS NOT NULL;
CREATE INDEX core56_expenses_created_by_user_id_idx ON public.expenses(created_by_user_id, tenant_id) WHERE created_by_user_id IS NOT NULL;
CREATE INDEX core56_revenues_created_by_user_id_idx ON public.revenues(created_by_user_id, tenant_id) WHERE created_by_user_id IS NOT NULL;
CREATE INDEX core56_invoices_created_by_user_id_idx ON public.invoices(created_by_user_id, tenant_id) WHERE created_by_user_id IS NOT NULL;
CREATE INDEX core56_cash_movements_created_by_user_id_idx ON public.cash_movements(created_by_user_id, tenant_id) WHERE created_by_user_id IS NOT NULL;
CREATE INDEX core56_data_subject_requests_created_by_user_id_idx ON public.data_subject_requests(created_by_user_id, tenant_id) WHERE created_by_user_id IS NOT NULL;
COMMIT;
