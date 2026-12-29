# Makefile

.PHONY: setup-db setup-postgres setup-clickhouse check-clickhouse-db

# Override PG_BIN to select a matching PostgreSQL server/development toolchain.
PG_BIN ?= $(shell dirname "$$(command -v postgres)")
INITDB ?= $(PG_BIN)/initdb
PG_CTL ?= $(PG_BIN)/pg_ctl
PSQL ?= $(PG_BIN)/psql
PG_CONFIG ?= $(PG_BIN)/pg_config
CLICKHOUSE ?= clickhouse

# Each target only requires the tools for the selected database.
setup-db setup-postgres setup-clickhouse:
	PG_BIN="$(PG_BIN)" INITDB="$(INITDB)" PG_CTL="$(PG_CTL)" \
		PSQL="$(PSQL)" PG_CONFIG="$(PG_CONFIG)" CLICKHOUSE="$(CLICKHOUSE)" \
		MAKE="$(MAKE)" bash ./config/setup-test-dbs.sh $(if $(filter setup-db,$@),all,$(patsubst setup-%,%,$@))

# Python's standard library is used to clone and verify a relocated instance.
check-clickhouse-db: setup-clickhouse
	CLICKHOUSE="$(CLICKHOUSE)" python3 ./tools/check-clickhouse-template.py
