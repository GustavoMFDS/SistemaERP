#!/usr/bin/env bash
# Hosted CI only; never use a pilot or production connection.
set -euo pipefail
[[ "$GITHUB_ACTIONS" == true && "$RUNNER_ENVIRONMENT" == github-hosted ]]
db=sistemaemgo_relational54_probe_ci
admin() { docker compose exec -T db psql -X -qAt -U sistemaemgo -d postgres -v ON_ERROR_STOP=1 "$@"; }
probe() { docker compose exec -T db psql -X -qAt -U sistemaemgo -d "$db" -v ON_ERROR_STOP=1 "$@"; }
[[ "$(admin -c "SELECT count(*) FROM pg_database WHERE datname='$db'")" == 0 ]]
admin -c "CREATE DATABASE $db OWNER sistemaemgo;"
trap 'admin -c "DROP DATABASE sistemaemgo_relational54_probe_ci WITH (FORCE);"' EXIT
docker run --rm --network host -v "$PWD/backend/migrations:/migrations:ro" migrate/migrate:v4.17.1 \
  -path=/migrations -database="postgres://sistemaemgo:sistemaemgo@127.0.0.1:5433/$db?sslmode=disable" goto 54
[[ "$(probe -c "SELECT version || ':' || dirty FROM schema_migrations")" == '54:false' ]]
preflight() { probe < scripts/tenant-relational-preflight-v54.sql; }
baseline="$(preflight)"
[[ "$(printf '%s\n' "$baseline" | wc -l)" -eq 21 ]]
[[ "$(printf '%s\n' "$baseline" | sort -u | wc -l)" -eq 21 ]]
if printf '%s\n' "$baseline" | grep -Ev '^(root|actor)\.[a-z_.]+\|0$'; then
  echo 'Unexpected clean v54 baseline' >&2
  exit 1
fi
# All fixtures belong to this newly created database. Never bypass constraints.
probe <<'SQL'
BEGIN;
INSERT INTO companies(id,legal_name,trade_name,cnpj) VALUES
 ('55000000-0000-4000-8000-000000000001','CI A','CI A','00000000005451'),
 ('55000000-0000-4000-8000-000000000002','CI B','CI B','00000000005452');
INSERT INTO users(id,email,name,password_hash) VALUES
 ('55000000-0000-4000-8000-000000000003','preflight54@example.invalid','CI historical actor','fixture-only');
INSERT INTO user_tenants(user_id,tenant_id,active) VALUES
 ('55000000-0000-4000-8000-000000000003','55000000-0000-4000-8000-000000000001',false);
INSERT INTO categories(tenant_id,name) VALUES
 ('55000000-0000-4000-8000-000000000099','CI orphan root'),
 ('55000000-0000-4000-8000-000000000001','CI valid root');
INSERT INTO expenses(tenant_id,description,amount,occurred_at,created_by_user_id) VALUES
 ('55000000-0000-4000-8000-000000000002','CI foreign actor',1,now(),'55000000-0000-4000-8000-000000000003'),
 ('55000000-0000-4000-8000-000000000001','CI inactive historical member',1,now(),'55000000-0000-4000-8000-000000000003'),
 ('55000000-0000-4000-8000-000000000001','CI actorless expense',1,now(),NULL);
INSERT INTO audit_logs(tenant_id,actor_user_id,action,entity_type) VALUES
 ('55000000-0000-4000-8000-000000000002','55000000-0000-4000-8000-000000000003','ci.foreign','fixture'),
 ('55000000-0000-4000-8000-000000000001','55000000-0000-4000-8000-000000000003','ci.inactive','fixture'),
 (NULL,'55000000-0000-4000-8000-000000000003','ci.global','fixture'),
 ('55000000-0000-4000-8000-000000000001',NULL,'ci.actorless','fixture');
COMMIT;
SQL
# Compare all rows in the six affected tables before and after the read-only probe.
# Hashes are compared locally in hosted CI, not printed or retained.
fingerprint() {
  probe <<'SQL'
SELECT md5(string_agg(row_data, E'\n' ORDER BY row_data)) FROM (
 SELECT 'companies:' || to_jsonb(r)::text AS row_data FROM public.companies r
 UNION ALL SELECT 'users:' || to_jsonb(r)::text FROM public.users r
 UNION ALL SELECT 'user_tenants:' || to_jsonb(r)::text FROM public.user_tenants r
 UNION ALL SELECT 'categories:' || to_jsonb(r)::text FROM public.categories r
 UNION ALL SELECT 'expenses:' || to_jsonb(r)::text FROM public.expenses r
 UNION ALL SELECT 'audit_logs:' || to_jsonb(r)::text FROM public.audit_logs r
) AS fixture_rows;
SQL
}
before="$(fingerprint)"
[[ "$before" =~ ^[0-9a-f]{32}$ ]]
expected="$(printf '%s\n' "$baseline" | sed -E \
  -e 's/^root\.categories\|0$/root.categories|1/' \
  -e 's/^actor\.expenses\.created_by_user_id\|0$/actor.expenses.created_by_user_id|1/' \
  -e 's/^actor\.audit_logs\.actor_user_id\|0$/actor.audit_logs.actor_user_id|1/')"
[[ "$(printf '%s\n' "$expected" | grep -Fc '|1')" -eq 3 ]]
actual="$(preflight)"
[[ "$actual" == "$expected" ]]
[[ "$(fingerprint)" == "$before" ]]
[[ "$(preflight)" == "$expected" ]]
[[ "$(fingerprint)" == "$before" ]]
printf '%s\n' "$actual"
echo 'PASS: v54 preflight detects three synthetic findings, excludes valid controls, preserves fixture fingerprints on repeated reads'
