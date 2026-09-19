---
status: accepted
---

# Separate local data and management clusters

The completed local platform runs LocalStack, PostgreSQL, and Trino through Compose, with Airflow and Trino on the `qt-data` k3d cluster. The full profile adds a separate `qt-management` k3d cluster where Argo CD is installed by Helm and reconciles the committed Airflow and Trino applications into `qt-data`. Argo CD does not manage its own installation, keeping bootstrap ownership unambiguous while the separate clusters exercise the intended management-to-data boundary; this remains local GitOps verification, not AWS runtime verification.
