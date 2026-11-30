#!/usr/bin/env bash
# Hosted CI only: isolated upgrade, refusal and rollback evidence.
set -euo pipefail
[[ "$GITHUB_ACTIONS" == true && "$RUNNER_ENVIRONMENT" == github-hosted ]]
db=sistemaemgo_core55_ci
admin() { docker compose exec -T db psql -X -qAt -U sistemaemgo -d postgres -v ON_ERROR_STOP=1 "$@"; }
probe() { docker compose exec -T db psql -X -qAt -U sistemaemgo -d "$db" -v ON_ERROR_STOP=1 "$@"; }
migrate_db() {
  docker run --rm --network host -v "$PWD/backend/migrations:/migrations:ro" migrate/migrate:v4.17.1 \
    -path=/migrations -database="postgres://sistemaemgo:sistemaemgo@127.0.0.1:5433/$db?sslmode=disable" "$@"
}
version() { probe -c "SELECT version || ':' || dirty FROM schema_migrations"; }
[[ "$(admin -c "SELECT count(*) FROM pg_database WHERE datname='$db'")" == 0 ]]
admin -c "CREATE DATABASE $db OWNER sistemaemgo;"
trap 'admin -c "DROP DATABASE sistemaemgo_core55_ci WITH (FORCE);"' EXIT
migrate_db goto 54
[[ "$(version)" == '54:false' ]]
probe <<'SQL'
BEGIN;
INSERT INTO public.companies(id,legal_name,trade_name,cnpj) VALUES ('55000000-0000-4000-8000-000000000001','CI55 customers','CI55 customers','00000000550000');
INSERT INTO public.customers(id,tenant_id,name) VALUES ('55000000-0000-4000-8000-000000000101','55000000-0000-4000-8000-000000000001','CI customer');
INSERT INTO public.companies(id,legal_name,trade_name,cnpj) VALUES ('55000000-0000-4000-8000-000000000002','CI55 categories','CI55 categories','00000000550001');
INSERT INTO public.categories(id,tenant_id,name) VALUES ('55000000-0000-4000-8000-000000000102','55000000-0000-4000-8000-000000000002','CI category');
INSERT INTO public.companies(id,legal_name,trade_name,cnpj) VALUES ('55000000-0000-4000-8000-000000000003','CI55 products','CI55 products','00000000550002');
INSERT INTO public.products(id,tenant_id,sku,name,unit,price_cash) VALUES ('55000000-0000-4000-8000-000000000103','55000000-0000-4000-8000-000000000003','CI55-PRODUCT','CI product','UN',1);
INSERT INTO public.companies(id,legal_name,trade_name,cnpj) VALUES ('55000000-0000-4000-8000-000000000004','CI55 cash_registers','CI55 cash_registers','00000000550003');
INSERT INTO public.cash_registers(id,tenant_id,name) VALUES ('55000000-0000-4000-8000-000000000104','55000000-0000-4000-8000-000000000004','CI register');
INSERT INTO public.companies(id,legal_name,trade_name,cnpj) VALUES ('55000000-0000-4000-8000-000000000005','CI55 ledger_entries','CI55 ledger_entries','00000000550004');
INSERT INTO public.ledger_entries(id,tenant_id,entry_type,amount_net) VALUES ('55000000-0000-4000-8000-000000000105','55000000-0000-4000-8000-000000000005','expense',1);
INSERT INTO public.companies(id,legal_name,trade_name,cnpj) VALUES ('55000000-0000-4000-8000-000000000006','CI55 expenses','CI55 expenses','00000000550005');
INSERT INTO public.expenses(id,tenant_id,description,amount,occurred_at) VALUES ('55000000-0000-4000-8000-000000000106','55000000-0000-4000-8000-000000000006','CI expense',1,now());
INSERT INTO public.companies(id,legal_name,trade_name,cnpj) VALUES ('55000000-0000-4000-8000-000000000007','CI55 revenues','CI55 revenues','00000000550006');
INSERT INTO public.revenues(id,tenant_id,description,amount,occurred_at) VALUES ('55000000-0000-4000-8000-000000000107','55000000-0000-4000-8000-000000000007','CI revenue',1,now());
INSERT INTO public.companies(id,legal_name,trade_name,cnpj) VALUES ('55000000-0000-4000-8000-000000000008','CI55 accounts_payable','CI55 accounts_payable','00000000550007');
INSERT INTO public.accounts_payable(id,tenant_id,description,amount,due_date) VALUES ('55000000-0000-4000-8000-000000000108','55000000-0000-4000-8000-000000000008','CI payable',1,current_date);
INSERT INTO public.companies(id,legal_name,trade_name,cnpj) VALUES ('55000000-0000-4000-8000-000000000009','CI55 accounts_receivable','CI55 accounts_receivable','00000000550008');
INSERT INTO public.accounts_receivable(id,tenant_id,description,amount,due_date) VALUES ('55000000-0000-4000-8000-000000000109','55000000-0000-4000-8000-000000000009','CI receivable',1,current_date);
INSERT INTO public.accounts_receivable(id,tenant_id,description,amount,due_date)
 VALUES ('55000000-0000-4000-8000-000000009999','55000000-0000-4000-8000-000000000999','CI55 historical orphan',1,current_date);
COMMIT;
SQL
fingerprint() {
  probe <<'SQL'
SELECT md5(string_agg(row_data, E'\n' ORDER BY row_data)) FROM (
 SELECT 'companies:' || to_jsonb(r)::text AS row_data FROM public.companies r
 UNION ALL SELECT 'customers:' || to_jsonb(r)::text AS row_data FROM public.customers r
 UNION ALL SELECT 'categories:' || to_jsonb(r)::text AS row_data FROM public.categories r
 UNION ALL SELECT 'products:' || to_jsonb(r)::text AS row_data FROM public.products r
 UNION ALL SELECT 'cash_registers:' || to_jsonb(r)::text AS row_data FROM public.cash_registers r
 UNION ALL SELECT 'ledger_entries:' || to_jsonb(r)::text AS row_data FROM public.ledger_entries r
 UNION ALL SELECT 'expenses:' || to_jsonb(r)::text AS row_data FROM public.expenses r
 UNION ALL SELECT 'revenues:' || to_jsonb(r)::text AS row_data FROM public.revenues r
 UNION ALL SELECT 'accounts_payable:' || to_jsonb(r)::text AS row_data FROM public.accounts_payable r
 UNION ALL SELECT 'accounts_receivable:' || to_jsonb(r)::text AS row_data FROM public.accounts_receivable r
) AS fixture_rows;
SQL
}
constraint_count() { probe -c "SELECT count(*) FROM pg_constraint WHERE conname LIKE 'core55_%'"; }
index_count() { probe -c "SELECT count(*) FROM pg_indexes WHERE schemaname='public' AND indexname LIKE 'core55_%'"; }
dirty="$(fingerprint)"
[[ "$dirty" =~ ^[0-9a-f]{32}$ ]]
log="$(mktemp)"
if probe < backend/migrations/0055_business_tenant_roots.up.sql > "$log" 2>&1; then
  echo 'v55 accepted historical orphan' >&2
  exit 1
fi
grep -F 'core55_accounts_receivable_tenant_fk' "$log"
[[ "$(fingerprint)" == "$dirty" && "$(constraint_count)" == 0 && "$(index_count)" == 0 && "$(version)" == '54:false' ]]
# Remove only the known synthetic orphan, never repair real data.
[[ "$(probe -c "DELETE FROM public.accounts_receivable WHERE id='55000000-0000-4000-8000-000000009999' AND tenant_id='55000000-0000-4000-8000-000000000999' RETURNING id")" == '55000000-0000-4000-8000-000000009999' ]]
clean="$(fingerprint)"
verify_constraints() {
  [[ "$(constraint_count)" == 9 && "$(index_count)" == 4 ]]
  [[ "$(probe -c "SELECT count(*) FROM pg_constraint WHERE conname LIKE 'core55_%' AND contype='f' AND convalidated AND confdeltype='r' AND confrelid='public.companies'::regclass")" == 9 ]]
  probe <<'SQL'
DO $verify$
DECLARE hit text;
BEGIN
  BEGIN
    INSERT INTO public.customers(id,tenant_id,name) VALUES ('55000000-0000-4000-8000-000000000200','55000000-0000-4000-8000-000000000999','CI customer');
    RAISE EXCEPTION 'orphan insert accepted: customers';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_customers_tenant_fk' THEN RAISE EXCEPTION 'wrong insert constraint: %',hit; END IF;
  END;
  BEGIN
    UPDATE public.customers SET tenant_id='55000000-0000-4000-8000-000000000999' WHERE id='55000000-0000-4000-8000-000000000101';
    RAISE EXCEPTION 'orphan update accepted: customers';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_customers_tenant_fk' THEN RAISE EXCEPTION 'wrong update constraint: %',hit; END IF;
  END;
  BEGIN
    DELETE FROM public.companies WHERE id='55000000-0000-4000-8000-000000000001';
    RAISE EXCEPTION 'company deletion accepted: customers';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_customers_tenant_fk' THEN RAISE EXCEPTION 'wrong deletion constraint: %',hit; END IF;
  END;
  BEGIN
    INSERT INTO public.categories(id,tenant_id,name) VALUES ('55000000-0000-4000-8000-000000000201','55000000-0000-4000-8000-000000000999','CI category');
    RAISE EXCEPTION 'orphan insert accepted: categories';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_categories_tenant_fk' THEN RAISE EXCEPTION 'wrong insert constraint: %',hit; END IF;
  END;
  BEGIN
    UPDATE public.categories SET tenant_id='55000000-0000-4000-8000-000000000999' WHERE id='55000000-0000-4000-8000-000000000102';
    RAISE EXCEPTION 'orphan update accepted: categories';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_categories_tenant_fk' THEN RAISE EXCEPTION 'wrong update constraint: %',hit; END IF;
  END;
  BEGIN
    DELETE FROM public.companies WHERE id='55000000-0000-4000-8000-000000000002';
    RAISE EXCEPTION 'company deletion accepted: categories';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_categories_tenant_fk' THEN RAISE EXCEPTION 'wrong deletion constraint: %',hit; END IF;
  END;
  BEGIN
    INSERT INTO public.products(id,tenant_id,sku,name,unit,price_cash) VALUES ('55000000-0000-4000-8000-000000000202','55000000-0000-4000-8000-000000000999','CI55-PRODUCT','CI product','UN',1);
    RAISE EXCEPTION 'orphan insert accepted: products';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_products_tenant_fk' THEN RAISE EXCEPTION 'wrong insert constraint: %',hit; END IF;
  END;
  BEGIN
    UPDATE public.products SET tenant_id='55000000-0000-4000-8000-000000000999' WHERE id='55000000-0000-4000-8000-000000000103';
    RAISE EXCEPTION 'orphan update accepted: products';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_products_tenant_fk' THEN RAISE EXCEPTION 'wrong update constraint: %',hit; END IF;
  END;
  BEGIN
    DELETE FROM public.companies WHERE id='55000000-0000-4000-8000-000000000003';
    RAISE EXCEPTION 'company deletion accepted: products';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_products_tenant_fk' THEN RAISE EXCEPTION 'wrong deletion constraint: %',hit; END IF;
  END;
  BEGIN
    INSERT INTO public.cash_registers(id,tenant_id,name) VALUES ('55000000-0000-4000-8000-000000000203','55000000-0000-4000-8000-000000000999','CI register');
    RAISE EXCEPTION 'orphan insert accepted: cash_registers';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_cash_registers_tenant_fk' THEN RAISE EXCEPTION 'wrong insert constraint: %',hit; END IF;
  END;
  BEGIN
    UPDATE public.cash_registers SET tenant_id='55000000-0000-4000-8000-000000000999' WHERE id='55000000-0000-4000-8000-000000000104';
    RAISE EXCEPTION 'orphan update accepted: cash_registers';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_cash_registers_tenant_fk' THEN RAISE EXCEPTION 'wrong update constraint: %',hit; END IF;
  END;
  BEGIN
    DELETE FROM public.companies WHERE id='55000000-0000-4000-8000-000000000004';
    RAISE EXCEPTION 'company deletion accepted: cash_registers';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_cash_registers_tenant_fk' THEN RAISE EXCEPTION 'wrong deletion constraint: %',hit; END IF;
  END;
  BEGIN
    INSERT INTO public.ledger_entries(id,tenant_id,entry_type,amount_net) VALUES ('55000000-0000-4000-8000-000000000204','55000000-0000-4000-8000-000000000999','expense',1);
    RAISE EXCEPTION 'orphan insert accepted: ledger_entries';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_ledger_entries_tenant_fk' THEN RAISE EXCEPTION 'wrong insert constraint: %',hit; END IF;
  END;
  BEGIN
    UPDATE public.ledger_entries SET tenant_id='55000000-0000-4000-8000-000000000999' WHERE id='55000000-0000-4000-8000-000000000105';
    RAISE EXCEPTION 'orphan update accepted: ledger_entries';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_ledger_entries_tenant_fk' THEN RAISE EXCEPTION 'wrong update constraint: %',hit; END IF;
  END;
  BEGIN
    DELETE FROM public.companies WHERE id='55000000-0000-4000-8000-000000000005';
    RAISE EXCEPTION 'company deletion accepted: ledger_entries';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_ledger_entries_tenant_fk' THEN RAISE EXCEPTION 'wrong deletion constraint: %',hit; END IF;
  END;
  BEGIN
    INSERT INTO public.expenses(id,tenant_id,description,amount,occurred_at) VALUES ('55000000-0000-4000-8000-000000000205','55000000-0000-4000-8000-000000000999','CI expense',1,now());
    RAISE EXCEPTION 'orphan insert accepted: expenses';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_expenses_tenant_fk' THEN RAISE EXCEPTION 'wrong insert constraint: %',hit; END IF;
  END;
  BEGIN
    UPDATE public.expenses SET tenant_id='55000000-0000-4000-8000-000000000999' WHERE id='55000000-0000-4000-8000-000000000106';
    RAISE EXCEPTION 'orphan update accepted: expenses';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_expenses_tenant_fk' THEN RAISE EXCEPTION 'wrong update constraint: %',hit; END IF;
  END;
  BEGIN
    DELETE FROM public.companies WHERE id='55000000-0000-4000-8000-000000000006';
    RAISE EXCEPTION 'company deletion accepted: expenses';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_expenses_tenant_fk' THEN RAISE EXCEPTION 'wrong deletion constraint: %',hit; END IF;
  END;
  BEGIN
    INSERT INTO public.revenues(id,tenant_id,description,amount,occurred_at) VALUES ('55000000-0000-4000-8000-000000000206','55000000-0000-4000-8000-000000000999','CI revenue',1,now());
    RAISE EXCEPTION 'orphan insert accepted: revenues';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_revenues_tenant_fk' THEN RAISE EXCEPTION 'wrong insert constraint: %',hit; END IF;
  END;
  BEGIN
    UPDATE public.revenues SET tenant_id='55000000-0000-4000-8000-000000000999' WHERE id='55000000-0000-4000-8000-000000000107';
    RAISE EXCEPTION 'orphan update accepted: revenues';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_revenues_tenant_fk' THEN RAISE EXCEPTION 'wrong update constraint: %',hit; END IF;
  END;
  BEGIN
    DELETE FROM public.companies WHERE id='55000000-0000-4000-8000-000000000007';
    RAISE EXCEPTION 'company deletion accepted: revenues';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_revenues_tenant_fk' THEN RAISE EXCEPTION 'wrong deletion constraint: %',hit; END IF;
  END;
  BEGIN
    INSERT INTO public.accounts_payable(id,tenant_id,description,amount,due_date) VALUES ('55000000-0000-4000-8000-000000000207','55000000-0000-4000-8000-000000000999','CI payable',1,current_date);
    RAISE EXCEPTION 'orphan insert accepted: accounts_payable';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_accounts_payable_tenant_fk' THEN RAISE EXCEPTION 'wrong insert constraint: %',hit; END IF;
  END;
  BEGIN
    UPDATE public.accounts_payable SET tenant_id='55000000-0000-4000-8000-000000000999' WHERE id='55000000-0000-4000-8000-000000000108';
    RAISE EXCEPTION 'orphan update accepted: accounts_payable';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_accounts_payable_tenant_fk' THEN RAISE EXCEPTION 'wrong update constraint: %',hit; END IF;
  END;
  BEGIN
    DELETE FROM public.companies WHERE id='55000000-0000-4000-8000-000000000008';
    RAISE EXCEPTION 'company deletion accepted: accounts_payable';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_accounts_payable_tenant_fk' THEN RAISE EXCEPTION 'wrong deletion constraint: %',hit; END IF;
  END;
  BEGIN
    INSERT INTO public.accounts_receivable(id,tenant_id,description,amount,due_date) VALUES ('55000000-0000-4000-8000-000000000208','55000000-0000-4000-8000-000000000999','CI receivable',1,current_date);
    RAISE EXCEPTION 'orphan insert accepted: accounts_receivable';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_accounts_receivable_tenant_fk' THEN RAISE EXCEPTION 'wrong insert constraint: %',hit; END IF;
  END;
  BEGIN
    UPDATE public.accounts_receivable SET tenant_id='55000000-0000-4000-8000-000000000999' WHERE id='55000000-0000-4000-8000-000000000109';
    RAISE EXCEPTION 'orphan update accepted: accounts_receivable';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_accounts_receivable_tenant_fk' THEN RAISE EXCEPTION 'wrong update constraint: %',hit; END IF;
  END;
  BEGIN
    DELETE FROM public.companies WHERE id='55000000-0000-4000-8000-000000000009';
    RAISE EXCEPTION 'company deletion accepted: accounts_receivable';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core55_accounts_receivable_tenant_fk' THEN RAISE EXCEPTION 'wrong deletion constraint: %',hit; END IF;
  END;
END $verify$;
SQL
}
migrate_db up 1
[[ "$(version)" == '55:false' && "$(fingerprint)" == "$clean" ]]
verify_constraints
[[ "$(fingerprint)" == "$clean" ]]
migrate_db down 1
[[ "$(version)" == '54:false' && "$(constraint_count)" == 0 && "$(index_count)" == 0 && "$(fingerprint)" == "$clean" ]]
migrate_db up 1
[[ "$(version)" == '55:false' && "$(fingerprint)" == "$clean" ]]
verify_constraints
[[ "$(fingerprint)" == "$clean" ]]
echo 'PASS: v55 refusal atomic; nine validated roots reject orphan insert/update and parent deletion; rollback/reapply preserves data'
