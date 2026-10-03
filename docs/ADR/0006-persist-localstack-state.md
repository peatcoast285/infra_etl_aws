---
status: accepted
date: 2026-09-24
deciders: [platform owner]
related: [https://github.com/peatcoast285/poc_qt_spark/issues/10]
---

# 0006 — Persist LocalStack state alongside the local catalog

## Context and problem

The local Iceberg JDBC catalog survived a Docker restart in PostgreSQL, but
LocalStack's default ephemeral state did not retain its S3 metadata files. Five
retail table entries then pointed to missing objects, and the next Glue run
failed while reading an existing table.

## Decision

Enable LocalStack persistence on its existing named volume. Keep catalog and
warehouse cleanup explicit; startup must not silently remove table records.
This decision applies only to the local emulator, not AWS storage.

## Solution and implementation details

`local/compose.yaml` sets `PERSISTENCE: "1"` with the already-mounted
`localstack-data` volume. `scripts/checks/validate.sh` checks the setting. To repair
the pre-persistence lab state, we verified that S3 had no Iceberg objects and
removed only the five stale `qt_data` retail table pointers from
`iceberg_tables`; namespace records and the PostgreSQL volume were retained.
`make full-up` then rebuilt those tables from generated fixtures. No automatic
catalog deletion was added to startup.

## Alternatives considered

Resetting PostgreSQL whenever LocalStack starts would discard otherwise valid
local state. Automatically deleting catalog rows when an S3 object is missing
could destroy data during a temporary emulator fault.

## Consequences

Normal restarts retain local S3 resources and use more local disk. An older
installation with stale catalog pointers needs an explicit, reviewed rebuild
or `make reset`; enabling persistence cannot restore objects already lost.

## Validation

On 2026-09-24, `make validate` and `make full-up` passed. The warehouse had 40
S3 objects before and after a controlled LocalStack container recreation, and
`make gitops-check` passed both before and after that restart. These are local
checks, not AWS-runtime verification.
