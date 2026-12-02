#!/usr/bin/env bash
set -euo pipefail
[[ "$GITHUB_ACTIONS" == true && "$RUNNER_ENVIRONMENT" == github-hosted ]]
db=sistemaemgo_core56_ci
admin() { docker compose exec -T db psql -X -qAt -U sistemaemgo -d postgres -v ON_ERROR_STOP=1 "$@"; }
probe() { docker compose exec -T db psql -X -qAt -U sistemaemgo -d "$db" -v ON_ERROR_STOP=1 "$@"; }
migrate_db() {
  docker run --rm --network host -v "$PWD/backend/migrations:/migrations:ro" migrate/migrate:v4.17.1 \
    -path=/migrations -database="postgres://sistemaemgo:sistemaemgo@127.0.0.1:5433/$db?sslmode=disable" "$@"
}
version() { probe -c "SELECT version || ':' || dirty FROM schema_migrations"; }
[[ "$(admin -c "SELECT count(*) FROM pg_database WHERE datname='$db'")" == 0 ]]
admin -c "CREATE DATABASE $db OWNER sistemaemgo;"
trap 'admin -c "DROP DATABASE sistemaemgo_core56_ci WITH (FORCE);"' EXIT
migrate_db goto 55
[[ "$(version)" == '55:false' ]]
probe <<'SQL'
BEGIN;
INSERT INTO companies(id,legal_name,trade_name,cnpj) VALUES ('56000000-0000-4000-8000-000000000001','CI A','CI A','00000000005601'),('56000000-0000-4000-8000-000000000002','CI B','CI B','00000000005602');
INSERT INTO users(id,email,name,password_hash) VALUES
 ('56000000-0000-4000-8000-000000000003','required56@example.invalid','Required','fixture-only'),
 ('56000000-0000-4000-8000-000000000004','optional56@example.invalid','Optional','fixture-only'),
 ('56000000-0000-4000-8000-000000000005','foreign56@example.invalid','Foreign','fixture-only');
INSERT INTO user_tenants(user_id,tenant_id,active) VALUES ('56000000-0000-4000-8000-000000000003','56000000-0000-4000-8000-000000000001',true),('56000000-0000-4000-8000-000000000004','56000000-0000-4000-8000-000000000001',true),('56000000-0000-4000-8000-000000000005','56000000-0000-4000-8000-000000000002',true);
INSERT INTO cash_registers(id,tenant_id,name) VALUES ('56000000-0000-4000-8000-000000000006','56000000-0000-4000-8000-000000000001','CI56 register');
INSERT INTO products(id,tenant_id,sku,name,unit,price_cash) VALUES ('56000000-0000-4000-8000-000000000007','56000000-0000-4000-8000-000000000001','CI56-P','CI56 product','UN',10);
INSERT INTO cash_sessions(id,tenant_id,cash_register_id,opened_by_user_id,closed_by_user_id,status) VALUES ('56000000-0000-4000-8000-000000000008','56000000-0000-4000-8000-000000000001','56000000-0000-4000-8000-000000000006','56000000-0000-4000-8000-000000000003','56000000-0000-4000-8000-000000000004','closed');
INSERT INTO sales(id,tenant_id,cash_session_id,subtotal,total,created_by_user_id) VALUES ('56000000-0000-4000-8000-000000000009','56000000-0000-4000-8000-000000000001','56000000-0000-4000-8000-000000000008',10,10,'56000000-0000-4000-8000-000000000003');
INSERT INTO inventory_movements(id,tenant_id,product_id,movement_type,delta,qty_before,qty_after,actor_user_id) VALUES ('56000000-0000-4000-8000-000000000010','56000000-0000-4000-8000-000000000001','56000000-0000-4000-8000-000000000007','adjustment',1,0,1,'56000000-0000-4000-8000-000000000004');
INSERT INTO ledger_entries(id,tenant_id,entry_type,sale_id,amount_net,created_by_user_id) VALUES ('56000000-0000-4000-8000-000000000011','56000000-0000-4000-8000-000000000001','sale','56000000-0000-4000-8000-000000000009',10,'56000000-0000-4000-8000-000000000004');
INSERT INTO expenses(id,tenant_id,description,amount,occurred_at,created_by_user_id) VALUES ('56000000-0000-4000-8000-000000000012','56000000-0000-4000-8000-000000000001','CI56 expense',1,now(),'56000000-0000-4000-8000-000000000004');
INSERT INTO revenues(id,tenant_id,description,amount,occurred_at,created_by_user_id) VALUES ('56000000-0000-4000-8000-000000000013','56000000-0000-4000-8000-000000000001','CI56 revenue',1,now(),'56000000-0000-4000-8000-000000000004');
INSERT INTO invoices(id,tenant_id,company_id,sale_id,created_by_user_id) VALUES ('56000000-0000-4000-8000-000000000014','56000000-0000-4000-8000-000000000001','56000000-0000-4000-8000-000000000001','56000000-0000-4000-8000-000000000009','56000000-0000-4000-8000-000000000004');
INSERT INTO cash_movements(id,tenant_id,cash_session_id,movement_type,amount,created_by_user_id) VALUES ('56000000-0000-4000-8000-000000000015','56000000-0000-4000-8000-000000000001','56000000-0000-4000-8000-000000000008','supply',1,'56000000-0000-4000-8000-000000000004');
INSERT INTO data_subject_requests(id,tenant_id,subject_type,request_type,created_by_user_id) VALUES ('56000000-0000-4000-8000-000000000016','56000000-0000-4000-8000-000000000001','customer','export','56000000-0000-4000-8000-000000000004');
-- Auth/audit is not a business authorship relation.
INSERT INTO audit_logs(tenant_id,actor_user_id,action,entity_type) VALUES ('56000000-0000-4000-8000-000000000001','56000000-0000-4000-8000-000000000005','ci.foreign','fixture'),(NULL,'56000000-0000-4000-8000-000000000005','ci.global','fixture');
UPDATE data_subject_requests SET created_by_user_id='56000000-0000-4000-8000-000000000005' WHERE id='56000000-0000-4000-8000-000000000016';
COMMIT;
SQL
fingerprint() {
  probe <<'SQL'
SELECT md5(string_agg(row_data,E'\n' ORDER BY row_data)) FROM (
 SELECT 'companies:' || to_jsonb(r)::text AS row_data FROM public.companies r
 UNION ALL SELECT 'users:' || to_jsonb(r)::text AS row_data FROM public.users r
 UNION ALL SELECT 'user_tenants:' || to_jsonb(r)::text AS row_data FROM public.user_tenants r
 UNION ALL SELECT 'inventory_movements:' || to_jsonb(r)::text AS row_data FROM public.inventory_movements r
 UNION ALL SELECT 'cash_sessions:' || to_jsonb(r)::text AS row_data FROM public.cash_sessions r
 UNION ALL SELECT 'sales:' || to_jsonb(r)::text AS row_data FROM public.sales r
 UNION ALL SELECT 'ledger_entries:' || to_jsonb(r)::text AS row_data FROM public.ledger_entries r
 UNION ALL SELECT 'expenses:' || to_jsonb(r)::text AS row_data FROM public.expenses r
 UNION ALL SELECT 'revenues:' || to_jsonb(r)::text AS row_data FROM public.revenues r
 UNION ALL SELECT 'invoices:' || to_jsonb(r)::text AS row_data FROM public.invoices r
 UNION ALL SELECT 'cash_movements:' || to_jsonb(r)::text AS row_data FROM public.cash_movements r
 UNION ALL SELECT 'data_subject_requests:' || to_jsonb(r)::text AS row_data FROM public.data_subject_requests r
 UNION ALL SELECT 'cash_registers:' || to_jsonb(r)::text AS row_data FROM public.cash_registers r
 UNION ALL SELECT 'products:' || to_jsonb(r)::text AS row_data FROM public.products r
 UNION ALL SELECT 'audit_logs:' || to_jsonb(r)::text AS row_data FROM public.audit_logs r
) AS fixture_rows;
SQL
}
constraints() { probe -c "SELECT count(*) FROM pg_constraint WHERE conname LIKE 'core56_%'"; }
indexes() { probe -c "SELECT count(*) FROM pg_indexes WHERE schemaname='public' AND indexname LIKE 'core56_%'"; }
dirty="$(fingerprint)"
[[ "$dirty" =~ ^[0-9a-f]{32}$ ]]
log="$(mktemp)"
if probe < backend/migrations/0056_business_actor_memberships.up.sql > "$log" 2>&1; then
  echo 'v56 accepted historical foreign actor' >&2
  exit 1
fi
grep -F 'core56_data_subject_requests_created_by_user_id_fk' "$log"
[[ "$(fingerprint)" == "$dirty" && "$(constraints)" == 0 && "$(indexes)" == 0 && "$(version)" == '55:false' ]]
# Correct only the deliberately modified disposable fixture.
probe -c "UPDATE data_subject_requests SET created_by_user_id='56000000-0000-4000-8000-000000000004' WHERE id='56000000-0000-4000-8000-000000000016' AND created_by_user_id='56000000-0000-4000-8000-000000000005'"
clean="$(fingerprint)"
verify() {
  [[ "$(constraints)" == 10 && "$(indexes)" == 10 ]]
  [[ "$(probe -c "SELECT count(*) FROM pg_constraint WHERE conname LIKE 'core56_%' AND contype='f' AND convalidated AND confrelid='public.user_tenants'::regclass AND confdeltype='r'")" == 2 ]]
  [[ "$(probe -c "SELECT count(*) FROM pg_constraint WHERE conname LIKE 'core56_%' AND contype='f' AND convalidated AND confrelid='public.user_tenants'::regclass AND confdeltype='n'")" == 8 ]]
  probe <<'SQL'
BEGIN;
DO $verify$
DECLARE hit text;
BEGIN
  BEGIN
    UPDATE public.inventory_movements SET actor_user_id='56000000-0000-4000-8000-000000000005' WHERE id='56000000-0000-4000-8000-000000000010';
    RAISE EXCEPTION 'foreign membership accepted: inventory_movements.actor_user_id';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core56_inventory_movements_actor_user_id_fk' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.cash_sessions SET opened_by_user_id='56000000-0000-4000-8000-000000000005' WHERE id='56000000-0000-4000-8000-000000000008';
    RAISE EXCEPTION 'foreign membership accepted: cash_sessions.opened_by_user_id';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core56_cash_sessions_opened_by_user_id_fk' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.cash_sessions SET closed_by_user_id='56000000-0000-4000-8000-000000000005' WHERE id='56000000-0000-4000-8000-000000000008';
    RAISE EXCEPTION 'foreign membership accepted: cash_sessions.closed_by_user_id';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core56_cash_sessions_closed_by_user_id_fk' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.sales SET created_by_user_id='56000000-0000-4000-8000-000000000005' WHERE id='56000000-0000-4000-8000-000000000009';
    RAISE EXCEPTION 'foreign membership accepted: sales.created_by_user_id';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core56_sales_created_by_user_id_fk' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.ledger_entries SET created_by_user_id='56000000-0000-4000-8000-000000000005' WHERE id='56000000-0000-4000-8000-000000000011';
    RAISE EXCEPTION 'foreign membership accepted: ledger_entries.created_by_user_id';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core56_ledger_entries_created_by_user_id_fk' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.expenses SET created_by_user_id='56000000-0000-4000-8000-000000000005' WHERE id='56000000-0000-4000-8000-000000000012';
    RAISE EXCEPTION 'foreign membership accepted: expenses.created_by_user_id';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core56_expenses_created_by_user_id_fk' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.revenues SET created_by_user_id='56000000-0000-4000-8000-000000000005' WHERE id='56000000-0000-4000-8000-000000000013';
    RAISE EXCEPTION 'foreign membership accepted: revenues.created_by_user_id';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core56_revenues_created_by_user_id_fk' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.invoices SET created_by_user_id='56000000-0000-4000-8000-000000000005' WHERE id='56000000-0000-4000-8000-000000000014';
    RAISE EXCEPTION 'foreign membership accepted: invoices.created_by_user_id';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core56_invoices_created_by_user_id_fk' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.cash_movements SET created_by_user_id='56000000-0000-4000-8000-000000000005' WHERE id='56000000-0000-4000-8000-000000000015';
    RAISE EXCEPTION 'foreign membership accepted: cash_movements.created_by_user_id';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core56_cash_movements_created_by_user_id_fk' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.data_subject_requests SET created_by_user_id='56000000-0000-4000-8000-000000000005' WHERE id='56000000-0000-4000-8000-000000000016';
    RAISE EXCEPTION 'foreign membership accepted: data_subject_requests.created_by_user_id';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit <> 'core56_data_subject_requests_created_by_user_id_fk' THEN RAISE; END IF;
  END;
  -- Inactivation retains attribution; membership identity is independent of access.
  UPDATE user_tenants SET active=false WHERE tenant_id='56000000-0000-4000-8000-000000000001';
  IF NOT EXISTS (SELECT 1 FROM public.inventory_movements WHERE id='56000000-0000-4000-8000-000000000010' AND tenant_id='56000000-0000-4000-8000-000000000001' AND actor_user_id='56000000-0000-4000-8000-000000000004') THEN RAISE EXCEPTION 'inactivation lost attribution: inventory_movements.actor_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.cash_sessions WHERE id='56000000-0000-4000-8000-000000000008' AND tenant_id='56000000-0000-4000-8000-000000000001' AND opened_by_user_id='56000000-0000-4000-8000-000000000003') THEN RAISE EXCEPTION 'inactivation lost attribution: cash_sessions.opened_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.cash_sessions WHERE id='56000000-0000-4000-8000-000000000008' AND tenant_id='56000000-0000-4000-8000-000000000001' AND closed_by_user_id='56000000-0000-4000-8000-000000000004') THEN RAISE EXCEPTION 'inactivation lost attribution: cash_sessions.closed_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.sales WHERE id='56000000-0000-4000-8000-000000000009' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id='56000000-0000-4000-8000-000000000003') THEN RAISE EXCEPTION 'inactivation lost attribution: sales.created_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.ledger_entries WHERE id='56000000-0000-4000-8000-000000000011' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id='56000000-0000-4000-8000-000000000004') THEN RAISE EXCEPTION 'inactivation lost attribution: ledger_entries.created_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.expenses WHERE id='56000000-0000-4000-8000-000000000012' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id='56000000-0000-4000-8000-000000000004') THEN RAISE EXCEPTION 'inactivation lost attribution: expenses.created_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.revenues WHERE id='56000000-0000-4000-8000-000000000013' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id='56000000-0000-4000-8000-000000000004') THEN RAISE EXCEPTION 'inactivation lost attribution: revenues.created_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.invoices WHERE id='56000000-0000-4000-8000-000000000014' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id='56000000-0000-4000-8000-000000000004') THEN RAISE EXCEPTION 'inactivation lost attribution: invoices.created_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.cash_movements WHERE id='56000000-0000-4000-8000-000000000015' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id='56000000-0000-4000-8000-000000000004') THEN RAISE EXCEPTION 'inactivation lost attribution: cash_movements.created_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.data_subject_requests WHERE id='56000000-0000-4000-8000-000000000016' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id='56000000-0000-4000-8000-000000000004') THEN RAISE EXCEPTION 'inactivation lost attribution: data_subject_requests.created_by_user_id'; END IF;
  BEGIN
    DELETE FROM user_tenants WHERE tenant_id='56000000-0000-4000-8000-000000000001' AND user_id='56000000-0000-4000-8000-000000000003';
    RAISE EXCEPTION 'required actor membership deletion accepted';
  EXCEPTION WHEN foreign_key_violation THEN
    GET STACKED DIAGNOSTICS hit = CONSTRAINT_NAME;
    IF hit NOT IN ('core56_cash_sessions_opened_by_user_id_fk','core56_sales_created_by_user_id_fk') THEN RAISE; END IF;
  END;
  DELETE FROM user_tenants WHERE tenant_id='56000000-0000-4000-8000-000000000001' AND user_id='56000000-0000-4000-8000-000000000004';
  IF NOT EXISTS (SELECT 1 FROM public.inventory_movements WHERE id='56000000-0000-4000-8000-000000000010' AND tenant_id='56000000-0000-4000-8000-000000000001' AND actor_user_id IS NULL) THEN RAISE EXCEPTION 'history changed: inventory_movements.actor_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.cash_sessions WHERE id='56000000-0000-4000-8000-000000000008' AND tenant_id='56000000-0000-4000-8000-000000000001' AND opened_by_user_id = '56000000-0000-4000-8000-000000000003') THEN RAISE EXCEPTION 'history changed: cash_sessions.opened_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.cash_sessions WHERE id='56000000-0000-4000-8000-000000000008' AND tenant_id='56000000-0000-4000-8000-000000000001' AND closed_by_user_id IS NULL) THEN RAISE EXCEPTION 'history changed: cash_sessions.closed_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.sales WHERE id='56000000-0000-4000-8000-000000000009' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id = '56000000-0000-4000-8000-000000000003') THEN RAISE EXCEPTION 'history changed: sales.created_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.ledger_entries WHERE id='56000000-0000-4000-8000-000000000011' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id IS NULL) THEN RAISE EXCEPTION 'history changed: ledger_entries.created_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.expenses WHERE id='56000000-0000-4000-8000-000000000012' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id IS NULL) THEN RAISE EXCEPTION 'history changed: expenses.created_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.revenues WHERE id='56000000-0000-4000-8000-000000000013' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id IS NULL) THEN RAISE EXCEPTION 'history changed: revenues.created_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.invoices WHERE id='56000000-0000-4000-8000-000000000014' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id IS NULL) THEN RAISE EXCEPTION 'history changed: invoices.created_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.cash_movements WHERE id='56000000-0000-4000-8000-000000000015' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id IS NULL) THEN RAISE EXCEPTION 'history changed: cash_movements.created_by_user_id'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.data_subject_requests WHERE id='56000000-0000-4000-8000-000000000016' AND tenant_id='56000000-0000-4000-8000-000000000001' AND created_by_user_id IS NULL) THEN RAISE EXCEPTION 'history changed: data_subject_requests.created_by_user_id'; END IF;
  IF (SELECT count(*) FROM audit_logs WHERE actor_user_id='56000000-0000-4000-8000-000000000005' AND action IN ('ci.foreign','ci.global')) <> 2 THEN
    RAISE EXCEPTION 'audit exception lost';
  END IF;
END $verify$;
ROLLBACK;
SQL
}
migrate_db up 1
[[ "$(version)" == '56:false' && "$(fingerprint)" == "$clean" ]]
verify
[[ "$(fingerprint)" == "$clean" ]]
migrate_db down 1
[[ "$(version)" == '55:false' && "$(constraints)" == 0 && "$(indexes)" == 0 && "$(fingerprint)" == "$clean" ]]
migrate_db up 1
[[ "$(version)" == '56:false' && "$(fingerprint)" == "$clean" ]]
verify
[[ "$(fingerprint)" == "$clean" ]]
echo 'PASS: v56 ten actor relationships, inactivation, nullable unlink, required refusal, audit exception and atomic rollback/reapply'
