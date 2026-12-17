#!/usr/bin/env bash
# Pre-merge verification for taskdesk:
#   1. `moon fmt` + `git diff --exit-code` across selected modules (blocks unformatted changes)
#   2. `moon info` interface (.mbti) diff notice
#   3. `moon check --deny-warn` on relevant targets
#   4. Change-specific test commands passed via --test
#
# Usage:
#   bash scripts/pre_merge_check.sh \
#     [--module <spec|server|tsx|desktop>]... \
#     [--test "<command>"]... \
#     [--allow-dirty]

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

MODULES=()
TESTS=()
ALLOW_DIRTY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --module)
      MODULES+=("$2")
      shift 2
      ;;
    --test)
      TESTS+=("$2")
      shift 2
      ;;
    --allow-dirty)
      ALLOW_DIRTY=1
      shift
      ;;
    -h|--help)
      sed -n '2,14p' "$0"
      exit 0
      ;;
    *)
      echo "pre_merge_check: unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [[ ${#MODULES[@]} -eq 0 ]]; then
  MODULES=(spec server)
  if [[ "$(uname -s)" == "Darwin" && -d "$ROOT/../nativebit" ]]; then
    MODULES+=(tsx)
  fi
fi

module_dir() {
  case "$1" in
    spec) echo "$ROOT/spec" ;;
    server) echo "$ROOT/server" ;;
    tsx) echo "$ROOT/clients/tsx" ;;
    desktop) echo "$ROOT/desktop" ;;
    *)
      echo "pre_merge_check: unknown module: $1" >&2
      exit 2
      ;;
  esac
}

echo "==> [1/4] Checking MoonBit formatting (moon fmt + git diff --exit-code)"
BEFORE_DIFF=""
if [[ "$ALLOW_DIRTY" -eq 1 ]]; then
  BEFORE_DIFF="$(git diff -- '*.mbt' '*.mbtx')"
fi
for mod in "${MODULES[@]}"; do
  dir="$(module_dir "$mod")"
  (cd "$dir" && moon fmt)
done
if [[ "$ALLOW_DIRTY" -eq 0 ]]; then
  if ! git diff --exit-code -- '*.mbt' '*.mbtx' >/dev/null; then
    echo "FAIL: moon fmt produced formatting changes. Run 'moon fmt' and commit them:" >&2
    git diff --stat -- '*.mbt' '*.mbtx' >&2
    exit 1
  fi
else
  AFTER_DIFF="$(git diff -- '*.mbt' '*.mbtx')"
  if [[ "$BEFORE_DIFF" != "$AFTER_DIFF" ]]; then
    echo "FAIL: moon fmt modified files; format before merging." >&2
    git diff --stat -- '*.mbt' '*.mbtx' >&2
    exit 1
  fi
fi

echo "==> [2/4] Checking public interfaces (moon info)"
for mod in "${MODULES[@]}"; do
  dir="$(module_dir "$mod")"
  (cd "$dir" && moon info)
done
MBTI_DIFF="$(git diff --stat -- '*.mbti')"
if [[ -n "$MBTI_DIFF" ]]; then
  echo "NOTICE: .mbti public interface changes detected:"
  echo "$MBTI_DIFF"
  git diff -- '*.mbti'
else
  echo "No .mbti interface changes."
fi

echo "==> [3/4] Compiling with moon check --deny-warn"
for mod in "${MODULES[@]}"; do
  case "$mod" in
    spec)
      for target in native js wasm-gc; do
        (cd "$ROOT/spec" && moon check --deny-warn --target "$target" .)
      done
      (cd "$ROOT/spec" && moon check --deny-warn --target native ./cmd/contract_ir)
      ;;
    server)
      (cd "$ROOT/server" && moon check --deny-warn --target native)
      ;;
    tsx)
      for target in native js wasm-gc; do
        (cd "$ROOT/clients/tsx" && moon check --deny-warn --target "$target" ./shared)
      done
      (cd "$ROOT/clients/tsx" && moon check --deny-warn --target native ./macos)
      (cd "$ROOT/clients/tsx" && moon check --deny-warn --target wasm-gc ./web)
      ;;
    desktop)
      (cd "$ROOT/desktop" && moon check --deny-warn --target native .)
      ;;
  esac
done

echo "==> [4/4] Running change-specific tests (${#TESTS[@]} command(s))"
for cmd in "${TESTS[@]}"; do
  echo "  + $cmd"
  bash -c "$cmd"
done

echo "PRE_MERGE_CHECK_PASS"
