#!/bin/sh
# scripts/test_terraform_local.sh — runtime guard tests for the LocalStack-only
# Terraform wrapper (task #11). These run WITHOUT Docker/Terraform/LocalStack:
# a fake docker executable stands in for the pinned image. Every case gets a
# freshly reset isolated fixture tree under $tmpdir; cases never share state.
set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
WRAPPER="$REPO_ROOT/scripts/terraform_local.sh"
BOOTSTRAP_DIR="$REPO_ROOT/terraform/bootstrap"

count_pass=0
fail_count=0

ok() {
  count_pass=$((count_pass + 1))
  printf 'ok   %s\n' "$1"
}

not_ok() {
  fail_count=$((fail_count + 1))
  printf 'FAIL %s\n' "$1"
}

check() {
  # check <name> <expected: pass|fail> <command...>
  # "fail" succeeds only on a NONZERO exit; exit 0 is a test failure.
  name=$1; expected=$2; shift 2
  if "$@" >/dev/null 2>&1; then rc=0; else rc=$?; fi
  case "$expected:$rc" in
    pass:0) ok "$name" ;;
    fail:0) not_ok "$name (expected rejection, got exit 0)" ;;
    fail:*) ok "$name (rejected, exit $rc)" ;;
    *) not_ok "$name (expected $expected, got exit $rc)" ;;
  esac
}

# Asserts the wrapper rejects with a specific guard message. POSIX-clean:
# no ${@:2}; callers pass env/sh explicitly as the command.
reject_case() {
  # reject_case <name> <grep -F pattern> <command...>
  name=$1; pattern=$2; shift 2
  if out=$("$@" 2>&1); then rc=0; else rc=$?; fi
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qF "$pattern"; then
    ok "$name"
  else
    not_ok "$name (exit $rc, output: $out)"
  fi
}

tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/qt-guard-test.XXXXXX")
trap 'rm -rf "$tmpdir"' EXIT
mkdir -p "$tmpdir/home" "$tmpdir/bin"

# Fake docker executable: succeeds and records its arguments so tests can
# assert what the wrapper would pass to the real container. No actual Docker.
# It also answers the one output the migrate-state action reads
# (state_key_arn) with a fixed local-account ARN so the migration path can
# be exercised end-to-end without Terraform. `state pull` answers with
# $FAKE_STATE_PULL when set, so tests can simulate post-migration state
# (metadata transition, content drift, malformed JSON, invalid metadata).
cat > "$tmpdir/bin/docker" <<'FAKE'
#!/bin/sh
if [ -n "${FAKE_DOCKER_LOG:-}" ]; then
  for a in "$@"; do printf '%s\n' "$a"; done >> "$FAKE_DOCKER_LOG"
fi
for a in "$@"; do
  if [ "$a" = "state_key_arn" ]; then
    printf 'arn:aws:kms:us-east-1:000000000000:key/11112222-3333-4444-5555-666677778888\n'
    exit 0
  fi
  if [ "$a" = "pull" ]; then
    if [ -n "${FAKE_STATE_PULL:-}" ]; then
      printf '%s\n' "$FAKE_STATE_PULL"
    else
      printf '{"version":4,"lineage":"test-lineage","serial":7}\n'
    fi
    exit 0
  fi
done
exit 0
FAKE
chmod +x "$tmpdir/bin/docker"

# Fake curl executable: stands in for the LocalStack health/STS/S3 HTTP
# probes so guard code paths can run without network services. No actual
# LocalStack.
cat > "$tmpdir/bin/curl" <<'FAKECURL'
#!/bin/sh
args=""
for a in "$@"; do args="$args $a"; done
case "$args" in
  *_localstack/health*)
    printf '{"services":{"s3":"running"}}\n'
    ;;
  *GetCallerIdentity*)
    printf '<GetCallerIdentityResponse><GetCallerIdentityResult><Account>000000000000</Account></GetCallerIdentityResult></GetCallerIdentityResponse>\n'
    ;;
  *"?versions"*)
    printf '<?xml version="1.0" encoding="UTF-8"?><ListVersionsResult></ListVersionsResult>\n'
    ;;
  *)
    exit 0
    ;;
esac
exit 0
FAKECURL
chmod +x "$tmpdir/bin/curl"

# Reset the isolated fixture: only the exact wrapper/example files the guards
# read, never a recursive copy of terraform/ or scripts/ (no provider caches,
# state, or unrelated code). Called before every case.
FW="$tmpdir/scripts/terraform_local.sh"
B="$tmpdir/terraform/bootstrap"
reset_fixture() {
  rm -rf "$tmpdir/terraform" "$tmpdir/scripts" "$tmpdir/docker.log"
  mkdir -p "$B" "$tmpdir/scripts"
  cp "$WRAPPER" "$FW"
  cp "$REPO_ROOT/.gitignore" "$tmpdir/.gitignore"
  for f in local.tfvars.example provider_override.tf.example \
    backend.local.tfbackend.example backend_override.tf.example providers.tf; do
    cp "$BOOTSTRAP_DIR/$f" "$B/$f"
  done
}

# Standard invocation env: isolated HOME, fake docker first on PATH.
FWENV_HOME=HOME=$tmpdir/home
run_fw() {
  # run_fw <wrapper args...>
  env "$FWENV_HOME" PATH="$tmpdir/bin:$PATH" \
    FAKE_DOCKER_LOG="$tmpdir/docker.log" \
    FAKE_STATE_PULL="${FAKE_STATE_PULL:-}" sh "$FW" "$@"
}

# --- 1. Wrapper entry point rejects unknown/forbidden actions and passthrough --

check "no action rejected" fail sh "$WRAPPER"
check "unknown action rejected" fail sh "$WRAPPER" frobnicate
check "destroy rejected" fail sh "$WRAPPER" destroy
check "state-push rejected" fail sh "$WRAPPER" state push
check "force-unlock rejected" fail sh "$WRAPPER" force-unlock
check "raw passthrough args rejected" fail sh "$WRAPPER" init-local -backend=false

# --- 2. Guards reject real AWS endpoints/accounts/config (real entry point) ----

reset_fixture
reject_case "real AWS container endpoint rejected" \
  "container endpoint must be http://localstack:4566" \
  env "$FWENV_HOME" LOCALSTACK_ENDPOINT_CONTAINER=https://s3.us-east-1.amazonaws.com \
  sh "$FW" check

reset_fixture
reject_case "real AWS host endpoint rejected" \
  "host endpoint must be http://localhost:4566" \
  env "$FWENV_HOME" LOCALSTACK_ENDPOINT_HOST=https://sts.amazonaws.com \
  sh "$FW" check

reset_fixture
reject_case "unpinned Terraform image rejected" \
  "must stay pinned to hashicorp/terraform:1.16.1" \
  env "$FWENV_HOME" TERRAFORM_IMAGE=hashicorp/terraform:latest \
  sh "$FW" check

reset_fixture
reject_case "real-looking account 123456789012 rejected" \
  "must pin account_id to 000000000000" \
  env "$FWENV_HOME" PATH="$tmpdir/bin:$PATH" sh -c \
  "sed 's/000000000000/123456789012/' '$B/local.tfvars.example' > '$B/local.tfvars' && sh '$FW' validate"

# --- 3. Config verification guards (defects 1 and cached-backend rule) --------

reset_fixture
# local.tfvars holds only variables and no endpoint; an existing endpoint-free
# vars file plus trusted example configs must be ACCEPTED (fake docker).
cp "$B/local.tfvars.example" "$B/local.tfvars"
check "valid endpoint-free local config accepted (fake docker)" pass run_fw validate
if [ -f "$tmpdir/docker.log" ] && ! grep -q 'TF_VAR' "$tmpdir/docker.log"; then
  ok "validate passes no TF_VAR_* flags to the container"
else
  not_ok "validate passes no TF_VAR_* flags to the container"
fi

reset_fixture
printf 'provider "aws" {\n  region = "us-east-1"\n}\n' > "$B/provider_override.tf"
reject_case "provider override not byte-identical to example rejected" \
  "differs from provider_override.tf.example" \
  run_fw validate

reset_fixture
sed 's/qt-data-shared-000000000000-terraform-state/other-bucket/' \
  "$B/backend.local.tfbackend.example" > "$B/backend.local.tfbackend"
reject_case "mismatched state bucket in backend config rejected" \
  "beyond kms_key_id" \
  run_fw validate

reset_fixture
sed 's|GENERATE-FROM-OUTPUT-state_key_arn|arn:aws:kms:us-east-1:123456789012:key/aaaa|' \
  "$B/backend.local.tfbackend.example" > "$B/backend.local.tfbackend"
reject_case "foreign-account kms_key_id ARN rejected" \
  "must be the placeholder or an arn:aws:kms" \
  run_fw validate

reset_fixture
sed 's|GENERATE-FROM-OUTPUT-state_key_arn|arn:aws:kms:us-east-1:000000000000:key/1234-5678|' \
  "$B/backend.local.tfbackend.example" > "$B/backend.local.tfbackend"
check "exact local account/region kms ARN accepted" pass run_fw validate

reset_fixture
mkdir -p "$B/.terraform"
# Real Terraform 1.16.1 workdir cache schema (backend_state.go): a ROOT
# backend object with type/config, not terraform.backend/backend_config.
printf '{"version":3,"backend":{"type":"s3","config":{"bucket":"my-real-aws-bucket","key":"bootstrap/terraform.tfstate","region":"eu-west-1"}}}\n' \
  > "$B/.terraform/terraform.tfstate"
reject_case "cached AWS S3 backend rejected" \
  "does not match the pinned LocalStack S3 backend target" \
  run_fw validate

reset_fixture
mkdir -p "$B/.terraform"
printf '{"version":3,"backend":{"type":"http","config":{}}}\n' \
  > "$B/.terraform/terraform.tfstate"
reject_case "cached unexpected backend type rejected" \
  "is neither local nor the expected s3" \
  run_fw validate

reset_fixture
mkdir -p "$B/.terraform"
printf '{"version":3,"backend":{"type":"s3","config":{"bucket":"qt-data-shared-000000000000-terraform-state","key":"bootstrap/terraform.tfstate","region":"us-east-1","encrypt":true,"kms_key_id":"arn:aws:kms:us-east-1:000000000000:key/1234-5678","use_lockfile":true,"use_path_style":true,"skip_metadata_api_check":true,"access_key":"test","secret_key":"test","allowed_account_ids":["000000000000"],"endpoints":{"s3":"http://localstack:4566","sts":"http://localstack:4566"}}}}\n' \
  > "$B/.terraform/terraform.tfstate"
check "cached expected LocalStack S3 backend accepted" pass run_fw validate

reset_fixture
mkdir -p "$B/.terraform"
printf '{"version":3,"backend":{"type":"local","config":{}}}\n' \
  > "$B/.terraform/terraform.tfstate"
check "cached local backend accepted" pass run_fw validate

reset_fixture
mkdir -p "$B/.terraform"
printf '{"version":3}\n' > "$B/.terraform/terraform.tfstate"
check "absent backend object (version 3 implied local) accepted" pass run_fw validate

reset_fixture
mkdir -p "$B/.terraform"
printf 'this is not json\n' > "$B/.terraform/terraform.tfstate"
reject_case "malformed cached backend metadata rejected" \
  "malformed, unsupported, or holds legacy" \
  run_fw validate

reset_fixture
mkdir -p "$B/.terraform"
printf '{"version":2,"backend":{"type":"local","config":{}}}\n' \
  > "$B/.terraform/terraform.tfstate"
reject_case "unsupported cache version rejected" \
  "malformed, unsupported, or holds legacy" \
  run_fw validate

reset_fixture
mkdir -p "$B/.terraform"
printf '{"version":3,"terraform":{"backend":"s3","backend_config":{"bucket":"qt-data-shared-000000000000-terraform-state","key":"bootstrap/terraform.tfstate","region":"us-east-1","access_key":"test","secret_key":"test","endpoints":{"s3":"http://localstack:4566","sts":"http://localstack:4566"}}}}\n' \
  > "$B/.terraform/terraform.tfstate"
reject_case "legacy terraform.backend metadata rejected" \
  "malformed, unsupported, or holds legacy" \
  run_fw validate

reset_fixture
mkdir -p "$B/.terraform"
printf '{"version":3,"remote":{"type":"s3"},"state_store":{"type":"s3"}}\n' \
  > "$B/.terraform/terraform.tfstate"
reject_case "legacy remote/state_store metadata rejected" \
  "malformed, unsupported, or holds legacy" \
  run_fw validate

reset_fixture
mkdir -p "$B/.terraform"
printf '{"version":3,"backend":{"type":"s3","config":{"bucket":"qt-data-shared-000000000000-terraform-state","key":"bootstrap/terraform.tfstate","region":"us-east-1","encrypt":true,"kms_key_id":"arn:aws:kms:us-east-1:123456789012:key/aaaa","use_lockfile":true,"use_path_style":true,"skip_metadata_api_check":true,"access_key":"test","secret_key":"test","allowed_account_ids":["000000000000"],"endpoints":{"s3":"http://localstack:4566","sts":"http://localstack:4566"}}}}\n' \
  > "$B/.terraform/terraform.tfstate"
reject_case "cached s3 backend with foreign-account KMS ARN rejected" \
  "does not match the pinned LocalStack S3 backend target" \
  run_fw validate

reset_fixture
mkdir -p "$B/.terraform"
printf '{"version":3,"backend":{"type":"s3","config":{"bucket":"qt-data-shared-000000000000-terraform-state","key":"bootstrap/terraform.tfstate","region":"us-east-1","encrypt":false,"kms_key_id":"arn:aws:kms:us-east-1:000000000000:key/1234-5678","use_lockfile":true,"use_path_style":true,"skip_metadata_api_check":true,"access_key":"test","secret_key":"test","allowed_account_ids":["000000000000"],"endpoints":{"s3":"http://localstack:4566","sts":"http://localstack:4566"}}}}\n' \
  > "$B/.terraform/terraform.tfstate"
reject_case "cached s3 backend with encryption disabled rejected" \
  "does not match the pinned LocalStack S3 backend target" \
  run_fw validate

# --- 3b. Runtime migration fixture: kms_key_id replacement preserves the ----
# ---     template spacing so the generated config still passes setup     ----

# Standard migrate-state fixture: valid local config plus a minimal local
# state (version 4, lineage "test-lineage", serial 7). The fake docker
# `state pull` default answers with the same content, so the migration is a
# no-op on content AND metadata unless a test overrides FAKE_STATE_PULL.
setup_migrate_fixture() {
  reset_fixture
  cp "$B/local.tfvars.example" "$B/local.tfvars"
  cp "$B/backend.local.tfbackend.example" "$B/backend.local.tfbackend"
  chmod 600 "$B/local.tfvars" "$B/backend.local.tfbackend"
  printf '{"version":4,"lineage":"test-lineage","serial":7}\n' > "$B/terraform.tfstate"
  chmod 600 "$B/terraform.tfstate"
}

setup_migrate_fixture
check "migrate-state reaches fake docker with placeholder kms_key_id" pass run_fw migrate-state

# The generated kms_key_id line must keep the template's exact left side
# (whitespace through the equals sign) with only the value replaced.
gen_kms_line=$(sed -n 's/^[[:space:]]*kms_key_id.*$/&/p' "$B/backend.local.tfbackend" | head -1)
exp_kms_line='kms_key_id              = "arn:aws:kms:us-east-1:000000000000:key/11112222-3333-4444-5555-666677778888"'
if [ "$gen_kms_line" = "$exp_kms_line" ]; then
  ok "generated kms_key_id preserves template spacing through equals"
else
  not_ok "generated kms_key_id preserves template spacing through equals (got: $gen_kms_line)"
fi

# The generated config with the real local ARN must still pass the strict
# normalized setup comparison on a subsequent action (fake docker).
check "generated local-ARN backend config still passes setup" pass run_fw plan-check

# Evidence the migration actually reached the fake Docker boundary.
if [ -f "$tmpdir/docker.log" ] && grep -q -- '-migrate-state' "$tmpdir/docker.log"; then
  ok "migrate-state invoked the container with -migrate-state"
else
  not_ok "migrate-state invoked the container with -migrate-state"
fi

# --- 3c. Post-migration snapshot verification (content vs metadata) -----------

# Runs migrate-state with the fake `state pull` answer overridden, so the
# wrapper's post-migration snapshot checks can be exercised without any
# real Terraform/LocalStack runtime. FAKE_STATE_PULL is explicitly unset
# afterwards: prefix assignments on shell function calls persist in POSIX
# shells and would leak into later cases.
run_fw_pull() {
  # run_fw_pull <fake-state-pull-json>
  FAKE_STATE_PULL=$1
  run_fw migrate-state
  rc=$?
  unset FAKE_STATE_PULL
  return $rc
}

# Successful metadata transition with IDENTICAL content (serial 7
# lineage test-lineage -> serial 1 lineage new-lineage-b): the native
# migration may legitimately change lineage/serial. This must reach the
# boundary (exit 0), warn explicitly (no silent acceptance), record both
# before/after metadata, and preserve the pre/post snapshots as the
# recovery baseline.
setup_migrate_fixture
if mig_out=$(run_fw_pull '{"version":4,"lineage":"new-lineage-b","serial":1}' 2>&1); then
  mig_rc=0
else
  mig_rc=$?
fi
if [ "$mig_rc" -eq 0 ]; then
  ok "metadata transition with identical content accepted (exit 0)"
else
  not_ok "metadata transition with identical content accepted (exit $mig_rc, output: $mig_out)"
fi
if printf '%s' "$mig_out" | grep -qF 'WARNING: the native state migration changed lineage and/or serial'; then
  ok "changed metadata produces an explicit warning (no silent acceptance)"
else
  not_ok "changed metadata produces an explicit warning (output: $mig_out)"
fi
if printf '%s' "$mig_out" | grep -qF 'pre-migration lineage=test-lineage serial=7' \
  && printf '%s' "$mig_out" | grep -qF 'post-migration lineage=new-lineage-b serial=1'; then
  ok "both before/after lineage and serial recorded"
else
  not_ok "both before/after lineage and serial recorded (output: $mig_out)"
fi
if printf '%s' "$mig_out" | grep -qF 'recovery baseline' \
  && printf '%s' "$mig_out" | grep -qF 'run plan-check next'; then
  ok "post-migration snapshot declared recovery baseline; plan-check required next"
else
  not_ok "post-migration snapshot declared recovery baseline; plan-check required next (output: $mig_out)"
fi
if ls "$B"/state-premigration-*.tfstate >/dev/null 2>&1 \
  && ls "$B"/state-postmigration-*.tfstate >/dev/null 2>&1; then
  ok "pre/post migration snapshots preserved"
else
  not_ok "pre/post migration snapshots preserved"
fi

# Identical content AND identical metadata stays a quiet success (no
# spurious warning), matching the fake docker default pull answer.
setup_migrate_fixture
if quiet_out=$(run_fw_pull '{"version":4,"lineage":"test-lineage","serial":7}' 2>&1); then
  if printf '%s' "$quiet_out" | grep -qF 'WARNING'; then
    not_ok "unchanged metadata produces no warning"
  else
    ok "unchanged metadata produces no warning"
  fi
else
  not_ok "unchanged metadata produces no warning (nonzero exit)"
fi

# Changed resource/outputs beyond lineage/serial must be rejected.
setup_migrate_fixture
reject_case "post-migration state with changed outputs rejected" \
  "beyond lineage/serial" \
  run_fw_pull '{"version":4,"lineage":"test-lineage","serial":7,"outputs":{"state_key_arn":{"value":"changed"}}}'
setup_migrate_fixture
reject_case "post-migration state with changed resources rejected" \
  "beyond lineage/serial" \
  run_fw_pull '{"version":4,"lineage":"test-lineage","serial":7,"resources":[{"mode":"managed","type":"aws_s3_bucket","name":"x"}]}'

# Malformed snapshot JSON must be rejected.
setup_migrate_fixture
reject_case "malformed post-migration snapshot rejected" \
  "not a valid Terraform state v4 JSON object" \
  run_fw_pull 'this is not json'

# Missing/invalid metadata must be rejected: missing lineage, empty
# lineage, missing serial, negative serial, non-integer serial, and wrong
# state version.
setup_migrate_fixture
reject_case "missing lineage in post-migration snapshot rejected" \
  "not a valid Terraform state v4 JSON object" \
  run_fw_pull '{"version":4,"serial":7}'
setup_migrate_fixture
reject_case "empty lineage string rejected" \
  "not a valid Terraform state v4 JSON object" \
  run_fw_pull '{"version":4,"lineage":"","serial":7}'
setup_migrate_fixture
reject_case "missing serial rejected" \
  "not a valid Terraform state v4 JSON object" \
  run_fw_pull '{"version":4,"lineage":"test-lineage"}'
setup_migrate_fixture
reject_case "negative serial rejected" \
  "not a valid Terraform state v4 JSON object" \
  run_fw_pull '{"version":4,"lineage":"test-lineage","serial":-1}'
setup_migrate_fixture
reject_case "non-integer serial rejected" \
  "not a valid Terraform state v4 JSON object" \
  run_fw_pull '{"version":4,"lineage":"test-lineage","serial":7.5}'
setup_migrate_fixture
reject_case "wrong state version rejected" \
  "not a valid Terraform state v4 JSON object" \
  run_fw_pull '{"version":3,"lineage":"test-lineage","serial":7}'

# A malformed LOCAL state (pre-migration snapshot) must also be rejected:
# valid pull answer, broken source backup.
reset_fixture
cp "$B/local.tfvars.example" "$B/local.tfvars"
cp "$B/backend.local.tfbackend.example" "$B/backend.local.tfbackend"
chmod 600 "$B/local.tfvars" "$B/backend.local.tfbackend"
printf 'not json at all\n' > "$B/terraform.tfstate"
chmod 600 "$B/terraform.tfstate"
reject_case "malformed local pre-migration state rejected" \
  "not a valid Terraform state v4 JSON object" \
  run_fw migrate-state

# --- 3d. Shared backend_override.tf verification at entry (P1 defect) ---------
# A malicious inline real-AWS S3 backend override with no cached metadata
# must be rejected by setup_local_config on EVERY action, including
# init-local, BEFORE any fake docker invocation.

reset_fixture
cp "$B/local.tfvars.example" "$B/local.tfvars"
printf 'terraform {\n  backend "s3" {\n    bucket = "my-real-aws-bucket"\n    region = "eu-west-1"\n  }\n}\n' > "$B/backend_override.tf"
rm -f "$tmpdir/docker.log"
reject_case "init-local rejects untrusted inline real-AWS S3 backend override" \
  "existing backend_override.tf differs from backend_override.tf.example" \
  run_fw init-local
if [ ! -f "$tmpdir/docker.log" ]; then
  ok "untrusted backend override rejected before any docker invocation"
else
  not_ok "untrusted backend override rejected before any docker invocation (docker.log present)"
fi

reset_fixture
cp "$B/local.tfvars.example" "$B/local.tfvars"
cp "$B/backend_override.tf.example" "$B/backend_override.tf"
rm -f "$tmpdir/docker.log"
# Trusted (byte-identical) override AND absent override must both still let
# init-local reach the fake docker boundary (exit 0, init recorded). The
# absent-override path is additionally covered by the migrate-state and
# validate cases above, which run without any backend_override.tf.
if run_fw init-local >/dev/null 2>&1 \
  && [ -f "$tmpdir/docker.log" ] && grep -q '^init$' "$tmpdir/docker.log"; then
  ok "trusted byte-identical backend override reaches fake docker init-local"
else
  not_ok "trusted byte-identical backend override reaches fake docker init-local"
fi

# --- 4. Static wrapper invariants (defects 2 and 3) ---------------------------

if ! grep -q 'TF_EXTRA_ENV' "$WRAPPER"; then
  ok "TF_EXTRA_ENV fully removed from the wrapper"
else
  not_ok "TF_EXTRA_ENV fully removed from the wrapper"
fi

out_ln=$(grep -n 'tf output -raw state_key_arn' "$WRAPPER" | head -1 | cut -d: -f1)
cp_ln=$(grep -n 'cp "$BOOTSTRAP_DIR/backend_override.tf.example" "$BOOTSTRAP_DIR/backend_override.tf"' "$WRAPPER" | head -1 | cut -d: -f1)
if [ -n "$out_ln" ] && [ -n "$cp_ln" ] && [ "$out_ln" -lt "$cp_ln" ]; then
  ok "migrate-state reads state_key_arn before activating backend_override.tf"
else
  not_ok "migrate-state reads state_key_arn before activating backend_override.tf (out=$out_ln cp=$cp_ln)"
fi

if ! grep -qF '${@:2}' "$WRAPPER"; then
  ok "no non-POSIX bash array slicing in the wrapper"
else
  not_ok "no non-POSIX bash array slicing in the wrapper"
fi

# --- 5. Boundary checks on the trusted examples and wrapper --------------------

grep -q 'kms_key_id              = "GENERATE-FROM-OUTPUT-state_key_arn"' \
  "$BOOTSTRAP_DIR/backend.local.tfbackend.example" \
  && ! grep -Eq '^[[:space:]]*kms[[:space:]]*=' "$BOOTSTRAP_DIR/backend.local.tfbackend.example" \
  && ok "backend example uses the real-ARN placeholder and has no KMS endpoint" \
  || not_ok "backend example uses the real-ARN placeholder and has no KMS endpoint"

grep -q 'allowed_account_ids = \[var.account_id\]' "$BOOTSTRAP_DIR/provider_override.tf.example" \
  && grep -q 'allowed_account_ids' "$BOOTSTRAP_DIR/providers.tf" \
  && ok "account guard preserved in providers.tf and the override" \
  || not_ok "account guard preserved in providers.tf and the override"

! grep -Eq -- '-v "[^"]*\.aws' "$WRAPPER" \
  && grep -q 'AWS_ACCESS_KEY_ID=test' "$WRAPPER" \
  && grep -q 'umask 077; exec terraform' "$WRAPPER" \
  && grep -q '\-v "\$BOOTSTRAP_DIR:/work"' "$WRAPPER" \
  && ok "wrapper mounts only terraform/bootstrap, sets explicit dummy creds and in-container umask 077" \
  || not_ok "wrapper mounts only terraform/bootstrap, sets explicit dummy creds and in-container umask 077"

! grep -q 'HOME/.aws/credentials' "$WRAPPER" \
  && grep -Eq '^[[:space:]]*tf validate' "$WRAPPER" \
  && ok "no host credential probing; validate takes no var file" \
  || not_ok "no host credential probing; validate takes no var file"

printf '\n%d passed, %d failed\n' "$count_pass" "$fail_count"
[ "$fail_count" -eq 0 ] || exit 1
