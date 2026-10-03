#!/bin/sh
# tests/invalid_inputs.sh — native Terraform CLI harness for mandatory
# budget input rejection (task #12).
#
# Purpose: prove that terraform/foundation rejects missing or malformed
# mandatory budget inputs BEFORE any run-level assertion, using only native
# `terraform test` with the mocked AWS provider. No network, no real AWS, no
# LocalStack, no backend, no state, no raw plan against AWS, no TF_VAR_*
# fallback for the mandatory budget inputs.
#
# Usage (primary controller, inside the pinned Terraform 1.16.1 /
# provider AWS 6.66.0 image):
#
#   cd terraform/foundation
#   terraform init -backend=false
#   sh tests/invalid_inputs.sh
#
# Six cases (both environments each):
#   1. missing budget_amount             -> expect exact "No value for
#                                           required variable" diagnostic
#                                           naming budget_amount, nonzero
#                                           exit.
#   2. missing budget_notification_email -> same, naming the email variable.
#   3. nonnumeric budget_amount ("abc")  -> expect the invalid-value/type
#                                           diagnostic naming budget_amount
#                                           and the number type, nonzero
#                                           exit.
#
# Fixture layout: ONE private temporary parent directory created with
# mktemp -d directly under this repository root (mode 700), recorded in a
# single global variable assigned once in THIS (parent) shell — no
# subshell-owned list, no space-split globals. Each case gets its own
# subdirectory inside that parent containing exactly one generated
# .tftest.hcl file (mock_provider + one plan run). `terraform test` is
# invoked from the root with a RELATIVE -test-directory
# ("${parent_basename}/${case_dir}"); relative paths keep the run rooted in
# the real main configuration, and the fixture directories contain no .tf
# files, so no stray/bad main file can be selected. The EXIT/INT/TERM trap
# removes ONLY this script's own parent directory, pattern-guarded.
#
# A case passes only on: nonzero terraform exit AND the exact expected
# diagnostic present AND no unrelated error summary in the output.
# budget_amount / budget_notification_email are never supplied via
# TF_VAR_* substitutes or defaults in the missing cases; the corresponding
# TF_VAR_* environment variables are explicitly unset here so an ambient
# value cannot mask a missing-input case.

set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT_DIR=$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd)
cd "${ROOT_DIR}" || exit 2

# Never let ambient TF_VAR_* values mask the missing-variable cases.
unset TF_VAR_budget_amount
unset TF_VAR_budget_notification_email

if ! command -v terraform >/dev/null 2>&1; then
  echo "FAIL: terraform binary not found; run this script inside the pinned Terraform image." >&2
  exit 2
fi

if [ ! -d "${ROOT_DIR}/.terraform" ]; then
  echo "FAIL: ${ROOT_DIR}/.terraform missing; run 'terraform init -backend=false' at the root first." >&2
  exit 2
fi

# Single owned fixture parent under the repository root, assigned once in
# this shell (NOT inside a command-substitution helper whose side effects
# would be lost).
FIXTURE_PARENT=$(mktemp -d "${ROOT_DIR}/.tf-invalid-inputs.XXXXXX") || exit 2
chmod 700 "${FIXTURE_PARENT}"
FIXTURE_PARENT_REL=${FIXTURE_PARENT##*/}

cleanup() {
  # Only remove the directory this script created (pattern-guarded).
  case "${FIXTURE_PARENT}" in
    "${ROOT_DIR}/.tf-invalid-inputs."*) rm -rf "${FIXTURE_PARENT}" ;;
  esac
}
trap cleanup EXIT INT TERM

# write_vars <env> <omit-or-value-mode> -> prints the fixture variables
# block body. mode: missing_amount | missing_email | nonnumeric_amount
vars_block() {
  env_name=$1
  mode=$2

  if [ "${env_name}" = "prod" ]; then
    vpc="10.20.0.0/16"
    azs='["us-east-1a", "us-east-1b", "us-east-1c"]'
  else
    vpc="10.10.0.0/16"
    azs='["us-east-1a", "us-east-1b"]'
  fi

  cat <<EOF
    account_id                = "000000000000"
    project                   = "qt-data"
    owner                     = "fixture"
    classification            = "confidential"
    aws_region                = "us-east-1"
    environment               = "${env_name}"
    vpc_cidr                  = "${vpc}"
    availability_zones        = ${azs}
    enable_budgets_api        = false
EOF

  case "${mode}" in
    missing_amount)
      # budget_amount deliberately absent (mandatory, no default).
      echo '    budget_notification_email = "budgets@example.invalid"'
      ;;
    missing_email)
      # budget_notification_email deliberately absent (mandatory, no default).
      echo '    budget_amount             = 100'
      ;;
    nonnumeric_amount)
      echo '    budget_amount             = "abc"'
      echo '    budget_notification_email = "budgets@example.invalid"'
      ;;
    *)
      echo "internal error: unknown mode ${mode}" >&2
      exit 2
      ;;
  esac
}

# run_case <label> <env> <mode> <expected-summary-regex> <required-detail-1> [detail-2 ...]
run_case() {
  label=$1
  env_name=$2
  mode=$3
  expected_summary=$4
  shift 4

  case_dir="${FIXTURE_PARENT}/${label}"
  mkdir -p "${case_dir}" || {
    echo "FAIL: ${label} — cannot create case directory"
    FAILURES=$((FAILURES + 1))
    return
  }
  fixture_file="${case_dir}/invalid_input.tftest.hcl"

  {
    echo '# Generated by tests/invalid_inputs.sh — temporary native fixture.'
    echo '# Mocked provider, plan command, no real AWS/network/state access.'
    echo 'mock_provider "aws" {}'
    echo ''
    echo "run \"${label}\" {"
    echo '  command = plan'
    echo ''
    echo '  variables {'
    vars_block "${env_name}" "${mode}"
    echo '  }'
    echo '}'
  } > "${fixture_file}"

  out_file="${case_dir}/terraform-test-output.log"
  # RELATIVE test directory under the root; the main configuration stays
  # the real terraform/foundation root.
  terraform test -test-directory="${FIXTURE_PARENT_REL}/${label}" -no-color > "${out_file}" 2>&1
  rc=$?

  pass=1
  reason=""

  if [ "${rc}" -eq 0 ]; then
    pass=0
    reason="terraform exited 0; a nonzero exit was required"
  fi

  # Exact expected diagnostic summary must appear (must match the actual
  # native CLI failure; unrelated errors never count as pass).
  if [ "${pass}" -eq 1 ] && ! grep -Eq "^Error: ${expected_summary}" "${out_file}"; then
    pass=0
    reason="expected error summary '${expected_summary}' not found"
  fi

  # Every required detail fragment must appear.
  for frag in "$@"; do
    if [ "${pass}" -eq 1 ] && ! grep -Fq "${frag}" "${out_file}"; then
      pass=0
      reason="expected diagnostic fragment not found: ${frag}"
    fi
  done

  # No unrelated error summaries: every top-level 'Error:' line must match
  # the expected summary for this case.
  if [ "${pass}" -eq 1 ]; then
    unexpected=$(grep -E "^Error: " "${out_file}" | grep -Evc "^Error: ${expected_summary}" || true)
    if [ "${unexpected}" -ne 0 ]; then
      pass=0
      reason="unrelated Error diagnostics present (${unexpected}); not counted as pass"
    fi
  fi

  if [ "${pass}" -eq 1 ]; then
    echo "PASS: ${label} (rc=${rc}, diagnostic matched)"
  else
    echo "FAIL: ${label} — ${reason}"
    echo "----- terraform test output (${label}) -----"
    cat "${out_file}"
    echo "----- end output (${label}) -----"
    FAILURES=$((FAILURES + 1))
  fi
}

FAILURES=0
CASES=0

for env_name in dev prod; do
  CASES=$((CASES + 1))
  # Terraform 1.16.1 prints 'Error: No value for required variable' plus
  # the detail line 'has a required variable "<name>" with no set value.'
  # (verified in evidence/invalid-inputs-run2.log); match fragments that
  # really appear, never a paraphrase.
  run_case "${env_name}_missing_amount" "${env_name}" "missing_amount" \
    "No value for required variable" \
    'variable "budget_amount" with no set value'

  CASES=$((CASES + 1))
  run_case "${env_name}_missing_email" "${env_name}" "missing_email" \
    "No value for required variable" \
    'variable "budget_notification_email" with no set value'

  CASES=$((CASES + 1))
  run_case "${env_name}_nonnumeric_amount" "${env_name}" "nonnumeric_amount" \
    "Invalid value for (input )?variable" \
    "budget_amount" \
    "number"
done

echo ""
if [ "${FAILURES}" -eq 0 ]; then
  echo "invalid_inputs.sh: ${CASES}/${CASES} cases passed."
  exit 0
else
  echo "invalid_inputs.sh: ${FAILURES} of ${CASES} cases FAILED."
  exit 1
fi
