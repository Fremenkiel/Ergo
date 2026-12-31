# Makefile

.PHONY: setup-db setup-postgres setup-clickhouse check-clickhouse-db deps deps-lz4 deps-zstd

# Override PG_BIN to select a matching PostgreSQL server/development toolchain.
PG_BIN ?= $(shell dirname "$$(command -v postgres)")
INITDB ?= $(PG_BIN)/initdb
PG_CTL ?= $(PG_BIN)/pg_ctl
PSQL ?= $(PG_BIN)/psql
PG_CONFIG ?= $(PG_BIN)/pg_config
CLICKHOUSE ?= clickhouse

LZ4_VERSION ?= 1.10.0
ZSTD_VERSION ?= 1.5.7

# Download to a temporary directory, extracting only selected library files.
# Keep upstream licenses, but omit programs, tests, docs, and build-system files.
define download-library
	@set -eu; \
	tmp=$$(mktemp -d); \
	trap 'rm -rf "$$tmp"' EXIT HUP INT TERM; \
	curl -fLsS --retry 3 "$(1)" -o "$$tmp/source.tar.gz"; \
	tar -tzf "$$tmp/source.tar.gz" | grep -E '$(3)' > "$$tmp/files"; \
	mkdir -p "$(2)"; \
	tar -xzf "$$tmp/source.tar.gz" --strip-components=1 -C "$(2)" -T "$$tmp/files"
endef

deps: deps-lz4 deps-zstd

# Ergo uses the raw LZ4 block API, not the frame/file or HC APIs.
deps-lz4:
	$(call download-library,https://github.com/lz4/lz4/archive/refs/tags/v$(LZ4_VERSION).tar.gz,deps/lz4,^lz4-$(LZ4_VERSION)/(lib/lz4\.[ch]|LICENSE)$$)

# Zstd's compression/decompression code shares the common sources and headers.
# Include assembly sources as well as C sources for supported architectures.
deps-zstd:
	$(call download-library,https://github.com/facebook/zstd/archive/refs/tags/v$(ZSTD_VERSION).tar.gz,deps/zstd,^zstd-$(ZSTD_VERSION)/(lib/((common|compress|decompress)/.*\.(c|h|S)|[^/]+\.h)|LICENSE|COPYING)$$)

# Each target only requires the tools for the selected database.
setup-db setup-postgres setup-clickhouse:
	PG_BIN="$(PG_BIN)" INITDB="$(INITDB)" PG_CTL="$(PG_CTL)" \
		PSQL="$(PSQL)" PG_CONFIG="$(PG_CONFIG)" CLICKHOUSE="$(CLICKHOUSE)" \
		MAKE="$(MAKE)" bash ./config/setup-test-dbs.sh $(if $(filter setup-db,$@),all,$(patsubst setup-%,%,$@))

# Python's standard library is used to clone and verify a relocated instance.
check-clickhouse-db: setup-clickhouse
	CLICKHOUSE="$(CLICKHOUSE)" python3 ./tools/check-clickhouse-template.py
