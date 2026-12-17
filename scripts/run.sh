#!/usr/bin/env bash
# Build and launch the TaskDesk macOS desktop app against a real persistent
# SQLite server.
#
#   bash scripts/run.sh                        # interactive TaskDesk.app window
#   bash scripts/run.sh --smoke                # headless end-to-end self-check
#   bash scripts/run.sh --db /tmp/desk.db      # pick the database file
#   bash scripts/run.sh --url http://host:port # attach to a server already running
#   bash scripts/run.sh --bundle-only          # build and sign the .app, run nothing
#
# The database is persistent on purpose: the point of the app is that an
# external agent mounted over STDIO MCP writes the same file, so a throwaway
# database would make the whole exercise meaningless.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TASKDESK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
NATIVEBIT_ROOT="$(cd "${TASKDESK_ROOT}/../nativebit" && pwd)"
TSX="${TASKDESK_ROOT}/clients/tsx"
TOKEN="${TASKDESK_TOKEN:-human-alice}"

DB_PATH="${TASKDESK_ROOT}/_build/taskdesk.db"
EXTERNAL_URL=""
SMOKE_MODE=0
BUNDLE_ONLY=0
EXTRA_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db) DB_PATH="$2"; shift 2 ;;
    --url) EXTERNAL_URL="$2"; shift 2 ;;
    --smoke) SMOKE_MODE=1; EXTRA_ARGS+=("$1"); shift ;;
    --bundle-only) BUNDLE_ONLY=1; shift ;;
    *) EXTRA_ARGS+=("$1"); shift ;;
  esac
done

# The database path reaches the app, which prints it in the STDIO MCP command
# for a human to paste from any directory. A relative path would name a
# different file there, so it is resolved here, once. `realpath -m` does not
# exist on macOS and the file may not exist yet, so neither `realpath` nor
# `readlink -f` will do.
DB_PATH="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "${DB_PATH}")"

# POSIX single-quoting, character for character the same as the desktop's own
# `posix_quote`, so the line printed below and the line the Copy button puts on
# the clipboard are identical and the acceptance script can compare them. Single
# quotes suppress every expansion; the only character they cannot contain is a
# single quote, which is closed, escaped and reopened.
posix_quote() {
  local s=${1//\'/\'\\\'\'}
  printf "'%s'" "${s}"
}

# 1. Static libraries linked by the TSX host.
if [[ ! -f "${NATIVEBIT_ROOT}/_build/macos/libnb_host_macos.a" ]]; then
  echo "== Building the NativeBit macOS host library =="
  bash "${NATIVEBIT_ROOT}/scripts/build_macos_host.sh"
fi

if [[ ! -f "${NATIVEBIT_ROOT}/_build/quickjs/libnb_qjs.a" ]]; then
  echo "== Building QuickJS-NG =="
  bash "${NATIVEBIT_ROOT}/js_runtime/quickjs/build.sh"
fi

# 2. The native server and the budget-checked TSX host.
echo "== Building the TaskDesk server =="
(cd "${TASKDESK_ROOT}/server" && moon build --deny-warn --target native ./cmd/main)
SERVER_BIN="${TASKDESK_ROOT}/_build/native/debug/build/z23cc/taskdesk_server/cmd/main/main.exe"
echo "== Building the TaskDesk TSX client =="
bash "${TSX}/build_release.sh"
APP_BIN="${TSX}/_build/release/taskdesk_tsx.exe"

# 3. An interactive launch runs from a real .app bundle: an unbundled binary
#    gets no Dock entry, no menu bar and no accessibility identity, so NBAX and
#    the standard Cmd+A/C/V bindings only behave correctly from a bundle.
wrap_app_bundle() {
  local bundle="${TASKDESK_ROOT}/_build/macos/TaskDesk.app"
  rm -rf "${bundle}"
  mkdir -p "${bundle}/Contents/MacOS" "${bundle}/Contents/Resources"
  install -m 755 "${APP_BIN}" "${bundle}/Contents/MacOS/TaskDesk"
  install -m 644 "${TSX}/dist/app.bundle.js" "${bundle}/Contents/Resources/app.bundle.js"
  cat > "${bundle}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>TaskDesk</string>
  <key>CFBundleExecutable</key>
  <string>TaskDesk</string>
  <key>CFBundleIdentifier</key>
  <string>dev.z23cc.taskdesk</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>TaskDesk</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST
  # Signed after `Info.plist` is written, because the signature seals it: swapping
  # the plist afterwards invalidates the signature. An ad-hoc signature (`-`) is
  # enough to give the bundle a stable code identity, which is what the keychain,
  # TCC and the accessibility APIs key their grants off -- without it macOS treats
  # every rebuild as a brand new application and re-asks for permission.
  #
  # `|| return 1` is not decoration: this function runs inside `$(...)`, where
  # `set -e` does not terminate the script.
  /usr/bin/codesign --force --sign - --timestamp=none \
    --identifier dev.z23cc.taskdesk "${bundle}" >/dev/null 2>&1 || return 1
  /usr/bin/codesign --verify --deep --strict "${bundle}" >/dev/null 2>&1 || return 1
  printf '%s/Contents/MacOS/TaskDesk' "${bundle}"
}

RUN_BIN="${APP_BIN}"
BUNDLE_JS="${TSX}/dist/app.bundle.js"
if [[ "${SMOKE_MODE}" -eq 0 ]]; then
  if ! RUN_BIN="$(wrap_app_bundle)"; then
    echo "FAIL: could not build or sign _build/macos/TaskDesk.app" >&2
    exit 1
  fi
  BUNDLE_JS="${TASKDESK_ROOT}/_build/macos/TaskDesk.app/Contents/Resources/app.bundle.js"
fi

if [[ "${BUNDLE_ONLY}" -eq 1 ]]; then
  echo "== Signed ${TASKDESK_ROOT}/_build/macos/TaskDesk.app =="
  /usr/bin/codesign --display --verbose=2 \
    "${TASKDESK_ROOT}/_build/macos/TaskDesk.app" 2>&1 | sed -n '1,6p'
  exit 0
fi

# 4. Attach to a server somebody else is running, if asked.
if [[ -n "${EXTERNAL_URL}" ]]; then
  exec "${RUN_BIN}" \
    --url "${EXTERNAL_URL}" --bundle "${BUNDLE_JS}" --token "${TOKEN}" \
    --db "${DB_PATH}" \
    --server-bin "${SERVER_BIN}" \
    ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}
fi

# 5. Otherwise bring up our own, on an ephemeral port so repeated runs never
#    collide with a lingering socket.
mkdir -p "$(dirname "${DB_PATH}")"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
BASE_URL="http://127.0.0.1:${PORT}"
SERVER_LOG="${TASKDESK_ROOT}/_build/taskdesk-server.log"

"${SERVER_BIN}" --http --addr "127.0.0.1:${PORT}" --db "${DB_PATH}" >"${SERVER_LOG}" 2>&1 &
SERVER_PID=$!
APP_PID=""
CLEANED=0
cleanup() {
  # Idempotent: `EXIT` runs again after a signal handler's own `exit`, and
  # killing an already-reaped pid would make the trap itself fail under `set -e`.
  [[ "${CLEANED}" -eq 1 ]] && return 0
  CLEANED=1
  if [[ -n "${APP_PID}" ]]; then
    kill "${APP_PID}" 2>/dev/null || true
    wait "${APP_PID}" 2>/dev/null || true
  fi
  kill "${SERVER_PID}" 2>/dev/null || true
  wait "${SERVER_PID}" 2>/dev/null || true
}
# `EXIT` alone does not fire while bash is blocked in `wait`, so a Ctrl-C or a
# `kill` would leave both processes running. Each signal is trapped explicitly
# and re-exits with the conventional 128+n.
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 129' HUP

# `--noproxy` because a proxy configured for the shell would otherwise be asked
# to reach loopback, and `kill -0` because a server that died on startup -- a
# locked database, a port race -- would otherwise be waited on for the full ten
# seconds before reporting a timeout instead of the real error.
for _ in $(seq 1 100); do
  if ! kill -0 "${SERVER_PID}" 2>/dev/null; then
    echo "FAIL: the server exited during startup" >&2
    sed -n '1,40p' "${SERVER_LOG}" >&2
    exit 1
  fi
  if curl -fsS --noproxy 127.0.0.1 "${BASE_URL}/ping" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done
if ! curl -fsS --noproxy 127.0.0.1 "${BASE_URL}/ping" >/dev/null 2>&1; then
  echo "FAIL: the server never answered on ${BASE_URL}" >&2
  sed -n '1,40p' "${SERVER_LOG}" >&2
  exit 1
fi

echo "== TaskDesk on ${BASE_URL} (database ${DB_PATH}) =="
echo "   STDIO MCP: $(posix_quote "${SERVER_BIN}") --stdio --db $(posix_quote "${DB_PATH}") --subject agent-stdio"

# Deliberately not `exec`: that would replace this shell and discard the traps,
# leaving the server we just started behind for launchd to adopt every time the
# app quits.
#
# Backgrounded rather than run in the foreground, because bash runs no trap
# while it waits on a foreground child: a `SIGTERM` would then be held until the
# app exited on its own, which for a GUI app means never. With `wait` on a
# background job the signal is delivered immediately and the handler runs.
"${RUN_BIN}" \
  --url "${BASE_URL}" --bundle "${BUNDLE_JS}" --token "${TOKEN}" \
  --db "${DB_PATH}" \
  --server-bin "${SERVER_BIN}" \
  ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"} &
APP_PID=$!
status=0
wait "${APP_PID}" || status=$?
APP_PID=""
cleanup
exit "${status}"
