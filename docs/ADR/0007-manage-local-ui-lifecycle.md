---
status: accepted
date: 2026-09-24
---

# Manage local UI endpoints with platform startup

## Context and decision

Full startup left Kubernetes UIs unreachable from the host until operators
opened seven foreground port-forwards. `make up` now starts the full profile
and exposes all documented UI URLs automatically. The smaller profile remains
available as `make core-up`.

## Implementation details

The [Makefile](../../Makefile) routes full startup through the existing
[full-up script](../../scripts/full-up.sh). After acceptance and the switch
away from Compose Trino, [ui.sh](../../scripts/ui.sh) starts managed background
port-forwards, checks HTTP readiness, and reports the URLs. Python's standard
library starts each supervisor in its own session so it survives the launching
terminal. It reconnects when a forwarded pod exits. PID identity and the actual
listening child are checked before reporting readiness. Runtime PID files and
logs are ignored.

`make ui-up` restores forwards without redeploying; `make ui-check` is the live
endpoint check. `make down` and confirmed reset stop only owned processes.
An occupied port owned by another application is reported rather than killed.

## Alternatives and consequences

Manual forwarding caused the observed unusable startup experience. Ingress
and new k3d host-port mappings would change cluster provisioning and existing
clusters; managed forwarding preserves the existing service topology and URLs.
UI forwards bind to loopback. Host reboot requires startup again, and temporary
UI interruptions are possible while replacement pods become ready.

## Validation

On 2026-09-24, `make up` passed the full GitOps/pipeline acceptance check and
exposed all seven UI endpoints. `make ui-test` passed detached process startup,
idempotent reuse, automatic reconnect, port release, and restoration. A separate
occupied-port test confirmed startup fails, rolls back its new forwards, and
preserves the unrelated listener. `make validate` and `make ui-check` passed;
the Airflow sign-in page also loaded in the browser. These checks validate the
local platform only.
