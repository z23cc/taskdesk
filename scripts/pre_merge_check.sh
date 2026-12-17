#!/usr/bin/env bash
# Pre-merge check for TaskDesk.
#
#   bash scripts/pre_merge_check.sh [--module <spec|server|tsx|desktop>]... [--test "<command>"]...
#
#   1. `moon fmt` on the packages of the selected modules; fails if any file under them changed.
#   2. `moon info` on the same packages; prints any change (a notice, not a failure).
#   3. `moon check --deny-warn` on the selected modules for their targets.
#   4. Each --test command under `bash -eo pipefail -c`.
#
# Without --module, spec and server are selected, plus tsx on macOS when ../nativebit exists.
# moon only ever runs on package directories inside this checkout, and the sibling checkouts a
# workspace points at are compared before and after, so a sibling is never written. Runs under
# /bin/bash 3.2.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

usage() {
  sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
}

# -- selection (TaskDesk) ------------------------------------------------------------------------

MODULES=()
TESTS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --module) MODULES+=("$2"); shift 2 ;;
    --test) TESTS+=("$2"); shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "pre_merge_check: unknown option: $1" >&2; exit 2 ;;
  esac
done
if [[ ${#MODULES[@]} -eq 0 ]]; then
  MODULES=(spec server)
  if [[ "$(uname -s)" == "Darwin" && -d "$ROOT/../nativebit" ]]; then
    MODULES+=(tsx)
  fi
fi

# Each module is its own moon project directory.
PROJECTS=()
for module in "${MODULES[@]}"; do
  case "$module" in
    spec|server|desktop) PROJECTS+=("$module") ;;
    tsx) PROJECTS+=(clients/tsx) ;;
    *) echo "pre_merge_check: unknown module: $module" >&2; exit 2 ;;
  esac
done
packages_of() {
  (cd "$ROOT/$1" && find . \( -name _build -o -name .mooncakes -o -name node_modules \) -prune \
    -o \( -name moon.pkg -o -name moon.pkg.json \) -print | sed 's|/moon.pkg[.json]*$||' | LC_ALL=C sort -u)
}

SCOPE=("${PROJECTS[@]}")

compile() {
  local module target
  for module in "${MODULES[@]}"; do
    case "$module" in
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
}

# -- shared steps: keep identical in nativebit and taskdesk ---------------------------------------

# Every moon.work member outside this checkout, as an absolute path.
siblings() {
  local project work member
  for project in . "${PROJECTS[@]}"; do
    work="$ROOT/$project/moon.work"
    [[ -f "$work" ]] || continue
    for member in $(sed -n 's/^[[:space:]]*"\([^"]*\)".*/\1/p' "$work"); do
      member="$(cd "$ROOT/$project/$member" 2>/dev/null && pwd)" || continue
      case "$member/" in
        "$ROOT"/*) ;;
        *) echo "$member" ;;
      esac
    done
  done | LC_ALL=C sort -u
}

# One checksum line per file under the given paths, build output excluded.
snapshot() {
  [[ $# -gt 0 ]] || return 0
  find "$@" \( -name _build -o -name .mooncakes -o -name node_modules -o -name .git \) -prune \
    -o -type f -print | LC_ALL=C sort | tr '\n' '\0' | xargs -0 cksum
}

# Paths whose checksum line differs between two snapshots.
changed() {
  { diff <(printf '%s\n' "$1") <(printf '%s\n' "$2") || true; } |
    sed -n 's/^[<>] [0-9]* [0-9]* //p' | LC_ALL=C sort -u
}

run_moon() {
  local command="$1" project pkg packages
  for project in "${PROJECTS[@]}"; do
    packages=()
    while IFS= read -r pkg; do
      [[ -n "$pkg" ]] && packages+=("$pkg")
    done < <(packages_of "$project")
    if [[ ${#packages[@]} -gt 0 ]]; then
      (cd "$ROOT/$project" && moon "$command" "${packages[@]}")
    fi
  done
}

SIBLINGS=()
while IFS= read -r sibling; do
  [[ -n "$sibling" ]] && SIBLINGS+=("$sibling")
done < <(siblings)
SIBLINGS_BEFORE="$(snapshot ${SIBLINGS[@]+"${SIBLINGS[@]}"})"

echo "==> [1/4] Checking MoonBit formatting (moon fmt, then every file under the selected packages)"
BEFORE="$(snapshot "${SCOPE[@]}")"
run_moon fmt
AFTER="$(snapshot "${SCOPE[@]}")"
if [[ "$BEFORE" != "$AFTER" ]]; then
  echo "FAIL: moon fmt produced formatting changes. Run 'moon fmt' and commit them:" >&2
  changed "$BEFORE" "$AFTER" | sed 's/^/  /' >&2
  exit 1
fi

echo "==> [2/4] Checking public interfaces (moon info)"
run_moon info
AFTER_INFO="$(snapshot "${SCOPE[@]}")"
if [[ "$AFTER" != "$AFTER_INFO" ]]; then
  echo "NOTICE: moon info changed these files; review and commit them:"
  changed "$AFTER" "$AFTER_INFO" | sed 's/^/  /'
else
  echo "No interface changes."
fi

echo "==> [3/4] Compiling with moon check --deny-warn"
compile

SIBLINGS_AFTER="$(snapshot ${SIBLINGS[@]+"${SIBLINGS[@]}"})"
if [[ "$SIBLINGS_BEFORE" != "$SIBLINGS_AFTER" ]]; then
  echo "FAIL: the check wrote to a sibling checkout:" >&2
  changed "$SIBLINGS_BEFORE" "$SIBLINGS_AFTER" | sed 's/^/  /' >&2
  exit 1
fi

echo "==> [4/4] Running change-specific tests (${#TESTS[@]} command(s))"
for command in ${TESTS[@]+"${TESTS[@]}"}; do
  echo "  + $command"
  bash -eo pipefail -c "$command"
done

echo "PRE_MERGE_CHECK_PASS"
