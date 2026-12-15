#!/usr/bin/env bash
# Build and launch the TaskDesk macOS desktop app against a real persistent
# SQLite server.
#
#   bash scripts/run.sh                        # interactive TaskDesk.app window
#   bash scripts/run.sh --smoke                # headless end-to-end self-check
#   bash scripts/run.sh --db /tmp/desk.db      # pick the database file
#   bash scripts/run.sh --url http://host:port # attach to a server already running
#
# The database is persistent on purpose: the point of the app is that an
# external agent mounted over STDIO MCP writes the same file, so a throwaway
# database would make the whole exercise meaningless.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TASKDESK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
NATIVEBIT_ROOT="$(cd "${TASKDESK_ROOT}/../nativebit" && pwd)"

DB_PATH="${TASKDESK_ROOT}/_build/taskdesk.db"
EXTERNAL_URL=""
SMOKE_MODE=0
EXTRA_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db) DB_PATH="$2"; shift 2 ;;
    --url) EXTERNAL_URL="$2"; shift 2 ;;
    --smoke) SMOKE_MODE=1; EXTRA_ARGS+=("$1"); shift ;;
    *) EXTRA_ARGS+=("$1"); shift ;;
  esac
done

# 1. NativeBit's macOS host library, which `desktop/moon.pkg` links by path.
if [[ ! -f "${NATIVEBIT_ROOT}/_build/macos/libnb_host_macos.a" ]]; then
  echo "== Building the NativeBit macOS host library =="
  bash "${NATIVEBIT_ROOT}/scripts/build_macos_host.sh"
fi

# 2. The server and the desktop client. Each is its own module, so each is built
#    from its own root; `desktop/` carries the workspace that joins it to
#    `../spec`, `../../op_binding` and `../../nativebit`.
echo "== Building the TaskDesk server =="
(cd "${TASKDESK_ROOT}/server" && moon build --deny-warn --target native ./cmd/main)
SERVER_BIN="${TASKDESK_ROOT}/_build/native/debug/build/z23cc/taskdesk_server/cmd/main/main.exe"

echo "== Building the TaskDesk desktop client =="
(cd "${TASKDESK_ROOT}/desktop" && moon build --deny-warn --target native .)
APP_BIN="${TASKDESK_ROOT}/desktop/_build/native/debug/build/z23cc/taskdesk_desktop/taskdesk_desktop.exe"

# 3. An interactive launch runs from a real .app bundle: an unbundled binary
#    gets no Dock entry, no menu bar and no accessibility identity, so NBAX and
#    the standard Cmd+A/C/V bindings only behave correctly from a bundle.
wrap_app_bundle() {
  local bundle="${TASKDESK_ROOT}/_build/macos/TaskDesk.app"
  rm -rf "${bundle}"
  mkdir -p "${bundle}/Contents/MacOS"
  cp -f "${APP_BIN}" "${bundle}/Contents/MacOS/TaskDesk"
  chmod +x "${bundle}/Contents/MacOS/TaskDesk"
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
  printf '%s/Contents/MacOS/TaskDesk' "${bundle}"
}

RUN_BIN="${APP_BIN}"
if [[ "${SMOKE_MODE}" -eq 0 ]]; then
  RUN_BIN="$(wrap_app_bundle)"
fi

# 4. Attach to a server somebody else is running, if asked.
if [[ -n "${EXTERNAL_URL}" ]]; then
  exec "${RUN_BIN}" \
    --url "${EXTERNAL_URL}" \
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
cleanup() {
  kill "${SERVER_PID}" 2>/dev/null || true
  wait "${SERVER_PID}" 2>/dev/null || true
}
trap cleanup EXIT

for _ in $(seq 1 100); do
  if curl -fsS "${BASE_URL}/ping" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done
if ! curl -fsS "${BASE_URL}/ping" >/dev/null 2>&1; then
  echo "FAIL: the server never answered on ${BASE_URL}" >&2
  sed -n '1,40p' "${SERVER_LOG}" >&2
  exit 1
fi

echo "== TaskDesk on ${BASE_URL} (database ${DB_PATH}) =="
echo "   STDIO MCP: ${SERVER_BIN} --stdio --db ${DB_PATH} --subject agent-stdio"

# Deliberately not `exec`: that would replace this shell and discard the EXIT
# trap, leaving the server we just started behind for launchd to adopt every
# time the app quits. Run the app as a child and forward its status instead.
status=0
"${RUN_BIN}" \
  --url "${BASE_URL}" \
  --db "${DB_PATH}" \
  --server-bin "${SERVER_BIN}" \
  ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"} || status=$?
exit "${status}"
