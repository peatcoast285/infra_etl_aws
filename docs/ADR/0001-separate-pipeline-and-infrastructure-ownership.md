---
status: accepted
---

# Separate pipeline and infrastructure ownership

The platform uses `poc_qt_spark` for pipeline behavior and `infra_qt_data` for
environment configuration and operations. This keeps frequent DAG and Glue
changes independent from infrastructure privileges and deployment state, while
one explicit release record joins immutable pipeline artifacts to an
environment.

## Consequences

Pipeline code must not embed endpoints, identities, capacity, or secrets.
Infrastructure must not duplicate DAGs or transformation logic. Local k3d
proves orchestration only; it is not evidence of an AWS runtime.
