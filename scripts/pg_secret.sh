#!/bin/sh
# Print one field of a generated PostgreSQL application secret from the
# LocalStack Secrets Manager: scripts/pg_secret.sh <role> <field>
# (role: airflow, datahub, iceberg, exporter; field: username, password,
# dbname). Fails loudly when the secret is missing, so a deploy never runs
# against absent credentials. The secrets are created by terraform/data-platform.
set -eu

role=${1:?usage: pg_secret.sh <role> <field>}
field=${2:?usage: pg_secret.sh <role> <field>}
raw=$(docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack \
    awslocal secretsmanager get-secret-value --secret-id "qt-data/dev/postgres/$role" \
    --query SecretString --output text) \
    || { echo "pg_secret: secret qt-data/dev/postgres/$role missing; run 'make terraform-data-platform-local-apply'" >&2; exit 1; }
printf '%s' "$raw" | python3 -c 'import json, sys
value = json.load(sys.stdin).get(sys.argv[1])
if not value:
    sys.exit("pg_secret: no field " + sys.argv[1])
print(value)' "$field"
