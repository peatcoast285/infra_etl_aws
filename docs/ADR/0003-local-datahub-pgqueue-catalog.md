---
status: accepted
---

# Run local DataHub with PostgreSQL-backed queueing

The local full profile runs DataHub with one OpenSearch node and PostgreSQL-backed pgQueue, including `pg_partman`, `pg_cron`, and seven-day queue retention. Actions, managed-ingestion scheduling, CDC, and cloud resources remain disabled; Trino metadata is ingested by one GitOps-managed job and Airflow publishes OpenLineage directly to GMS. This keeps the catalog locally verifiable without making DataHub the Iceberg table catalog or claiming AWS-runtime verification.

The full-profile script owns the local `datahub-auth-secrets` Secret and keeps
its system client, token signing, and salt keys across starts. The DataHub Helm
chart's auth-secret hook is disabled because Argo pruned that hook after sync;
an existing local Secret receives only missing token keys. This is local
bootstrap behavior, not an AWS credential or production secret plan.
