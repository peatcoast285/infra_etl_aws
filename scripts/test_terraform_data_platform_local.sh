#!/bin/sh
# scripts/test_terraform_data_platform_local.sh — runtime guard tests for the
# LocalStack-only data-platform wrapper (task #13). These run WITHOUT
# Docker/Terraform/LocalStack/network: fake docker and curl executables
# stand in for the pinned image and the LocalStack HTTP probes. Every case
# gets a freshly reset isolated fixture tree under $tmpdir; the real repo
# is never written. Style follows scripts/test_terraform_local.sh (task #11).
set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
WRAPPER="$REPO_ROOT/scripts/terraform_data_platform_local.sh"
DP_SRC="$REPO_ROOT/terraform/data-platform"
BOOTSTRAP_SRC="$REPO_ROOT/terraform/bootstrap"
BOOT_ARN='arn:aws:kms:us-east-1:000000000000:key/11112222-3333-4444-5555-666677778888'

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

tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/qt-data-platform-guard-test.XXXXXX")
# Resolve to the physical path: the wrapper computes REPO_ROOT via cd/pwd,
# so mount arguments use the symlink-resolved path (e.g. /private/var/...
# on macOS) and $F-based assertions must compare against the same form.
tmpdir=$(cd "$tmpdir" && pwd -P)
trap 'rm -rf "$tmpdir"' EXIT
mkdir -p "$tmpdir/home" "$tmpdir/bin"

# Fake docker executable: succeeds and records its arguments one per line so
# tests can assert what the wrapper would pass to the real container.
cat > "$tmpdir/bin/docker" <<'FAKE'
#!/bin/sh
if [ -n "${FAKE_DOCKER_LOG:-}" ]; then
  for a in "$@"; do printf '%s\n' "$a" >> "$FAKE_DOCKER_LOG"; done
fi
exit 0
FAKE
chmod +x "$tmpdir/bin/docker"

# Fake curl executable: answers the LocalStack health/STS/bucket probes.
# FAKE_STS_ACCOUNT overrides the reported account (default: fixed local).
cat > "$tmpdir/bin/curl" <<'FAKECURL'
#!/bin/sh
args=""
for a in "$@"; do args="$args $a"; done
case "$args" in
  *_localstack/health*)
    printf '{"services":{"s3":"running"}}\n'
    ;;
  *GetCallerIdentity*)
    printf '<GetCallerIdentityResponse><GetCallerIdentityResult><Account>%s</Account></GetCallerIdentityResult></GetCallerIdentityResponse>\n' "${FAKE_STS_ACCOUNT:-000000000000}"
    ;;
  *)
    exit 0
    ;;
esac
exit 0
FAKECURL
chmod +x "$tmpdir/bin/curl"

# Reset the isolated fixture: only the exact wrapper/example files the guards
# read, plus a generated bootstrap backend.local.tfbackend carrying the
# concrete local KMS ARN (as if bootstrap migrate-state had completed).
FW="$tmpdir/scripts/terraform_data_platform_local.sh"
F="$tmpdir/terraform/data-platform"
BOOT="$tmpdir/terraform/bootstrap"
reset_fixture() {
  rm -rf "$tmpdir/terraform" "$tmpdir/scripts" "$tmpdir/docker.log"
  mkdir -p "$F" "$BOOT" "$tmpdir/scripts"
  cp "$WRAPPER" "$FW"
  cp "$REPO_ROOT/.gitignore" "$tmpdir/.gitignore"
  for f in local.tfvars.example provider_override.tf.example \
    backend.local.tfbackend.example backend_override.tf.example; do
    cp "$DP_SRC/$f" "$F/$f"
  done
  cp "$BOOTSTRAP_SRC/backend.local.tfbackend.example" "$BOOT/backend.local.tfbackend.example"
  sed "s|GENERATE-FROM-OUTPUT-state_key_arn|$BOOT_ARN|" \
    "$BOOT/backend.local.tfbackend.example" > "$BOOT/backend.local.tfbackend"
  chmod 600 "$BOOT/backend.local.tfbackend"
}

# Standard invocation env: isolated HOME/TMPDIR, fake docker+curl on PATH.
run_fw() {
  # run_fw <wrapper args...>
  env HOME=$tmpdir/home TMPDIR=$tmpdir PATH="$tmpdir/bin:$PATH" \
    FAKE_DOCKER_LOG="$tmpdir/docker.log" FAKE_STS_ACCOUNT="${FAKE_STS_ACCOUNT:-}" \
    sh "$FW" "$@"
}

# --- 1. Command boundary: unknown action, extra passthrough arguments ---------

reset_fixture
reject_case "unknown action rejected" "usage:" run_fw frobnicate
reject_case "extra arguments rejected" "takes no additional arguments" \
  run_fw validate -backend=false

# --- 2. Endpoint/image pinning and STS account guards -------------------------

reset_fixture
reject_case "unpinned Terraform image rejected" \
  "must stay pinned to hashicorp/terraform:1.16.1" \
  env HOME=$tmpdir/home PATH="$tmpdir/bin:$PATH" TERRAFORM_IMAGE=hashicorp/terraform:latest \
  sh "$FW" check
reject_case "real AWS container endpoint rejected" \
  "container endpoint must be http://localstack:4566" \
  env HOME=$tmpdir/home PATH="$tmpdir/bin:$PATH" \
  LOCALSTACK_ENDPOINT_CONTAINER=https://s3.us-east-1.amazonaws.com sh "$FW" check
reject_case "real AWS host endpoint rejected" \
  "host endpoint must be http://localhost:4566" \
  env HOME=$tmpdir/home PATH="$tmpdir/bin:$PATH" \
  LOCALSTACK_ENDPOINT_HOST=https://sts.amazonaws.com sh "$FW" check

reset_fixture
reject_case "fake STS account other than 000000000000 rejected" \
  "does not equal the fixed local account 000000000000" \
  env HOME=$tmpdir/home TMPDIR=$tmpdir PATH="$tmpdir/bin:$PATH" \
  FAKE_STS_ACCOUNT=123456789012 sh "$FW" check

# --- 3. Config verification guards (validate path, no LocalStack probe) -------

reset_fixture
printf 'provider "aws" {\n  region = "us-east-1"\n}\n' > "$F/provider_override.tf"
reject_case "edited provider_override.tf rejected" \
  "differs from provider_override.tf.example" run_fw validate

reset_fixture
printf 'terraform {\n  backend "s3" {\n    bucket = "my-real-aws-bucket"\n  }\n}\n' \
  > "$F/backend_override.tf"
reject_case "untrusted backend_override.tf rejected on validate" \
  "differs from backend_override.tf.example" run_fw validate
if [ ! -s "$tmpdir/docker.log" ]; then
  ok "untrusted backend override rejected before any docker invocation"
else
  not_ok "untrusted backend override rejected before any docker invocation (docker.log non-empty)"
fi

reset_fixture
sed 's/^enable_rds_api\(.*\)= false/enable_rds_api\1= true/' \
  "$F/local.tfvars.example" > "$F/local.tfvars"
reject_case "enable_rds_api = true rejected" \
  "enable_rds_api must stay false" run_fw validate

reset_fixture
sed 's/000000000000/123456789012/' "$F/local.tfvars.example" > "$F/local.tfvars"
reject_case "wrong account_id in local.tfvars rejected" \
  "must pin account_id to 000000000000" run_fw validate

reset_fixture
sed 's/= "dev"/= "prod"/' "$F/local.tfvars.example" > "$F/local.tfvars"
reject_case "non-dev environment in local.tfvars rejected" \
  "must pin environment to dev" run_fw validate

# --- 4. Bootstrap-derived backend config guards --------------------------------

reset_fixture
cp "$BOOT/backend.local.tfbackend.example" "$BOOT/backend.local.tfbackend"
reject_case "bootstrap backend still holding placeholder rejected" \
  "still holds the kms_key_id placeholder" run_fw validate

reset_fixture
sed 's/qt-data-shared-000000000000-terraform-state/other-bucket/' \
  "$BOOT/backend.local.tfbackend.example" > "$BOOT/backend.local.tfbackend"
reject_case "bootstrap backend differing beyond kms_key_id rejected" \
  "differs from its trusted example beyond kms_key_id" run_fw validate

# --- 5. Competing local state and cached backend metadata ----------------------

reset_fixture
printf '{"version":4,"lineage":"x","serial":1}\n' > "$F/terraform.tfstate"
reject_case "competing local terraform.tfstate rejected" \
  "competing local terraform.tfstate" run_fw validate

reset_fixture
mkdir -p "$F/.terraform"
printf '{"version":3,"backend":{"type":"local","config":{}}}\n' \
  > "$F/.terraform/terraform.tfstate"
reject_case "cached local backend rejected" \
  "a cached local backend is rejected" run_fw validate

reset_fixture
mkdir -p "$F/.terraform"
printf '{"version":3,"backend":{"type":"s3","config":{"bucket":"qt-data-shared-000000000000-terraform-state","key":"dev/wrong/terraform.tfstate","region":"us-east-1","encrypt":true,"kms_key_id":"%s","use_lockfile":true,"use_path_style":true,"skip_metadata_api_check":true,"access_key":"test","secret_key":"test","allowed_account_ids":["000000000000"],"endpoints":{"s3":"http://localstack:4566","sts":"http://localstack:4566"}}}}\n' \
  "$BOOT_ARN" > "$F/.terraform/terraform.tfstate"
reject_case "cached s3 backend with wrong key rejected" \
  "does not match the pinned LocalStack S3 backend target" run_fw validate

# --- 6. Apply gate: saved-plan digest provenance --------------------------------

reset_fixture
reject_case "apply without saved plan rejected" \
  "no saved plan data-platform-local.tfplan" run_fw apply

reset_fixture
printf 'fake plan bytes\n' > "$F/data-platform-local.tfplan"
reject_case "apply without .sha256 rejected" \
  "the saved plan is unsigned" run_fw apply

reset_fixture
printf 'fake plan bytes\n' > "$F/data-platform-local.tfplan"
printf '0000000000000000000000000000000000000000000000000000000000000000  data-platform-local.tfplan\n' \
  > "$F/data-platform-local.tfplan.sha256"
reject_case "apply with mismatched digest rejected" \
  "saved plan digest mismatch" run_fw apply

# --- 7. Positive path: validate passes and the container boundary is exact ----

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
  && grep -qxF "$F:/work" "$tmpdir/docker.log"; then
  ok "fake docker receives pinned image, qt-data network, dummy creds, data-platform mount"
else
  not_ok "fake docker receives pinned image, qt-data network, dummy creds, data-platform mount"
fi
if [ -f "$tmpdir/docker.log" ] && ! grep -q 'terraform/bootstrap' "$tmpdir/docker.log"; then
  ok "only terraform/data-platform is mounted (no bootstrap path in docker args)"
else
  not_ok "only terraform/data-platform is mounted (no bootstrap path in docker args)"
fi

printf '\n%d passed, %d failed\n' "$count_pass" "$fail_count"
[ "$fail_count" -eq 0 ] || exit 1
