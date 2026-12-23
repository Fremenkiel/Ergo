# Makefile

.PHONY: setup-db

# Override PG_BIN to select a matching PostgreSQL server/development toolchain.
PG_BIN ?= $(shell dirname "$$(command -v postgres)")
INITDB ?= $(PG_BIN)/initdb
PG_CTL ?= $(PG_BIN)/pg_ctl
PSQL ?= $(PG_BIN)/psql
PG_CONFIG ?= $(PG_BIN)/pg_config
CLICKHOUSE ?= clickhouse

setup-db:
	PG_BIN="$(PG_BIN)" INITDB="$(INITDB)" PG_CTL="$(PG_CTL)" \
		PSQL="$(PSQL)" PG_CONFIG="$(PG_CONFIG)" CLICKHOUSE="$(CLICKHOUSE)" \
		MAKE="$(MAKE)" bash ./config/setup-test-dbs.sh
