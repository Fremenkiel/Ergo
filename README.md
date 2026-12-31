# Ergo
Postgres audit log 

## Dependencies

Run `make deps` to download the required LZ4 and Zstd library sources into
`deps/lz4` and `deps/zstd` (requires `curl` and `tar`). Only library sources,
headers, and upstream licenses are extracted—no CLI tools, tests, or docs.
Use `make deps-lz4` or `make deps-zstd` to download one library independently.
Versions are pinned in `Makefile` and can be overridden with `LZ4_VERSION` and
`ZSTD_VERSION`.

## Be avare
Each LowCardinality insert can at max contain 65,536 unique column names.

## Emit
SELECT/PERFORM pg_logical_emit_message(
    true, 
    'ergo_meta', 
    '{"user_id": 42, "ip": "192.168.1.50"}'
);
### OBS
No json parse func, string has to be this.

## Setup
Flag sql setup, roles, table setup.

### pg
wal_level=logical

## OBS
Do not supprt PG 14+ with explicit streaming = 'on' flag.
This results in the rows being streamed as they come in and not when the transaction is commited. 
Having this flag on could result in data loss and rolled back rows being logged.

## Needed for test

Install PostgreSQL server binaries and development headers (`postgres`, `initdb`,
`pg_ctl`, `psql`, `pg_config`), a C build toolchain, and the `clickhouse` binary.
Then, as a non-root user, run:

```sh
make setup-db
# Homebrew, if the server binaries are not on PATH:
make setup-db PG_BIN=/opt/homebrew/opt/postgresql@18/bin
# Or set up only one database:
make setup-clickhouse
make setup-postgres PG_BIN=/opt/homebrew/opt/postgresql@18/bin
```

This creates stopped Phantom templates in `test/postgres/template.db` and
`test/clickhouse/.clickhouse/servers/template`, including the PostgreSQL test
roles, tables, publication and replication slot, and ClickHouse's
`audit_log.entries` table. All source configuration and initialization files
live in `config/`; generated copies and data live in the ignored `test/` tree.
The PostgreSQL setup builds and installs `ergo_pgoutput` if it is missing, so the
selected PostgreSQL installation must be writable and its development headers
must be installed. Use a matching server and `PG_CONFIG` version.

Repeated runs leave completed templates unchanged. To apply configuration or
schema changes, remove the corresponding template directory and rerun setup
(only while no tests are using it). Setup rejects older ClickHouse templates
with working-directory-relative runtime paths. Rebuild those templates with:

```sh
# Only while no tests are using the ClickHouse template:
rm -rf test/clickhouse/.clickhouse/servers/template
make setup-clickhouse
```

ClickHouse initialization creates `audit_log` and `audit_log.entries` in the
template root. Phantom supplies an absolute `--path` for each cloned instance.
The configuration leaves auxiliary paths unset so ClickHouse places temporary
files, user files and preprocessed configurations under that instance, not under
the repository's working directory. Credentials come from the cloned `users.xml`;
additional SQL-created users and roles use per-process memory storage and do not
persist across server restarts. No shared disk-backed access directory is used.
Do not hard-code
the shared template path into the configuration: running tests must use clones.

Run `make check-clickhouse-db` to verify schema loading and runtime-path isolation
in two independent clones (requires Python 3 and ClickHouse, but not PostgreSQL).
Existing repository-root `data/` and `preprocessed_configs/` files are legacy
runtime artifacts; setup does not delete them. The old `test/template.db` is left
untouched.
These templates use local-only test credentials and must not be used in production.


# Gen SSL
openssl genrsa -out ca.key 2048
openssl req -new -x509 -days 3650 -key ca.key -out ca.crt -subj "/CN=LocalPostgresCA"
openssl genrsa -out server.key 2048
openssl req -new -key server.key -out server.csr -subj "/CN=localhost"
openssl x509 -req -in server.csr -days 3650 \
  -CA ca.crt -CAkey ca.key -CAcreateserial \
  -out server.crt
chmod 600 server.key

# Build
## With SSL (MacOs and homebrew)
zig build -Dopenssl=true \
  -Dopenssl_lib_path=/opt/homebrew/opt/openssl@3/lib \
  -Dopenssl_include_path=/opt/homebrew/opt/openssl@3/include

# Nice to have
https://www.postgresql.org/docs/current/protocol-logicalrep-message-formats.html

# TODO
descrie the ergo-pgoutput extension and the install process

# Init db
Defaults: port 5432, data directory ~/.local/share/ergo/postgres18. Override with:

```bash
PGPORT=5433 ./tools/init-local-postgres.sh /path/to/data
```

## Monitor

Watch Clickhouse

```zsh
docker exec ch tail -n 0 -f /var/log/clickhouse-server/clickhouse-server.log \
     | grep -E 'TCPHandler|ergo_bulk_|INSERT INTO|Exception|Error'
```
