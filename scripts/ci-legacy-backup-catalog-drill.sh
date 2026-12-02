#!/usr/bin/env bash
set -euo pipefail
[[ "${CI:-}" == true && "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]] || exit 2
source_db=sistemaemgo_legacy_source_ci
restore_db=sistemaemgo_legacy_restore_ci
pg() { docker compose exec -T db psql -U sistemaemgo -v ON_ERROR_STOP=1 "$@"; }
for db in "$source_db" "$restore_db"; do
  [[ "$(pg -d postgres -Atc "SELECT count(*) FROM pg_database WHERE datname='$db'")" == 0 ]] || exit 2
done
pg -d postgres -c "CREATE DATABASE $source_db TEMPLATE sistemaemgo OWNER sistemaemgo;"
pg -d postgres -c "CREATE DATABASE $restore_db OWNER sistemaemgo;"
pg -d "$source_db" <<'SQL'
INSERT INTO products(tenant_id,category_id,sku,barcode,name,description,unit,cost_price,price_cash,promo_price,min_stock,active,ncm)
SELECT tenant_id,category_id,'CI-LEGACY-VARIANT',NULL,'Synthetic variant','','UN',cost_price,price_cash,NULL,0,true,ncm
FROM products WHERE sku='SKU-COCA-2L';
INSERT INTO product_images(tenant_id,product_id,upload_key,content_sha256,image_data,thumb_data)
SELECT tenant_id,id,gen_random_uuid(),digest(decode('ffd8ffd9','hex'),'sha256'),decode('ffd8ffd9','hex'),decode('ffd8ffd9','hex')
FROM products WHERE sku='SKU-COCA-2L';
INSERT INTO product_variations(tenant_id,parent_product_id,variant_product_id,option_label)
SELECT parent.tenant_id,parent.id,variant.id,'CI synthetic option'
FROM products parent JOIN products variant ON variant.tenant_id=parent.tenant_id
WHERE parent.sku='SKU-COCA-2L' AND variant.sku='CI-LEGACY-VARIANT';
SQL
archive_dir="$(docker compose exec -T db mktemp -d)"
drill() {
  docker compose exec -T \
    -e "SOURCE_DATABASE_URL=postgres://sistemaemgo:sistemaemgo@127.0.0.1:5432/$source_db?sslmode=disable" \
    -e "RESTORE_DATABASE_URL=postgres://sistemaemgo:sistemaemgo@127.0.0.1:5432/$restore_db?sslmode=disable" \
    -e ALLOW_RESTORE_RESET=1 -e STRICT_ROW_COUNTS=1 -e "BACKUP_DIR=$archive_dir" \
    -e "BACKUP_FILE=$archive_dir/catalog.dump" db bash -s < scripts/postgres-backup-drill.sh
}
drill
query="SELECT (SELECT count(*) FROM product_images),
 (SELECT count(*) FROM product_variations),
 (SELECT encode(digest(image_data,'sha256'),'hex') FROM product_images LIMIT 1),
 (SELECT encode(digest(thumb_data,'sha256'),'hex') FROM product_images LIMIT 1),
 (SELECT parent_product_id::text || '|' || variant_product_id::text || '|' || option_label FROM product_variations LIMIT 1);"
before="$(pg -d "$source_db" -At -F '|' -c "$query")"
restored="$(pg -d "$restore_db" -At -F '|' -c "$query")"
[[ "$before" == 1\|1\|* && "$before" == "$restored" ]] || exit 1
evidence="$(docker compose exec -T db cat "$archive_dir/catalog.dump.evidence.txt")"
grep -Fx 'Critical tables: 46/46' <<< "$evidence"
grep -Fx 'Source catalog counts (images|variants): 1|1' <<< "$evidence"
grep -Fx 'Restore catalog counts (images|variants): 1|1' <<< "$evidence"
grep -Fx 'Result: PASS' <<< "$evidence"
old_hash="$(docker compose exec -T db sha256sum "$archive_dir/catalog.dump")"
if repeated="$(drill 2>&1)"; then
  echo 'Populated target was accepted.' >&2
  exit 1
fi
grep -F 'restore database is not empty; refusing to reset or overwrite it' <<< "$repeated"
[[ "$(pg -d "$restore_db" -At -F '|' -c "$query")" == "$restored" ]]
[[ "$(docker compose exec -T db sha256sum "$archive_dir/catalog.dump")" == "$old_hash" ]]
echo 'PASS: legacy restore 46/46 tables, synthetic image bytes and variant link match; populated target refused.'
# No DROP. The runner disposes its container.
