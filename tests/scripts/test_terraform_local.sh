#!/bin/sh
# tests/scripts/test_terraform_local.sh [root] — runtime guard tests for the
# LocalStack-only Terraform wrapper scripts/terraform_local.sh (tasks #11-#13).
# With no argument every root (bootstrap, foundation, data-platform) is
# exercised; `make terraform-<root>-local-guard` runs a single root. These run
# WITHOUT Docker/Terraform/LocalStack/network: fake docker and curl
# executables stand in for the pinned image and the LocalStack HTTP probes.
# Every case gets a freshly reset isolated fixture tree under $tmpdir; the
# real repo is never written and cases never share state.
set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
WRAPPER="$REPO_ROOT/scripts/terraform_local.sh"
BOOT_ARN='arn:aws:kms:us-east-1:000000000000:key/11112222-3333-4444-5555-666677778888'

count_pass=0
fail_count=0
tag=""

ok() {
  count_pass=$((count_pass + 1))
  printf 'ok   [%s] %s\n' "$tag" "$1"
}
not_ok() {
  fail_count=$((fail_count + 1))
  printf 'FAIL [%s] %s\n' "$tag" "$1"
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

# Asserts the wrapper rejects with a specific guard message (grep -F) and a
# nonzero exit. POSIX-clean: callers pass env/sh explicitly as the command.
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
# Resolve to the physical path: the wrapper computes REPO_ROOT via cd/pwd,
# so mount arguments use the symlink-resolved path (e.g. /private/var/...
# on macOS) and $D-based assertions must compare against the same form.
tmpdir=$(cd "$tmpdir" && pwd -P)
trap 'rm -rf "$tmpdir"' EXIT
mkdir -p "$tmpdir/home" "$tmpdir/bin"

# Fake docker executable: succeeds and records its arguments one per line so
# tests can assert what the wrapper would pass to the real container. It also
# answers the one output the bootstrap migrate-state action reads
# (state_key_arn) with a fixed local-account ARN, and `state pull` with
# $FAKE_STATE_PULL when set, so the migration path can be exercised end-to-end
# without Terraform (metadata transition, content drift, malformed JSON).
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

# Fake curl executable: answers the LocalStack health/STS/bucket/versions
# probes. FAKE_STS_ACCOUNT overrides the reported account (default: fixed
# local).
cat > "$tmpdir/bin/curl" <<'FAKECURL'
#!/bin/sh
args=""
for a in "$@"; do args="$args $a"; done
[ -z "${FAKE_CURL_LOG:-}" ] || printf '%s\n' "$args" >> "$FAKE_CURL_LOG"
case "$args" in
  *Action=GetRole*)
    [ -z "${FAKE_ROLE_MISSING:-}" ] || exit 22
    ;;
  *_localstack/health*)
    printf '{"services":{"s3":"running"}}\n'
    ;;
  *GetCallerIdentity*)
    printf '<GetCallerIdentityResponse><GetCallerIdentityResult><Account>%s</Account></GetCallerIdentityResult></GetCallerIdentityResponse>\n' "${FAKE_STS_ACCOUNT:-000000000000}"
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

FW="$tmpdir/scripts/terraform_local.sh"
BOOT="$tmpdir/terraform/bootstrap"

# Reset the isolated fixture for $R: only the exact wrapper/example files the
# guards read, never a recursive copy of terraform/ or scripts/ (no provider
# caches, state, or unrelated code). Non-bootstrap roots also get a generated
# bootstrap backend.local.tfbackend carrying the concrete local KMS ARN (as if
# bootstrap migrate-state had completed). Called before every case.
reset_fixture() {
  rm -rf "$tmpdir/terraform" "$tmpdir/scripts" "$tmpdir/docker.log"
  mkdir -p "$D" "$BOOT" "$tmpdir/scripts"
  cp "$WRAPPER" "$FW"
  cp "$REPO_ROOT/.gitignore" "$tmpdir/.gitignore"
  for f in local.tfvars.example provider_override.tf.example \
    backend.local.tfbackend.example backend_override.tf.example providers.tf; do
    cp "$REPO_ROOT/terraform/$R/$f" "$D/$f"
  done
  if [ "$R" != bootstrap ]; then
    cp "$REPO_ROOT/terraform/bootstrap/backend.local.tfbackend.example" "$BOOT/backend.local.tfbackend.example"
    sed "s|GENERATE-FROM-OUTPUT-state_key_arn|$BOOT_ARN|" \
      "$BOOT/backend.local.tfbackend.example" > "$BOOT/backend.local.tfbackend"
    chmod 600 "$BOOT/backend.local.tfbackend"
  fi
}

# Standard invocation: isolated HOME/TMPDIR, fake docker+curl first on PATH,
# wrapper root prepended. run_fw <action> [args...]
run_fw() {
  env HOME=$tmpdir/home TMPDIR=$tmpdir PATH="$tmpdir/bin:$PATH" \
    FAKE_DOCKER_LOG="$tmpdir/docker.log" FAKE_STS_ACCOUNT="${FAKE_STS_ACCOUNT:-}" \
    FAKE_STATE_PULL="${FAKE_STATE_PULL:-}" FAKE_CURL_LOG="${FAKE_CURL_LOG:-}" \
    FAKE_ROLE_MISSING="${FAKE_ROLE_MISSING:-}" sh "$FW" "$R" "$@"
}
# Same, but with a custom environment: run_env <VAR=val...> -- <action> ...
FWENV_HOME=HOME=$tmpdir/home

# A cached .terraform/terraform.tfstate holding an s3 backend for key $1,
# kms_key_id $2, encrypt $3.
cached_s3() {
  mkdir -p "$D/.terraform"
  printf '{"version":3,"backend":{"type":"s3","config":{"bucket":"qt-data-shared-000000000000-terraform-state","key":"%s","region":"us-east-1","encrypt":%s,"kms_key_id":"%s","use_lockfile":true,"use_path_style":true,"skip_metadata_api_check":true,"access_key":"test","secret_key":"test","allowed_account_ids":["000000000000"],"endpoints":{"s3":"http://localstack:4566","sts":"http://localstack:4566"}}}}\n' \
    "$1" "$3" "$2" > "$D/.terraform/terraform.tfstate"
}

# Runs migrate-state with the fake `state pull` answer overridden, so the
# wrapper's post-migration snapshot checks can be exercised without any real
# Terraform/LocalStack runtime. FAKE_STATE_PULL is explicitly unset afterwards:
# prefix assignments on shell function calls persist in POSIX shells and
# would leak into later cases.
run_fw_pull() {
  # run_fw_pull <fake-state-pull-json>
  FAKE_STATE_PULL=$1
  run_fw migrate-state
  rc=$?
  unset FAKE_STATE_PULL
  return $rc
}

# Standard migrate-state fixture: valid local config plus a minimal local
# state (version 4, lineage "test-lineage", serial 7). The fake docker
# `state pull` default answers with the same content, so the migration is a
# no-op on content AND metadata unless a test overrides FAKE_STATE_PULL.
setup_migrate_fixture() {
  reset_fixture
  cp "$D/local.tfvars.example" "$D/local.tfvars"
  cp "$D/backend.local.tfbackend.example" "$D/backend.local.tfbackend"
  chmod 600 "$D/local.tfvars" "$D/backend.local.tfbackend"
  printf '{"version":4,"lineage":"test-lineage","serial":7}\n' > "$D/terraform.tfstate"
  chmod 600 "$D/terraform.tfstate"
}

suite() {
  R=$1
  tag=$R
  D="$tmpdir/terraform/$R"
  before=$count_pass
  # init action differs: bootstrap has a local-state phase.
  INIT=init
  PH=GENERATE-FROM-BOOTSTRAP-LOCAL-BACKEND-CONFIG-state_key_arn
  FLAG=enable_budgets_api
  STATE_KEY="dev/$R/terraform.tfstate"
  KMS_OK=$BOOT_ARN
  case "$R" in
    bootstrap) INIT=init-local; PH=GENERATE-FROM-OUTPUT-state_key_arn; KMS_OK=$PH; STATE_KEY=bootstrap/terraform.tfstate ;;
    data-platform) FLAG=enable_rds_api ;;
  esac

  # --- 1. Command boundary: unknown/forbidden actions and passthrough ---------

  check "no root/action rejected" fail sh "$WRAPPER"
  check "unknown root rejected" fail sh "$WRAPPER" frobnicate check
  check "no action rejected" fail sh "$WRAPPER" "$R"
  reset_fixture
  reject_case "unknown action rejected" "usage:" run_fw frobnicate
  check "destroy rejected" fail sh "$WRAPPER" "$R" destroy
  check "state-push rejected" fail sh "$WRAPPER" "$R" state push
  check "force-unlock rejected" fail sh "$WRAPPER" "$R" force-unlock
  check "raw passthrough args rejected" fail sh "$WRAPPER" "$R" "$INIT" -backend=false
  reject_case "extra arguments rejected" "takes no additional arguments" \
    run_fw validate -backend=false

  # --- 2. Endpoint/image pinning and STS account guards -----------------------

  reset_fixture
  reject_case "real AWS container endpoint rejected" \
    "container endpoint must be http://localstack:4566" \
    env "$FWENV_HOME" PATH="$tmpdir/bin:$PATH" \
    LOCALSTACK_ENDPOINT_CONTAINER=https://s3.us-east-1.amazonaws.com sh "$FW" "$R" check
  reject_case "real AWS host endpoint rejected" \
    "host endpoint must be http://localhost:4566" \
    env "$FWENV_HOME" PATH="$tmpdir/bin:$PATH" \
    LOCALSTACK_ENDPOINT_HOST=https://sts.amazonaws.com sh "$FW" "$R" check
  reject_case "unpinned Terraform image rejected" \
    "must stay pinned to hashicorp/terraform:1.16.1" \
    env "$FWENV_HOME" PATH="$tmpdir/bin:$PATH" TERRAFORM_IMAGE=hashicorp/terraform:latest \
    sh "$FW" "$R" check
  reject_case "fake STS account other than 000000000000 rejected" \
    "does not equal the fixed local account 000000000000" \
    env "$FWENV_HOME" TMPDIR="$tmpdir" PATH="$tmpdir/bin:$PATH" \
    FAKE_STS_ACCOUNT=123456789012 sh "$FW" "$R" check

  # --- 3. Local config verification guards (validate path, no LocalStack) -----

  reset_fixture
  cp "$D/local.tfvars.example" "$D/local.tfvars"
  check "valid endpoint-free local config accepted (fake docker)" pass run_fw validate
  if [ -f "$tmpdir/docker.log" ] && ! grep -q 'TF_VAR' "$tmpdir/docker.log"; then
    ok "validate passes no TF_VAR_* flags to the container"
  else
    not_ok "validate passes no TF_VAR_* flags to the container"
  fi

  reset_fixture
  printf 'provider "aws" {\n  region = "us-east-1"\n}\n' > "$D/provider_override.tf"
  reject_case "provider override not byte-identical to example rejected" \
    "differs from provider_override.tf.example" run_fw validate

  reset_fixture
  sed 's/000000000000/123456789012/' "$D/local.tfvars.example" > "$D/local.tfvars"
  reject_case "real-looking account 123456789012 rejected" \
    "must pin account_id to 000000000000" run_fw validate

  if [ "$R" != bootstrap ]; then
    reset_fixture
    sed "s/^$FLAG\(.*\)= false/$FLAG\1= true/" \
      "$D/local.tfvars.example" > "$D/local.tfvars"
    reject_case "$FLAG = true rejected" "$FLAG must stay false" run_fw validate

    reset_fixture
    sed 's/= "dev"/= "prod"/' "$D/local.tfvars.example" > "$D/local.tfvars"
    reject_case "non-dev environment in local.tfvars rejected" \
      "must pin environment to dev" run_fw validate
  fi

  # --- 3a. Backend override / backend config guards ----------------------------

  # A malicious inline real-AWS S3 backend override with no cached metadata
  # must be rejected by setup_local_config on EVERY action (validate and the
  # init action), BEFORE any fake docker invocation.
  for act in validate "$INIT"; do
    reset_fixture
    cp "$D/local.tfvars.example" "$D/local.tfvars"
    printf 'terraform {\n  backend "s3" {\n    bucket = "my-real-aws-bucket"\n    region = "eu-west-1"\n  }\n}\n' > "$D/backend_override.tf"
    reject_case "$act rejects untrusted inline real-AWS S3 backend override" \
      "differs from backend_override.tf.example" run_fw "$act"
    if [ ! -s "$tmpdir/docker.log" ]; then
      ok "untrusted backend override rejected before any docker invocation ($act)"
    else
      not_ok "untrusted backend override rejected before any docker invocation ($act)"
    fi
  done

  reset_fixture
  cp "$D/local.tfvars.example" "$D/local.tfvars"
  cp "$D/backend_override.tf.example" "$D/backend_override.tf"
  # Trusted (byte-identical) override AND absent override must both still let
  # the init action reach the fake docker boundary (exit 0, init recorded).
  if run_fw "$INIT" >/dev/null 2>&1 \
    && [ -f "$tmpdir/docker.log" ] && grep -q '^init$' "$tmpdir/docker.log"; then
    ok "trusted byte-identical backend override reaches fake docker $INIT"
  else
    not_ok "trusted byte-identical backend override reaches fake docker $INIT"
  fi

  # An edited existing backend config must fail the normalized comparison
  # (non-bootstrap roots carry the accepted bootstrap ARN already).
  reset_fixture
  sed -e 's/qt-data-shared-000000000000-terraform-state/other-bucket/' \
    -e "s|$PH|$KMS_OK|" "$D/backend.local.tfbackend.example" > "$D/backend.local.tfbackend"
  reject_case "mismatched state bucket in backend config rejected" \
    "beyond kms_key_id" run_fw validate

  if [ "$R" = bootstrap ]; then
    reset_fixture
    sed 's|GENERATE-FROM-OUTPUT-state_key_arn|arn:aws:kms:us-east-1:123456789012:key/aaaa|' \
      "$D/backend.local.tfbackend.example" > "$D/backend.local.tfbackend"
    reject_case "foreign-account kms_key_id ARN rejected" \
      "must be the placeholder or an arn:aws:kms" run_fw validate

    reset_fixture
    sed 's|GENERATE-FROM-OUTPUT-state_key_arn|arn:aws:kms:us-east-1:000000000000:key/1234-5678|' \
      "$D/backend.local.tfbackend.example" > "$D/backend.local.tfbackend"
    check "exact local account/region kms ARN accepted" pass run_fw validate
  else
    # Bootstrap-derived backend config guards: the foundation/data-platform
    # backend KMS ARN comes only from the accepted bootstrap backend config.
    reset_fixture
    cp "$BOOT/backend.local.tfbackend.example" "$BOOT/backend.local.tfbackend"
    reject_case "bootstrap backend still holding placeholder rejected" \
      "still holds the kms_key_id placeholder" run_fw validate

    reset_fixture
    sed 's/qt-data-shared-000000000000-terraform-state/other-bucket/' \
      "$BOOT/backend.local.tfbackend.example" > "$BOOT/backend.local.tfbackend"
    reject_case "bootstrap backend differing beyond kms_key_id rejected" \
      "differs from its trusted example beyond kms_key_id" run_fw validate

    # An existing backend config must carry exactly the accepted bootstrap ARN.
    reset_fixture
    sed "s|$PH|arn:aws:kms:us-east-1:000000000000:key/aaaa|" \
      "$D/backend.local.tfbackend.example" > "$D/backend.local.tfbackend"
    reject_case "backend kms_key_id differing from the bootstrap ARN rejected" \
      "does not equal the accepted bootstrap state key ARN" run_fw validate

    # Competing local state is rejected, never auto-migrated.
    reset_fixture
    printf '{"version":4,"lineage":"x","serial":1}\n' > "$D/terraform.tfstate"
    reject_case "competing local terraform.tfstate rejected" \
      "competing local terraform.tfstate" run_fw validate
  fi

  # --- 3b. Cached .terraform backend metadata -----------------------------------

  reset_fixture
  mkdir -p "$D/.terraform"
  printf '{"version":3,"backend":{"type":"s3","config":{"bucket":"my-real-aws-bucket","key":"%s","region":"eu-west-1"}}}\n' \
    "$STATE_KEY" > "$D/.terraform/terraform.tfstate"
  reject_case "cached AWS S3 backend rejected" \
    "does not match the pinned LocalStack S3 backend target" run_fw validate

  reset_fixture
  cached_s3 dev/wrong/terraform.tfstate "$BOOT_ARN" true
  reject_case "cached s3 backend with wrong key rejected" \
    "does not match the pinned LocalStack S3 backend target" run_fw validate

  reset_fixture
  mkdir -p "$D/.terraform"
  printf '{"version":3,"backend":{"type":"http","config":{}}}\n' > "$D/.terraform/terraform.tfstate"
  reject_case "cached unexpected backend type rejected" \
    "is not an expected pinned s3" run_fw validate

  reset_fixture
  cached_s3 "$STATE_KEY" arn:aws:kms:us-east-1:000000000000:key/1234-5678 true
  check "cached expected LocalStack S3 backend accepted" pass run_fw validate

  reset_fixture
  mkdir -p "$D/.terraform"
  printf '{"version":3,"backend":{"type":"local","config":{}}}\n' > "$D/.terraform/terraform.tfstate"
  if [ "$R" = bootstrap ]; then
    check "cached local backend accepted" pass run_fw validate
  else
    reject_case "cached local backend rejected (no silent migration path)" \
      "a cached local backend is rejected" run_fw validate
  fi

  reset_fixture
  mkdir -p "$D/.terraform"
  printf '{"version":3}\n' > "$D/.terraform/terraform.tfstate"
  if [ "$R" = bootstrap ]; then
    check "absent backend object (version 3 implied local) accepted" pass run_fw validate
  else
    reject_case "absent backend object rejected" "is not an expected pinned s3" run_fw validate
  fi

  reset_fixture
  mkdir -p "$D/.terraform"
  printf 'this is not json\n' > "$D/.terraform/terraform.tfstate"
  reject_case "malformed cached backend metadata rejected" \
    "malformed, unsupported, or holds legacy" run_fw validate

  reset_fixture
  mkdir -p "$D/.terraform"
  printf '{"version":2,"backend":{"type":"local","config":{}}}\n' > "$D/.terraform/terraform.tfstate"
  reject_case "unsupported cache version rejected" \
    "malformed, unsupported, or holds legacy" run_fw validate

  reset_fixture
  mkdir -p "$D/.terraform"
  printf '{"version":3,"terraform":{"backend":"s3","backend_config":{"bucket":"qt-data-shared-000000000000-terraform-state","key":"%s","region":"us-east-1","access_key":"test","secret_key":"test","endpoints":{"s3":"http://localstack:4566","sts":"http://localstack:4566"}}}}\n' \
    "$STATE_KEY" > "$D/.terraform/terraform.tfstate"
  reject_case "legacy terraform.backend metadata rejected" \
    "malformed, unsupported, or holds legacy" run_fw validate

  reset_fixture
  mkdir -p "$D/.terraform"
  printf '{"version":3,"remote":{"type":"s3"},"state_store":{"type":"s3"}}\n' > "$D/.terraform/terraform.tfstate"
  reject_case "legacy remote/state_store metadata rejected" \
    "malformed, unsupported, or holds legacy" run_fw validate

  reset_fixture
  cached_s3 "$STATE_KEY" arn:aws:kms:us-east-1:123456789012:key/aaaa true
  reject_case "cached s3 backend with foreign-account KMS ARN rejected" \
    "does not match the pinned LocalStack S3 backend target" run_fw validate

  reset_fixture
  cached_s3 "$STATE_KEY" arn:aws:kms:us-east-1:000000000000:key/1234-5678 false
  reject_case "cached s3 backend with encryption disabled rejected" \
    "does not match the pinned LocalStack S3 backend target" run_fw validate

  # --- 4. Apply gate (foundation/data-platform: saved-plan requirement) --------

  if [ "$R" != bootstrap ]; then
    reset_fixture
    reject_case "apply without saved plan rejected" \
      "no saved plan $R-local.tfplan" run_fw apply
  fi

  # --- 5. Bootstrap migrate-state (kms ARN, snapshots, lineage/serial) ----------

  if [ "$R" = bootstrap ]; then
    setup_migrate_fixture
    check "migrate-state reaches fake docker with placeholder kms_key_id" pass run_fw migrate-state

    # The generated kms_key_id line must keep the template's exact left side
    # (whitespace through the equals sign) with only the value replaced.
    gen_kms_line=$(sed -n 's/^[[:space:]]*kms_key_id.*$/&/p' "$D/backend.local.tfbackend" | head -1)
    exp_kms_line='kms_key_id              = "arn:aws:kms:us-east-1:000000000000:key/11112222-3333-4444-5555-666677778888"'
    if [ "$gen_kms_line" = "$exp_kms_line" ]; then
      ok "generated kms_key_id preserves template spacing through equals"
    else
      not_ok "generated kms_key_id preserves template spacing through equals (got: $gen_kms_line)"
    fi

    # The generated config with the real local ARN must still pass the strict
    # normalized setup comparison on a subsequent action (fake docker).
    check "generated local-ARN backend config still passes setup" pass run_fw plan-check

    if [ -f "$tmpdir/docker.log" ] && grep -q -- '-migrate-state' "$tmpdir/docker.log"; then
      ok "migrate-state invoked the container with -migrate-state"
    else
      not_ok "migrate-state invoked the container with -migrate-state"
    fi

    # Successful metadata transition with IDENTICAL content (serial 7 lineage
    # test-lineage -> serial 1 lineage new-lineage-b): the native migration
    # may legitimately change lineage/serial. This must reach the boundary
    # (exit 0), warn explicitly (no silent acceptance), record both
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
    if ls "$D"/state-premigration-*.tfstate >/dev/null 2>&1 \
      && ls "$D"/state-postmigration-*.tfstate >/dev/null 2>&1; then
      ok "pre/post migration snapshots preserved"
    else
      not_ok "pre/post migration snapshots preserved"
    fi

    # Identical content AND identical metadata stays a quiet success.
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

    # Malformed snapshot JSON and missing/invalid metadata must be rejected:
    # malformed JSON, missing lineage, empty lineage, missing serial, negative
    # serial, non-integer serial, and wrong state version.
    for bad in 'this is not json' '{"version":4,"serial":7}' \
      '{"version":4,"lineage":"","serial":7}' '{"version":4,"lineage":"test-lineage"}' \
      '{"version":4,"lineage":"test-lineage","serial":-1}' \
      '{"version":4,"lineage":"test-lineage","serial":7.5}' \
      '{"version":3,"lineage":"test-lineage","serial":7}'; do
      setup_migrate_fixture
      reject_case "invalid post-migration snapshot rejected: $bad" \
        "not a valid Terraform state v4 JSON object" run_fw_pull "$bad"
    done

    # A malformed LOCAL state (pre-migration snapshot) must also be rejected:
    # valid pull answer, broken source backup.
    setup_migrate_fixture
    printf 'not json at all\n' > "$D/terraform.tfstate"
    reject_case "malformed local pre-migration state rejected" \
      "not a valid Terraform state v4 JSON object" run_fw migrate-state

    out_ln=$(grep -n 'tf output -raw state_key_arn' "$WRAPPER" | head -1 | cut -d: -f1)
    cp_ln=$(grep -n 'materialize "$DIR/backend_override.tf"' "$WRAPPER" | tail -1 | cut -d: -f1)
    if [ -n "$out_ln" ] && [ -n "$cp_ln" ] && [ "$out_ln" -lt "$cp_ln" ]; then
      ok "migrate-state reads state_key_arn before activating backend_override.tf"
    else
      not_ok "migrate-state reads state_key_arn before activating backend_override.tf (out=$out_ln cp=$cp_ln)"
    fi
  fi

  # --- 6. Positive path: validate passes and the container boundary is exact ----

  reset_fixture
  if val_out=$(run_fw validate 2>&1); then
    ok "validate passes with trusted files (fake docker)"
  else
    not_ok "validate passes with trusted files (exit $?, output: $val_out)"
  fi
  if [ -f "$tmpdir/docker.log" ] \
    && grep -qx 'hashicorp/terraform:1.16.1' "$tmpdir/docker.log" \
    && grep -qx -- '--network' "$tmpdir/docker.log" \
    && grep -qx 'qt-data' "$tmpdir/docker.log" \
    && grep -qx 'AWS_ACCESS_KEY_ID=test' "$tmpdir/docker.log" \
    && grep -qx 'AWS_SECRET_ACCESS_KEY=test' "$tmpdir/docker.log" \
    && grep -qxF "$D:/work" "$tmpdir/docker.log"; then
    ok "fake docker receives pinned image, qt-data network, dummy creds, $R mount"
  else
    not_ok "fake docker receives pinned image, qt-data network, dummy creds, $R mount"
  fi
  if [ -f "$tmpdir/docker.log" ] && [ "$(grep 'terraform/' "$tmpdir/docker.log" | sort -u | wc -l)" -eq 1 ]; then
    ok "only terraform/$R is mounted (no other terraform path in docker args)"
  else
    not_ok "only terraform/$R is mounted (no other terraform path in docker args)"
  fi

  # --- 7. Static invariants on the trusted examples and wrapper ----------------

  if ! grep -q 'TF_EXTRA_ENV' "$WRAPPER"; then
    ok "TF_EXTRA_ENV fully removed from the wrapper"
  else
    not_ok "TF_EXTRA_ENV fully removed from the wrapper"
  fi

  if ! grep -qF '${@:2}' "$WRAPPER"; then
    ok "no non-POSIX bash array slicing in the wrapper"
  else
    not_ok "no non-POSIX bash array slicing in the wrapper"
  fi

  S="$REPO_ROOT/terraform/$R"
  grep -q "kms_key_id[[:space:]]*= \"$PH\"" "$S/backend.local.tfbackend.example" \
    && ! grep -Eq '^[[:space:]]*kms[[:space:]]*=' "$S/backend.local.tfbackend.example" \
    && ok "backend example uses the real-ARN placeholder and has no KMS endpoint" \
    || not_ok "backend example uses the real-ARN placeholder and has no KMS endpoint"

  grep -q 'allowed_account_ids = \[var.account_id\]' "$S/provider_override.tf.example" \
    && grep -q 'allowed_account_ids' "$S/providers.tf" \
    && ok "account guard preserved in providers.tf and the override" \
    || not_ok "account guard preserved in providers.tf and the override"

  ! grep -Eq -- '-v "[^"]*\.aws' "$WRAPPER" \
    && grep -q 'AWS_ACCESS_KEY_ID=test' "$WRAPPER" \
    && grep -q 'umask 077; exec terraform' "$WRAPPER" \
    && grep -q '\-v "\$DIR:/work"' "$WRAPPER" \
    && ok "wrapper mounts only terraform/<root>, sets explicit dummy creds and in-container umask 077" \
    || not_ok "wrapper mounts only terraform/<root>, sets explicit dummy creds and in-container umask 077"

  ! grep -q 'HOME/.aws/credentials' "$WRAPPER" \
    && grep -Eq '^[[:space:]]*tf validate' "$WRAPPER" \
    && ok "no host credential probing; validate takes no var file" \
    || not_ok "no host credential probing; validate takes no var file"

  if [ "$R" = data-platform ]; then
    # The provider endpoints, the wrapper's saved-plan allowlist and the
    # LocalStack SERVICES list must stay in step (EKS added in task #14).
    ep_list=$(sed -n '/^  endpoints {/,/^  }/p' "$S/provider_override.tf.example" \
      | sed -n 's/^[[:space:]]*\([a-z0-9]*\)[[:space:]]*=.*/\1/p' | tr '\n' ' ')
    [ "$ep_list" = "ec2 eks iam kms s3 secretsmanager sts " ] \
      && grep -qF "ENDPOINTS='[\"ec2\",\"eks\",\"iam\",\"kms\",\"s3\",\"secretsmanager\",\"sts\"]'" "$WRAPPER" \
      && ok "data-platform provider endpoints and wrapper allowlist match (seven, incl. eks)" \
      || not_ok "data-platform provider endpoints and wrapper allowlist match (got: $ep_list)"
    grep -q 'SERVICES: .*,eks$' "$REPO_ROOT/local/compose.yaml" \
      && ok "LocalStack SERVICES includes eks" \
      || not_ok "LocalStack SERVICES includes eks"
    # The local admin role ensure step: idempotent, LocalStack host endpoint
    # only, fixed account only.
    reset_fixture
    : > "$tmpdir/curl.log"
    if FAKE_CURL_LOG="$tmpdir/curl.log" run_fw plan-check >/dev/null 2>&1 \
      && grep -q 'Action=GetRole.*RoleName=qt-data-local-admin' "$tmpdir/curl.log" \
      && ! grep -q 'Action=CreateRole' "$tmpdir/curl.log"; then
      ok "existing admin role is a no-op (GetRole only)"
    else
      not_ok "existing admin role is a no-op (GetRole only)"
    fi
    reset_fixture
    : > "$tmpdir/curl.log"
    if FAKE_ROLE_MISSING=1 FAKE_CURL_LOG="$tmpdir/curl.log" run_fw plan-check >/dev/null 2>&1 \
      && grep -q 'Action=CreateRole.*RoleName=qt-data-local-admin' "$tmpdir/curl.log" \
      && ! grep 'Action=' "$tmpdir/curl.log" | grep -v 'http://localhost:4566/' | grep -q 'Action=\(Get\|Create\)Role'; then
      ok "missing admin role is created through the LocalStack endpoint only"
    else
      not_ok "missing admin role is created through the LocalStack endpoint only"
    fi
    reset_fixture
    cp "$D/local.tfvars.example" "$D/local.tfvars"
    sed -i.bak 's|role/qt-data-local-admin|role/x|; s|iam::000000000000:role|iam::123456789012:role|' "$D/local.tfvars"
    rm -f "$D/local.tfvars.bak"
    reject_case "admin_role_arn outside the local account rejected" \
      "admin_role_arn must be arn:aws:iam::000000000000:role/" run_fw plan-check
    grep -q '^enable_node_launch_template *= false$' "$S/local.tfvars.example" \
      && ok "local.tfvars.example keeps enable_node_launch_template false (emulator limitation)" \
      || not_ok "local.tfvars.example keeps enable_node_launch_template false (emulator limitation)"
  fi

  printf '== %s: %d cases passed\n' "$R" "$((count_pass - before))"
}

if [ $# -gt 0 ]; then
  suite "$1"
else
  for r in bootstrap foundation data-platform; do suite "$r"; done
fi

printf '\n%d passed, %d failed\n' "$count_pass" "$fail_count"
[ "$fail_count" -eq 0 ] || exit 1
