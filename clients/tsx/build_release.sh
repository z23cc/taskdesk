#!/usr/bin/env bash
# Builds the release artifacts of the TaskDesk TSX slice and enforces their
# size budgets:
#
#   _build/release/taskdesk_tsx.exe   stripped macOS host      <= 4,200,000 B
#   _build/release/taskdesk_tsx.wasm  Web host (Wasm-GC)        <=   693,000 B raw
#                                                               <=   256,000 B gzip -9
#   dist/app.bundle.js                the one portable bundle   <=    32,768 B
#
# The Wasm budgets were raised from 650,000 / 240,000 B on 2026-12-17, by the
# owner's decision, once the Elm desktop retired and the TSX client took on
# its draft recovery, field error and IME range work.
#
#   bash clients/tsx/build_release.sh
set -euo pipefail

TSX="$(cd "$(dirname "$0")" && pwd)"
OUT="${TSX}/_build/release"

EXE_BUDGET=4200000
WASM_BUDGET=693000
WASM_GZIP_BUDGET=256000
BUNDLE_BUDGET=32768

# The bundle and its contract digest are committed; fail on drift rather than
# rebuild them silently.
bash "${TSX}/build_tsx.sh" --check

(cd "${TSX}" && moon build --deny-warn --release --target native ./macos)
(cd "${TSX}" && moon build --deny-warn --release --target wasm-gc ./web)

mkdir -p "${OUT}"
install -m 755 "${TSX}/_build/native/release/build/z23cc/taskdesk_tsx/macos/macos.exe" \
  "${OUT}/taskdesk_tsx.exe"
# Xcode's strip by path: a binutils `strip` earlier on PATH writes a Mach-O the
# kernel refuses. Stripping drops the linker's ad-hoc signature, which arm64
# requires, so the binary is signed again.
/usr/bin/strip -x "${OUT}/taskdesk_tsx.exe"
/usr/bin/codesign --force --sign - "${OUT}/taskdesk_tsx.exe" 2>/dev/null
install -m 644 "${TSX}/_build/wasm-gc/release/build/z23cc/taskdesk_tsx/web/web.wasm" \
  "${OUT}/taskdesk_tsx.wasm"

exe_bytes="$(stat -f %z "${OUT}/taskdesk_tsx.exe")"
wasm_bytes="$(stat -f %z "${OUT}/taskdesk_tsx.wasm")"
wasm_gzip_bytes="$(gzip -9 -c "${OUT}/taskdesk_tsx.wasm" | wc -c | tr -d ' ')"
bundle_bytes="$(stat -f %z "${TSX}/dist/app.bundle.js")"

status=0
check() {
  local label="$1" bytes="$2" budget="$3"
  if (( bytes > budget )); then
    printf 'FAIL %-28s %9d B > %9d B\n' "${label}" "${bytes}" "${budget}" >&2
    status=1
  else
    printf 'ok   %-28s %9d B <= %9d B\n' "${label}" "${bytes}" "${budget}"
  fi
}
check "taskdesk_tsx.exe (stripped)" "${exe_bytes}" "${EXE_BUDGET}"
check "taskdesk_tsx.wasm (raw)" "${wasm_bytes}" "${WASM_BUDGET}"
check "taskdesk_tsx.wasm (gzip -9)" "${wasm_gzip_bytes}" "${WASM_GZIP_BUDGET}"
check "dist/app.bundle.js" "${bundle_bytes}" "${BUNDLE_BUDGET}"
exit "${status}"
