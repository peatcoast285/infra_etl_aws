#!/bin/sh
# One-time, idempotent PostgreSQL bootstrap (specification "PostgreSQL and
# catalog"): creates the extensions, one least-privilege login role and one
# logical database per application, the grants, and the Iceberg JDBC catalog
# V1 tables. Application passwords are read from Secrets Manager (generated
# by terraform/data-platform); nothing is hardcoded. Safe to run repeatedly:
# a second run changes nothing. It stops before touching the database if any
# secret is missing or empty.
#
# Locally the master credential comes from local/.env (the external Compose
# PostgreSQL stands in for RDS, whose managed master secret is
# bootstrap-only) and Secrets Manager is LocalStack.
set -eu

: "${POSTGRES_USER:?}" "${POSTGRES_PASSWORD:?}" "${POSTGRES_DB:?}"
: "${SECRETS_ENDPOINT:?}" "${SECRET_PREFIX:?}" "${BOOTSTRAP_ROLES:?}"
: "${AWS_ACCESS_KEY_ID:?}" "${AWS_SECRET_ACCESS_KEY:?}" "${AWS_REGION:?}"
export PGHOST=${PGHOST:-postgres} PGPASSWORD=$POSTGRES_PASSWORD
: "${PGSSLMODE:?}" "${PGSSLROOTCERT:?}"

secret() { # <role> <field>
    resp=$(curl -fsS --aws-sigv4 "aws:amz:$AWS_REGION:secretsmanager" \
        --user "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" \
        -H 'Content-Type: application/x-amz-json-1.1' \
        -H 'X-Amz-Target: secretsmanager.GetSecretValue' \
        -d "{\"SecretId\":\"$SECRET_PREFIX/$1\"}" "$SECRETS_ENDPOINT/") \
        || { echo "bootstrap: secret $SECRET_PREFIX/$1 is missing or unreadable; apply terraform/data-platform first" >&2; exit 1; }
    printf '%s' "$resp" | jq -er --arg f "$2" '.SecretString | fromjson | .[$f] | select(. != null and . != "")' \
        || { echo "bootstrap: secret $SECRET_PREFIX/$1 has no $2" >&2; exit 1; }
}

admin() { # <database> [psql args...]; SQL on stdin
    db=$1; shift
    psql -X -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$db" "$@"
}

# Which role owns its database: Airflow and DataHub run their own schema
# migrations. The catalog database stays master-owned and its role only gets
# DML on the two catalog tables; the exporter only reads statistics.
owner_of() { # <role> <username>
    case $1 in iceberg | exporter) echo "$POSTGRES_USER" ;; *) echo "$2" ;; esac
}

has_role() { case " $BOOTSTRAP_ROLES " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# Fail before any change if a secret cannot be read.
for role in $BOOTSTRAP_ROLES; do
    for field in username password dbname; do secret "$role" "$field" >/dev/null; done
done

admin postgres <<'SQL'
CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
SQL

for role in $BOOTSTRAP_ROLES; do
    user=$(secret "$role" username); pw=$(secret "$role" password); db=$(secret "$role" dbname)
    owner=$(owner_of "$role" "$user")
    admin postgres -v user="$user" -v pw="$pw" -v db="$db" -v owner="$owner" <<'SQL'
SELECT format('CREATE ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION PASSWORD %L', :'user', :'pw')
 WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'user') \gexec
SELECT format('CREATE DATABASE %I OWNER %I', :'db', :'owner')
 WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'db') \gexec
SELECT format('GRANT CONNECT ON DATABASE %I TO %I', :'db', :'user') \gexec
SQL
done

# No database is open to everyone: only the explicit CONNECT grants above.
admin postgres <<'SQL'
SELECT format('REVOKE ALL ON DATABASE %I FROM PUBLIC', datname) FROM pg_database WHERE datallowconn \gexec
SQL
for role in $BOOTSTRAP_ROLES; do
    user=$(secret "$role" username); db=$(secret "$role" dbname)
    admin postgres -v user="$user" -v db="$db" <<'SQL'
SELECT format('GRANT CONNECT ON DATABASE %I TO %I', :'db', :'user') \gexec
SQL
done

# DataHub's PostgreSQL queue partitions with pg_partman inside its own database.
if has_role datahub; then
    user=$(secret datahub username)
    admin datahub -v user="$user" <<'SQL'
CREATE SCHEMA IF NOT EXISTS partman;
CREATE EXTENSION IF NOT EXISTS pg_partman WITH SCHEMA partman;
GRANT USAGE, CREATE ON SCHEMA partman TO :"user";
GRANT ALL ON ALL TABLES IN SCHEMA partman TO :"user";
GRANT ALL ON ALL SEQUENCES IN SCHEMA partman TO :"user";
GRANT ALL ON ALL FUNCTIONS IN SCHEMA partman TO :"user";
GRANT ALL ON ALL PROCEDURES IN SCHEMA partman TO :"user";
SQL
fi

# Iceberg JDBC catalog V1 (catalog identity qt_data).
if has_role iceberg; then
    user=$(secret iceberg username); db=$(secret iceberg dbname)
    admin "$db" -v user="$user" -f /bootstrap.sql
fi

# Statistics-only exporter role.
if has_role exporter; then
    user=$(secret exporter username)
    admin postgres -v user="$user" <<'SQL'
GRANT pg_monitor TO :"user";
SQL
fi

# Follow secret rotation: set the password only when the secret no longer
# logs in, so an unchanged run does not touch the role.
for role in $BOOTSTRAP_ROLES; do
    user=$(secret "$role" username); pw=$(secret "$role" password); db=$(secret "$role" dbname)
    if ! PGPASSWORD=$pw psql -X -q -U "$user" -d "$db" -Atc 'SELECT 1' >/dev/null 2>&1; then
        admin postgres -v user="$user" -v pw="$pw" <<'SQL'
ALTER ROLE :"user" PASSWORD :'pw';
SQL
        echo "bootstrap: synchronized password of role $user with its secret"
    fi
done
echo "bootstrap: complete"
