#!/usr/bin/env bash
# Build stopped, cloneable Phantom templates. Configuration lives in config/.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
ROOT=$PWD
TARGET=${1:-all}
case "$TARGET" in
    all|postgres|clickhouse) ;;
    *) echo "Usage: $0 [all|postgres|clickhouse]" >&2; exit 1 ;;
esac
TOOLS=()
if [[ $TARGET != clickhouse ]]; then
    PG_BIN=${PG_BIN:-$(dirname -- "$(command -v postgres)")}
    INITDB=${INITDB:-$PG_BIN/initdb}
    PG_CTL=${PG_CTL:-$PG_BIN/pg_ctl}
    PSQL=${PSQL:-$PG_BIN/psql}
    PG_CONFIG=${PG_CONFIG:-$PG_BIN/pg_config}
    TOOLS+=("$INITDB" "$PG_CTL" "$PSQL" "$PG_CONFIG")
fi
CLICKHOUSE=${CLICKHOUSE:-clickhouse}
MAKE=${MAKE:-make}
PG_TEMPLATE=$ROOT/test/postgres/template.db
CH_TEMPLATE=$ROOT/test/clickhouse/.clickhouse/servers/template

if [[ $EUID -eq 0 ]]; then
    echo 'Run setup-db as a non-root user.' >&2
    exit 1
fi
if [[ $TARGET != postgres ]]; then TOOLS+=("$CLICKHOUSE"); fi
for tool in "${TOOLS[@]}"; do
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

if [[ $TARGET != clickhouse && ! -f "$PG_TEMPLATE/.ergo-initialized" ]]; then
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

# Reject templates with the old working-directory-relative runtime paths.
if [[ $TARGET != postgres && -f "$CH_TEMPLATE/.ergo-initialized" ]] &&
    ! grep -qx 'clickhouse-instance-v3' "$CH_TEMPLATE/.ergo-initialized"; then
    echo "Outdated ClickHouse template: $CH_TEMPLATE" >&2
    echo 'While no tests are using it, remove this directory and rerun make setup-clickhouse.' >&2
    exit 1
fi
if [[ $TARGET != postgres && ! -f "$CH_TEMPLATE/.ergo-initialized" ]]; then
    if [[ -e "$CH_TEMPLATE" ]]; then
        echo "Refusing to overwrite an incomplete template: $CH_TEMPLATE" >&2
        exit 1
    fi
    mkdir "$WORK/clickhouse"
    cp config/clickhouse/config.xml config/clickhouse/users.xml "$WORK/clickhouse/"
    # Seed the server data root, matching Phantom's absolute --path.
    # Do not bake WORK or template paths into config.xml: clones must relocate.
    # Use one self-contained SQL file so the database is always created first.
    "$CLICKHOUSE" local --path "$WORK/clickhouse" \
        --multiquery --queries-file "$ROOT/config/clickhouse/init.sql"
    "$CLICKHOUSE" local --path "$WORK/clickhouse" \
        --query 'SELECT * FROM audit_log.entries LIMIT 0'
    printf 'clickhouse-instance-v3\n' > "$WORK/clickhouse/.ergo-initialized"
    mv "$WORK/clickhouse" "$CH_TEMPLATE"
fi
printf 'Test templates ready:\n'
if [[ $TARGET != clickhouse ]]; then printf '  %s\n' "$PG_TEMPLATE"; fi
if [[ $TARGET != postgres ]]; then printf '  %s\n' "$CH_TEMPLATE"; fi
