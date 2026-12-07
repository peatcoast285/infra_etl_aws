#!/bin/sh
# Bring up the local PostgreSQL layer in dependency order: TLS material,
# LocalStack, the Terraform-generated application secrets, PostgreSQL, and the
# idempotent bootstrap job. The secrets must exist before the bootstrap runs;
# it fails if they do not. Safe to run repeatedly. Requires the accepted
# bootstrap and foundation Terraform roots (see README).
set -eu

test -f local/.env || { echo 'Create local/.env from local/.env.example first.' >&2; exit 1; }
COMPOSE="docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml"

./scripts/postgres_tls.sh
$COMPOSE up -d --wait localstack
./scripts/terraform_local.sh data-platform init
./scripts/terraform_local.sh data-platform plan
./scripts/terraform_local.sh data-platform apply
$COMPOSE up -d --wait postgres
$COMPOSE run --rm catalog-bootstrap
