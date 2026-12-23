#!/usr/bin/env bash
# Build stopped, cloneable Phantom templates. Configuration lives in config/.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
ROOT=$PWD
PG_BIN=${PG_BIN:-$(dirname -- "$(command -v postgres)")}
INITDB=${INITDB:-$PG_BIN/initdb}
PG_CTL=${PG_CTL:-$PG_BIN/pg_ctl}
PSQL=${PSQL:-$PG_BIN/psql}
PG_CONFIG=${PG_CONFIG:-$PG_BIN/pg_config}
CLICKHOUSE=${CLICKHOUSE:-clickhouse}
MAKE=${MAKE:-make}
PG_TEMPLATE=$ROOT/test/postgres/template.db
CH_TEMPLATE=$ROOT/test/clickhouse/.clickhouse/servers/template

if [[ $EUID -eq 0 ]]; then
    echo 'Run setup-db as a non-root user.' >&2
    exit 1
fi
for tool in "$INITDB" "$PG_CTL" "$PSQL" "$PG_CONFIG" "$CLICKHOUSE"; do
    command -v "$tool" >/dev/null || { echo "Missing required tool: $tool" >&2; exit 1; }
done
mkdir -p test/postgres test/clickhouse/.clickhouse/servers
WORK=$(mktemp -d "$ROOT/test/.setup-db.XXXXXX")
STARTED=0
cleanup() {
    status=$?
    trap - EXIT
    if (( STARTED )); then
        "$PG_CTL" -D "$WORK/postgres" -m immediate -w stop || true
    fi
    if [[ -n ${SOCKET:-} ]]; then rm -f -- "$SOCKET"; fi
    rm -rf -- "$WORK"
    exit "$status"
}
trap cleanup EXIT

if [[ ! -f "$PG_TEMPLATE/.ergo-initialized" ]]; then
    if [[ -e "$PG_TEMPLATE" ]]; then
        echo "Refusing to overwrite an incomplete template: $PG_TEMPLATE" >&2
        exit 1
    fi
    # The infra SQL requires the custom logical decoding output plugin.
    PLUGIN_DIR=$("$PG_CONFIG" --pkglibdir)
    if [[ ! -f "$PLUGIN_DIR/ergo_pgoutput.so" && ! -f "$PLUGIN_DIR/ergo_pgoutput.dylib" ]]; then
        mkdir "$WORK/plugin"
        cp ergo_pgoutput/Makefile ergo_pgoutput/ergo_pgoutput.c "$WORK/plugin/"
        "$MAKE" -C "$WORK/plugin" PG_CONFIG="$PG_CONFIG"
        "$MAKE" -C "$WORK/plugin" PG_CONFIG="$PG_CONFIG" install
    fi
    "$INITDB" -D "$WORK/postgres" -U postgres --auth=trust --no-sync -E UTF8 --locale=C
    cp config/postgres/postgresql.conf config/postgres/pg_hba.conf "$WORK/postgres/"
    cp -R config/postgres/certs "$WORK/postgres/"
    chmod 600 "$WORK/postgres/certs/server.key"
    # Use a short socket path to stay below macOS's Unix socket path limit.
    SOCKET=$(mktemp -d /tmp/ergo-db.XXXXXX)
    rmdir "$SOCKET"
    ln -s "$WORK" "$SOCKET"
    STARTED=1
    "$PG_CTL" -D "$WORK/postgres" -l "$WORK/postgres/server.log" \
        -o "-k $SOCKET -c listen_addresses=''" -w start
    "$PSQL" -X -h "$SOCKET" -U postgres -d postgres -v ON_ERROR_STOP=1 \
        -f config/postgres/init.sql
    "$PG_CTL" -D "$WORK/postgres" -m fast -w stop
    STARTED=0
    rm -f -- "$SOCKET"
    touch "$WORK/postgres/.ergo-initialized"
    mv "$WORK/postgres" "$PG_TEMPLATE"
fi

if [[ ! -f "$CH_TEMPLATE/.ergo-initialized" ]]; then
    if [[ -e "$CH_TEMPLATE" ]]; then
        echo "Refusing to overwrite an incomplete template: $CH_TEMPLATE" >&2
        exit 1
    fi
    mkdir "$WORK/clickhouse"
    cp config/clickhouse/config.xml config/clickhouse/users.xml "$WORK/clickhouse/"
    "$CLICKHOUSE" local --path "$WORK/clickhouse" --multiquery \
        --query 'CREATE DATABASE IF NOT EXISTS audit_log'
    "$CLICKHOUSE" local --path "$WORK/clickhouse" --database audit_log \
        --multiquery --queries-file "$ROOT/config/clickhouse/init.sql"
    touch "$WORK/clickhouse/.ergo-initialized"
    mv "$WORK/clickhouse" "$CH_TEMPLATE"
fi
printf 'Test templates ready:\n  %s\n  %s\n' "$PG_TEMPLATE" "$CH_TEMPLATE"
