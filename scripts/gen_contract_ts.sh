#!/usr/bin/env bash
# Regenerate `spec/contract_ts/taskdesk.contract.ts` from the live MoonBit
# registry and prove its pointer boundary with Bun's type checker.
#
#   bash scripts/gen_contract_ts.sh            # regenerate, then check
#   bash scripts/gen_contract_ts.sh --check    # check only; fail if stale
#
# WEBBIT_ROOT overrides the sibling webbit checkout (default: ../webbit).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TASKDESK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WEBBIT_ROOT="${WEBBIT_ROOT:-${TASKDESK_ROOT}/../webbit}"
TSGEN="${WEBBIT_ROOT}/tools/webbit-tsgen/cli.ts"
CONTRACT_DIR="${TASKDESK_ROOT}/spec/contract_ts"
CONTRACT_TS="${CONTRACT_DIR}/taskdesk.contract.ts"

CHECK_ONLY=0
case "$#:${1:-}" in
  0:) ;;
  1:--check) CHECK_ONLY=1 ;;
  *)
    echo "usage: bash scripts/gen_contract_ts.sh [--check]" >&2
    exit 2
    ;;
esac

if [[ ! -f "${TSGEN}" ]]; then
  echo "gen_contract_ts: webbit-tsgen not found at ${TSGEN} (set WEBBIT_ROOT)" >&2
  exit 1
fi

fresh="$(mktemp -t taskdesk-contract.XXXXXX)"
trap 'rm -f "${fresh}"' EXIT

(cd "${TASKDESK_ROOT}" && moon run --target native spec/cmd/contract_ir) \
  | bun run "${TSGEN}" - -o "${fresh}"

if [[ "${CHECK_ONLY}" == 1 ]]; then
  if ! cmp -s "${fresh}" "${CONTRACT_TS}"; then
    echo "gen_contract_ts: ${CONTRACT_TS} is stale; rerun without --check" >&2
    diff -u "${CONTRACT_TS}" "${fresh}" >&2 || true
    exit 1
  fi
else
  cp "${fresh}" "${CONTRACT_TS}"
fi

echo "positive: the readable/write-only/revision/reconcile pointers type-check"
(cd "${CONTRACT_DIR}" && bun check --no-script --no-pretty -p .)

echo "negative: a write-only pointer assigned to ReadablePointer is TS2322"
set +e
negative_out="$(cd "${CONTRACT_DIR}/negative" && bun check --no-script --no-pretty -p . 2>&1)"
negative_exit=$?
set -e
errors="$(printf '%s\n' "${negative_out}" | grep -E '\): error TS[0-9]+:' || true)"
expected_line="$(grep -n 'EXPECT TS2322' "${CONTRACT_DIR}/negative/secret_as_readable.ts" | cut -d: -f1)"
if [[ "${negative_exit}" == 0 ]] \
  || [[ "$(printf '%s\n' "${errors}" | grep -c .)" != 1 ]] \
  || ! printf '%s\n' "${errors}" | grep -qE "secret_as_readable\.ts\(${expected_line},[0-9]+\): error TS2322:"; then
  echo "gen_contract_ts: expected exactly one TS2322 at secret_as_readable.ts:${expected_line}" >&2
  printf '%s\n' "${negative_out}" >&2
  exit 1
fi
printf '%s\n' "${errors}"
echo "gen_contract_ts: ok"
