FROM postgres:17.11

# pg_cron and pg_partman for DataHub's PostgreSQL queue; curl and jq for the
# bootstrap job, which reads the application passwords from Secrets Manager.
RUN apt-get update \
    && apt-get install -y --no-install-recommends postgresql-17-cron postgresql-17-partman curl jq \
    && rm -rf /var/lib/apt/lists/*

COPY pg_hba.conf /etc/postgresql/pg_hba.conf
COPY start.sh /usr/local/bin/qt-postgres-start
RUN chmod +x /usr/local/bin/qt-postgres-start
