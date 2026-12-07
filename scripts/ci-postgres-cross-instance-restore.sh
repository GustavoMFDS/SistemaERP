#!/usr/bin/env bash
set -euo pipefail

# CI-only: prove PostgreSQL backup recovers in an entirely independent
# server, not only a second database of the existing server.
# Only a container created by this run may be removed.
if [[ "$CI" != "true" || "$GITHUB_ACTIONS" != "true" ||
      "$RUNNER_ENVIRONMENT" != "github-hosted" ]]; then
  echo "Restricted to a disposable GitHub-hosted CI runner." >&2
  exit 2
fi

template_db=sistemaemgo
source_db=sistemaemgo_representative_ci
source_user=sistemaemgo
printf -v restore_container 'esterium_cross_restore_%s_%s' "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT"
if docker container inspect "$restore_container" >/dev/null 2>&1; then
  echo "Refusing: an identically named container already exists." >&2
  exit 2
fi

source_psql() {
  docker compose exec -T db psql -U "$source_user" -d "$source_db" -v ON_ERROR_STOP=1 -At -F '|' -c "$1"
}

if [[ "$(docker compose exec -T db psql -U "$source_user" -d postgres -v ON_ERROR_STOP=1 -Atc "SELECT count(*) FROM pg_database WHERE datname='$source_db';")" != 0 ]]; then
  echo "Representative source already exists; refusing to overwrite." >&2
  exit 2
fi
docker compose exec -T db psql -U "$source_user" -d postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE $source_db TEMPLATE $template_db OWNER $source_user;"
if [[ "$(source_psql 'SELECT current_database();')" != "$source_db" ]]; then
  echo "Refusing an unexpected source database." >&2
  exit 2
fi
# Work in a new clone of the CI seed; the normal integration database is untouched.
# No DROP, no production connection, no SEFAZ communication.
migration_query='SELECT version, dirty FROM schema_migrations LIMIT 1;'
source_version="$(source_psql "$migration_query")"
if [[ ! "$source_version" =~ ^[0-9]+\|f$ ]]; then
  echo "Missing or dirty source migration; refusing the restore test." >&2
  exit 1
fi
# Synthetic storage fixture, not a claim of API, fiscal or payment-provider acceptance.
docker compose exec -T db psql -U "$source_user" -d "$source_db" -v ON_ERROR_STOP=1 <<'SQL'
BEGIN;
DO $fixture$
DECLARE
  tenant uuid;
  actor uuid;
  register_id uuid;
  session_id uuid;
  v_product uuid;
  v_customer uuid;
  v_sale uuid;
  n integer;
  photo bytea := decode('/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAUDBAQEAwUEBAQFBQUGBwwIBwcHBw8LCwkMEQ8SEhEPERETFhwXExQaFRERGCEYGh0dHx8fExciJCIeJBweHx7/2wBDAQUFBQcGBw4ICA4eFBEUHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh7/wAARCAAIAAgDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAb/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFAEBAAAAAAAAAAAAAAAAAAAAB//EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAMAwEAAhEDEQA/AJ0Apil//9k=','base64');
  thumb bytea := decode('/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAUDBAQEAwUEBAQFBQUGBwwIBwcHBw8LCwkMEQ8SEhEPERETFhwXExQaFRERGCEYGh0dHx8fExciJCIeJBweHx7/2wBDAQUFBQcGBw4ICA4eFBEUHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh7/wAARCAAEAAQDASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAb/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFAEBAAAAAAAAAAAAAAAAAAAAB//EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAMAwEAAhEDEQA/AJ0Apil//9k=','base64');
BEGIN
  IF current_database() <> 'sistemaemgo_representative_ci' THEN RAISE EXCEPTION 'wrong fixture database'; END IF;
  SELECT c.id, u.id INTO STRICT tenant, actor FROM companies c JOIN user_tenants ut ON ut.tenant_id=c.id JOIN users u ON u.id=ut.user_id WHERE c.cnpj='12345678000195' AND u.email='admin@sistema.local' AND u.active AND ut.active;
  INSERT INTO cash_registers(tenant_id,name) VALUES (tenant,'RC1 backup fixture') RETURNING id INTO register_id;
  INSERT INTO cash_sessions(tenant_id,cash_register_id,opened_by_user_id,opening_amount) VALUES (tenant,register_id,actor,50) RETURNING id INTO session_id;
  FOR n IN 1..5 LOOP
    INSERT INTO products(tenant_id,sku,name,unit,cost_price,price_cash)
      VALUES (tenant,'RC1-BACKUP-'||n,'Synthetic backup product '||n,'UN',4,10) RETURNING id INTO v_product;
    INSERT INTO product_images(tenant_id,product_id,upload_key,content_sha256,image_data,thumb_data)
      VALUES (tenant,v_product,gen_random_uuid(),digest(photo,'sha256'),photo,thumb);
    INSERT INTO inventory_balances(tenant_id,product_id,qty_on_hand) VALUES (tenant,v_product,10);
    INSERT INTO inventory_movements(tenant_id,product_id,movement_type,delta,qty_before,qty_after,reason,actor_user_id)
      VALUES (tenant,v_product,'adjustment',10,0,10,'Synthetic RC1 opening stock',actor);
    IF n <= 3 THEN
      INSERT INTO customers(tenant_id,name) VALUES (tenant,'Synthetic RC1 customer '||n) RETURNING id INTO v_customer;
      INSERT INTO sales(tenant_id,cash_session_id,customer_id,subtotal,total,profit_estimated,created_by_user_id)
        VALUES (tenant,session_id,v_customer,10,10,6,actor) RETURNING id INTO v_sale;
      INSERT INTO sale_items(tenant_id,sale_id,product_id,qty,unit_price,subtotal,cost_unit)
        VALUES (tenant,v_sale,v_product,1,10,10,4);
      INSERT INTO payments(tenant_id,sale_id,method,amount,reconciliation_status,cash_received,cash_change)
        VALUES (tenant,v_sale,CASE WHEN n=2 THEN 'pix' ELSE 'cash' END,10,
                CASE WHEN n=2 THEN 'pending' ELSE 'not_applicable' END,
                CASE WHEN n=2 THEN NULL ELSE 10 END,CASE WHEN n=2 THEN NULL ELSE 0 END);
      INSERT INTO ledger_entries(tenant_id,entry_type,sale_id,cash_session_id,amount_gross,amount_net,profit_estimated,created_by_user_id)
        VALUES (tenant,'sale',v_sale,session_id,10,10,6,actor);
      UPDATE inventory_balances b SET qty_on_hand=9 WHERE b.product_id=v_product AND b.tenant_id=tenant;
      INSERT INTO inventory_movements(tenant_id,product_id,movement_type,delta,qty_before,qty_after,reason,reference_type,reference_id,actor_user_id)
        VALUES (tenant,v_product,'sale',-1,10,9,'Synthetic RC1 sale','sale',v_sale,actor);
    END IF;
  END LOOP;
  INSERT INTO product_variations(tenant_id,parent_product_id,variant_product_id,option_label)
    SELECT p.tenant_id,p.id,v.id,'Synthetic backup option' FROM products p JOIN products v ON p.tenant_id=v.tenant_id
    WHERE p.tenant_id=tenant AND p.sku='RC1-BACKUP-4' AND v.sku='RC1-BACKUP-5';
END
$fixture$;
COMMIT;
SQL
# Refuse vacuous success. All operational rows come from a new synthetic clone.
representative_query="SELECT
 (SELECT count(*) FROM customers WHERE name LIKE 'Synthetic RC1 customer %'),
 (SELECT count(*) FROM products WHERE sku LIKE 'RC1-BACKUP-%'),
 (SELECT count(*) FROM product_images i JOIN products p ON p.id=i.product_id WHERE p.sku LIKE 'RC1-BACKUP-%' AND i.content_sha256=digest(i.image_data,'sha256') AND i.image_data<>i.thumb_data),
 (SELECT count(*) FROM sales s JOIN customers c ON c.id=s.customer_id WHERE c.name LIKE 'Synthetic RC1 customer %'),
 (SELECT count(*) FROM sale_items i JOIN products p ON p.id=i.product_id WHERE p.sku LIKE 'RC1-BACKUP-%'),
 (SELECT count(DISTINCT p.method) FROM payments p JOIN sales s ON s.id=p.sale_id JOIN customers c ON c.id=s.customer_id WHERE c.name LIKE 'Synthetic RC1 customer %'),
 (SELECT count(*) FROM inventory_movements m JOIN products p ON p.id=m.product_id WHERE p.sku LIKE 'RC1-BACKUP-%'),
 (SELECT count(*) FROM sale_fiscal_intents f JOIN sales s ON s.id=f.sale_id JOIN customers c ON c.id=s.customer_id WHERE c.name LIKE 'Synthetic RC1 customer %'),
 (SELECT count(*) FROM invoices);"
# PL/pgSQL variable names must not shadow columns in fixture SQL.
source_representative="$(source_psql "$representative_query")"
[[ "$source_representative" == '3|5|5|3|3|2|8|3|0' ]] || { echo "Representative fixture coverage is incomplete." >&2; exit 1; }
count_query="SELECT
  (SELECT count(*) FROM companies),
  (SELECT count(*) FROM users),
  (SELECT count(*) FROM products),
  (SELECT count(*) FROM sales),
  (SELECT count(*) FROM audit_logs),
  (SELECT count(*) FROM fiscal_document_sequences),
  (SELECT count(*) FROM sale_fiscal_intents);"
source_counts="$(source_psql "$count_query")"

# Canonical order-independent hashes detect altered values even if all
# table row counts happen to match. Only synthetic CI data is inspected.
content_query="SELECT
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM companies t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM users t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM customers t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM products t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM product_images t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM product_variations t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM inventory_balances t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM inventory_movements t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM cash_registers t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM cash_sessions t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM sales t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM sale_items t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM payments t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM ledger_entries t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM audit_logs t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM fiscal_document_sequences t),
  (SELECT encode(digest(COALESCE(string_agg(encode(digest(row_to_json(t)::text,'sha256'),'hex'), ',' ORDER BY encode(digest(row_to_json(t)::text,'sha256'),'hex')), ''),'sha256'),'hex') FROM sale_fiscal_intents t);"
source_fingerprint="$(source_psql "$content_query")"

archive="$(mktemp /tmp/esterium-cross-instance.XXXXXXXX.dump)"
checksum="$archive.sha256"
created=false
cleanup() {
  rm -f -- "$archive" "$checksum"
  if [[ "$created" == true ]]; then
    docker rm -f "$restore_container" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

docker compose exec -T db pg_dump -U "$source_user" -d "$source_db" --format=custom --compress=6 --no-owner --no-privileges > "$archive"
test -s "$archive" || { echo "Backup archive is empty." >&2; exit 1; }
sha256sum "$archive" > "$checksum"
sha256sum --check --status "$checksum"
docker compose exec -T db pg_restore --list < "$archive" >/dev/null

# Second instance shares no network, storage volume or process with source.
# Initdb uses a temporary UNIX-socket-only server. TCP readiness below
# waits for the final post-entrypoint server, avoiding shutdown races.
docker run -d --name "$restore_container" --network none --shm-size=128m -e POSTGRES_DB="$source_db" -e POSTGRES_USER="$source_user" -e POSTGRES_PASSWORD='ci-disposable-second-instance-only' postgres:16 >/dev/null
created=true
ready=false
for _ in $(seq 1 40); do
  if docker exec "$restore_container" pg_isready -h 127.0.0.1 -U "$source_user" -d "$source_db" >/dev/null 2>&1; then
    ready=true
    break
  fi
  sleep 1
done
if [[ "$ready" != true ]]; then
  echo "Second isolated PostgreSQL instance did not become ready." >&2
  exit 1
fi

docker exec -i "$restore_container" pg_restore -U "$source_user" --exit-on-error --single-transaction --no-owner --no-privileges --dbname="$source_db" < "$archive"
restored_psql() {
  docker exec "$restore_container" psql -U "$source_user" -d "$source_db" -v ON_ERROR_STOP=1 -At -F '|' -c "$1"
}
if [[ "$(restored_psql "$migration_query")" != "$source_version" ||
      "$(restored_psql "$count_query")" != "$source_counts" ]]; then
  echo "Migration state or critical row counts differ after restore." >&2
  exit 1
fi
if [[ "$(restored_psql "$content_query")" != "$source_fingerprint" ]]; then
  echo "Critical business or fiscal content fingerprints differ after restore." >&2
  exit 1
fi
table_query="SELECT count(*) FROM information_schema.tables WHERE table_schema='public' AND table_name IN (
'companies','users','products','sales','sale_items','payments','audit_logs','nfce_configs',
'fiscal_document_sequences','sale_fiscal_intents','schema_migrations');"
if [[ "$(restored_psql "$table_query")" != "11" ]]; then
  echo "One or more critical business/fiscal schema tables are missing." >&2
  exit 1
fi
if [[ "$(restored_psql "$representative_query")" != "$source_representative" ]]; then
  echo "Representative coverage differs after restore." >&2
  exit 1
fi
echo "PASS: PostgreSQL backup restored on independent, network-isolated CI server; migrations, critical counts and content fingerprints match."
echo "PASS: representative storage fixture: 3 customers, 5 products and JPEG/thumbnail pairs, 3 sales/items, 2 payment methods, 8 stock movements, 3 fiscal obligations, zero invoices; 17 table SHA-256 fingerprints match."
