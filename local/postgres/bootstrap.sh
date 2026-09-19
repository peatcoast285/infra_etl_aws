#!/bin/sh
set -eu

psql -h postgres -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 -c 'CREATE EXTENSION IF NOT EXISTS pg_cron;'
psql -h postgres -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -c 'CREATE SCHEMA IF NOT EXISTS partman; CREATE EXTENSION IF NOT EXISTS pg_partman WITH SCHEMA partman;'
psql -h postgres -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 -c "DO \$\$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'datahub') THEN CREATE ROLE datahub LOGIN SUPERUSER PASSWORD 'datahub'; END IF; END \$\$;"
if ! psql -h postgres -U "$POSTGRES_USER" -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = 'datahub'" | grep -q 1; then
  createdb -h postgres -U "$POSTGRES_USER" -O datahub datahub
fi
psql -h postgres -U "$POSTGRES_USER" -d datahub -v ON_ERROR_STOP=1 -c 'CREATE SCHEMA IF NOT EXISTS partman; CREATE EXTENSION IF NOT EXISTS pg_partman WITH SCHEMA partman;'
exec psql -h postgres -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -f /bootstrap.sql
