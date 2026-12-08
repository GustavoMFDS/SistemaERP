# PostgreSQL backup/restore drill

This runbook turns the production-readiness backup requirement into a repeatable, auditable drill.

The repository script is:

```bash
bash scripts/postgres-backup-drill.sh
```

It creates a PostgreSQL custom-format dump, records a SHA-256 checksum, restores it into a **disposable** database, validates the restored schema, checks 44 baseline tables plus images from schema 36 and variations from schema 38, compares representative row counts, and writes an evidence file.

## Safety model

The script now refuses populated targets instead of dropping and recreating the `public` schema in `RESTORE_DATABASE_URL`.

Protections:

- source and restore URLs must be different;
- source and restore database names must resolve to different databases;
- the restore database name must contain `restore`, `backup`, `drill`, `validation`, or `test`;
- `ALLOW_RESTORE_RESET=1` is mandatory as a legacy acknowledgement; it does not authorize resetting a populated target;
- the source database must have a clean migration state;
- the source schema must be at least version 32;
- credentials are not written to the evidence file.

Never point `RESTORE_DATABASE_URL` at staging or production data that must be preserved.

## Prerequisites

Install PostgreSQL client tools compatible with the server major version:

- `pg_dump`
- `pg_restore`
- `psql`
- `sha256sum`

Create a separate disposable database on the target PostgreSQL server, for example:

```text
sistemaemgo_restore_validation
```

The restore user needs permission to create objects in a fresh empty database. The script no longer drops the public schema.

## Production-like drill

Example:

```bash
export SOURCE_DATABASE_URL='postgres://.../sistemaemgo?sslmode=verify-full'
export RESTORE_DATABASE_URL='postgres://.../sistemaemgo_restore_validation?sslmode=verify-full'
export ALLOW_RESTORE_RESET=1
export BACKUP_DIR='./artifacts/backups'

bash scripts/postgres-backup-drill.sh
```

Successful execution produces:

- `sistemaemgo-<UTC timestamp>.dump`
- `sistemaemgo-<UTC timestamp>.dump.sha256`
- `sistemaemgo-<UTC timestamp>.dump.evidence.txt`

The restored database is intentionally left intact for manual inspection after the drill.

## Strict row-count mode

For a maintenance window where the source is quiesced, enable exact comparison of representative table counts:

```bash
export STRICT_ROW_COUNTS=1
bash scripts/postgres-backup-drill.sh
```

The strict comparison covers:

- companies;
- users;
- products;
- sales;
- audit logs;
- product images and variations when applicable.

Do not enable strict mode against a database receiving live writes, because legitimate writes after the snapshot can change source counts while the restore is being verified.

## Evidence to retain

For each drill retain, in access-controlled storage:

1. the evidence file;
2. the dump checksum;
3. the backup object identifier/path in the backup system;
4. execution date and operator;
5. observed restore duration;
6. any corrective actions.

Do not commit production dumps, checksums tied to private storage paths, credentials, or production evidence containing sensitive operational details to Git.

## Operational acceptance

A backup drill is considered successful when:

- `pg_dump` completes;
- checksum verification passes;
- `pg_restore` completes with `--exit-on-error`;
- restored `schema_migrations` is clean and matches the source version;
- all 44 baseline tables exist, plus images from schema 36 and variations from schema 38;
- representative row counts are captured;
- the evidence file reports `Result: PASS`.

A repository-only test does **not** prove production backup readiness. Before a real-store pilot, execute this drill against the actual backup path and production-like PostgreSQL infrastructure and retain the evidence outside the repository.

## Recommended cadence

Before pilot entry, execute at least one full restore drill. After launch, define the business RPO/RTO and schedule backup plus restore verification according to those requirements. A backup that has never been restored should not be treated as verified.

## Historical PWA and equipment decision (#31)

Keep the web/PWA interface as the store client; Windows Setup hosts the local
Go server and compiled interface, not a native client rewrite. Validate actual
USB barcode readers, A4 and thermal printers, cash drawers, interrupted network,
original idempotency keys, scoped offline queues and safe logout before a pilot.
A local hardware bridge requires separate review only if actual equipment needs
one. Offline fiscal transmission is not implied. External restore, physical
terminals and genuine fiscal homologation remain separate gates.

The empty-target check is not an ownership proof or a lock. Independently
verify the restore database and isolate it from all other writers. The restore
uses a single transaction; row counts are not full content, role, ACL or
durability proof. No field test is authorized by this runbook.
