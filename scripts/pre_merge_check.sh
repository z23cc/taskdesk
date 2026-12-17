#!/usr/bin/env bash
# Pre-merge check for TaskDesk.
#
#   bash scripts/pre_merge_check.sh [--module <spec|server|tsx|desktop>]... [--test "<command>"]...
#
#   1. `moon fmt` on the packages of the selected modules; fails if any file under them changed or differs from the index.
#   2. `moon info` on the same packages; prints any change (a notice, not a failure).
#   3. `moon check --deny-warn` on the selected modules for their targets.
#   4. Each --test command under `bash -eo pipefail -c`.
#
# Without --module, spec and server are checked, plus tsx on macOS when ../nativebit exists; step 1
# also formats tsx and desktop whenever their moon.work members exist, and prints a NOTICE for
# each one it skips. Sibling checkouts a
# workspace points at are compared before and after, so a sibling is never written. Runs under
# /bin/bash 3.2.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$ROOT"

usage() {
  sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
}

# -- selection (TaskDesk) ------------------------------------------------------------------------

MODULES=()
FMT_MODULES=()
TESTS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --module)
      case "$2" in
        spec|server|tsx|desktop) MODULES+=("$2"); shift 2 ;;
        *) echo "pre_merge_check: unknown module: $2" >&2; exit 2 ;;
      esac ;;
    --test) TESTS+=("$2"); shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "pre_merge_check: unknown option: $1" >&2; exit 2 ;;
  esac
done

# Each module is its own moon project directory.
project_of() {
  case "$1" in
    spec|server|desktop) echo "$1" ;;
    tsx) echo clients/tsx ;;
  esac
}

# True when every member of the project's moon.work exists; moon fmt fails otherwise. Prints the
# first missing member.
workspace_ready() {
  local work="$ROOT/$1/moon.work" member
  [[ -f "$work" ]] || return 0
  for member in $(sed -n 's/^[[:space:]]*"\([^"]*\)".*/\1/p' "$work"); do
    [[ -d "$ROOT/$1/$member" ]] || { echo "$member"; return 1; }
  done
}

if [[ ${#MODULES[@]} -eq 0 ]]; then
  MODULES=(spec server)
  if [[ "$(uname -s)" == "Darwin" && -d "$ROOT/../nativebit" ]]; then
    MODULES+=(tsx)
  fi
  FMT_MODULES=(spec server)
  for module in tsx desktop; do
    if missing="$(workspace_ready "$(project_of "$module")")"; then
      FMT_MODULES+=("$module")
    else
      echo "NOTICE: moon fmt skips $module: its moon.work member $missing is not checked out"
    fi
  done
else
  FMT_MODULES=("${MODULES[@]}")
fi

PROJECTS=()
for module in "${MODULES[@]}"; do
  PROJECTS+=("$(project_of "$module")")
done
FMT_PROJECTS=()
for module in "${FMT_MODULES[@]}"; do
  FMT_PROJECTS+=("$(project_of "$module")")
done
# Package directories of a project; the step (fmt or info) does not change them here.
packages_of() {
  (cd "$ROOT/$1" && find . \( -name _build -o -name .mooncakes -o -name node_modules \) -prune \
    -o \( -name moon.pkg -o -name moon.pkg.json \) -print | sed 's|/moon.pkg[.json]*$||' | LC_ALL=C sort -u)
}

# Files moon fmt may touch.
SCOPE=("${FMT_PROJECTS[@]}")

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
  for project in . "${FMT_PROJECTS[@]}"; do
    work="$ROOT/$project/moon.work"
    [[ -f "$work" ]] || continue
    for member in $(sed -n 's/^[[:space:]]*"\([^"]*\)".*/\1/p' "$work"); do
      # Physical path: find does not descend into a member that is itself a symlink.
      member="$(cd "$ROOT/$project/$member" 2>/dev/null && pwd -P)" || continue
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

# run_moon <fmt|info> <project>...: moon on the step's packages of each project.
run_moon() {
  local command="$1" project pkg packages
  shift
  for project in "$@"; do
    packages=()
    while IFS= read -r pkg; do
      [[ -n "$pkg" ]] && packages+=("$pkg")
    done < <(packages_of "$project" "$command")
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
run_moon fmt "${FMT_PROJECTS[@]}"
AFTER="$(snapshot "${SCOPE[@]}")"
if [[ "$BEFORE" != "$AFTER" ]]; then
  echo "FAIL: moon fmt produced formatting changes. Run 'moon fmt' and commit them:" >&2
  changed "$BEFORE" "$AFTER" | sed 's/^/  /' >&2
  exit 1
fi
# What gets committed is the index: a fix moon fmt wrote on an earlier run but nobody staged
# would pass the snapshot comparison above.
UNSTAGED="$(git -C "$ROOT" diff --name-only -- "${SCOPE[@]}" |
  { grep -E '(\.mbt|\.mbt\.md|(^|/)moon\.(pkg|mod)(\.json)?)$' || true; })"
if [[ -n "$UNSTAGED" ]]; then
  echo "FAIL: formatter inputs differ from the index. Stage them (git add) and run again:" >&2
  printf '%s\n' "$UNSTAGED" | sed 's/^/  /' >&2
  exit 1
fi

echo "==> [2/4] Checking public interfaces (moon info)"
run_moon info "${PROJECTS[@]}"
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
