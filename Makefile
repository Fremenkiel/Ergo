# Makefile

phony: dev-up

CH_ADDR ?= localhost
CH_PORT ?= 9000
CH_USER ?= default
CH_PASS ?= clickhouse
CH_DB ?= audit_log

dev-up: 
	docker-compose -f ./infra/compose.yml up -d --wait
	clickhouse-client \
  --host "$(CH_ADDR)" \
  --port "$(CH_PORT)" \
  --user "$(CH_USER)" \
  --password "$(CH_PASS)" \
	--database "$(CH_DB)" \
	--queries-file infra/ch/init.sql
