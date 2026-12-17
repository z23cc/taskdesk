#!/usr/bin/env bash
# Build and launch TaskDeskTsx.app -- the TaskDeskSlice.tsx bundle on the
# NativeBit macOS host (QuickJS) -- against a real persistent SQLite server.
#
#   bash clients/tsx/run_macos.sh                         # window + own server
#   bash clients/tsx/run_macos.sh --db /tmp/desk.db       # pick the database file
#   bash clients/tsx/run_macos.sh --url http://host:port  # attach to a running server
#   bash clients/tsx/run_macos.sh --bundle-only           # build and sign the .app only
#
# The token defaults to the server's dev subject; override with TASKDESK_TOKEN.
set -euo pipefail

TSX="$(cd "$(dirname "$0")" && pwd)"
TASKDESK_ROOT="$(cd "${TSX}/../.." && pwd)"
NATIVEBIT_ROOT="$(cd "${TASKDESK_ROOT}/../nativebit" && pwd)"
TOKEN="${TASKDESK_TOKEN:-human-alice}"

DB_PATH="${TASKDESK_ROOT}/_build/taskdesk.db"
EXTERNAL_URL=""
BUNDLE_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --db) DB_PATH="$2"; shift 2 ;;
    --url) EXTERNAL_URL="$2"; shift 2 ;;
    --bundle-only) BUNDLE_ONLY=1; shift ;;
    *) printf 'unknown argument: %s\n' "$1" >&2; exit 2 ;;
  esac
done
DB_PATH="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "${DB_PATH}")"

# 1. NativeBit's static libraries, which clients/tsx/macos/moon.pkg links by path.
if [[ ! -f "${NATIVEBIT_ROOT}/_build/macos/libnb_host_macos.a" ]]; then
  echo "== Building the NativeBit macOS host library =="
  bash "${NATIVEBIT_ROOT}/scripts/build_macos_host.sh"
fi
if [[ ! -f "${NATIVEBIT_ROOT}/_build/quickjs/libnb_qjs.a" ]]; then
  echo "== Building QuickJS-NG =="
  bash "${NATIVEBIT_ROOT}/js_runtime/quickjs/build.sh"
fi

# 2. The server, and the release host with its budgets.
echo "== Building the TaskDesk server =="
(cd "${TASKDESK_ROOT}/server" && moon build --deny-warn --target native ./cmd/main)
SERVER_BIN="${TASKDESK_ROOT}/_build/native/debug/build/z23cc/taskdesk_server/cmd/main/main.exe"
echo "== Building the TSX host =="
bash "${TSX}/build_release.sh"

# 3. A real .app bundle: an unbundled binary gets no Dock entry, no menu bar
#    and no accessibility identity.
BUNDLE="${TSX}/_build/macos/TaskDeskTsx.app"
rm -rf "${BUNDLE}"
mkdir -p "${BUNDLE}/Contents/MacOS" "${BUNDLE}/Contents/Resources"
install -m 755 "${TSX}/_build/release/taskdesk_tsx.exe" "${BUNDLE}/Contents/MacOS/TaskDeskTsx"
install -m 644 "${TSX}/dist/app.bundle.js" "${BUNDLE}/Contents/Resources/app.bundle.js"
cat > "${BUNDLE}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>TaskDesk TSX</string>
  <key>CFBundleExecutable</key>
  <string>TaskDeskTsx</string>
  <key>CFBundleIdentifier</key>
  <string>dev.z23cc.taskdesk.tsx</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>TaskDeskTsx</string>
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
# Signed after Info.plist is written: the signature seals it.
/usr/bin/codesign --force --sign - --timestamp=none \
  --identifier dev.z23cc.taskdesk.tsx "${BUNDLE}" >/dev/null 2>&1
/usr/bin/codesign --verify --deep --strict "${BUNDLE}"
APP_BIN="${BUNDLE}/Contents/MacOS/TaskDeskTsx"
APP_BUNDLE_JS="${BUNDLE}/Contents/Resources/app.bundle.js"

if [[ "${BUNDLE_ONLY}" -eq 1 ]]; then
  echo "== Signed ${BUNDLE} =="
  exit 0
fi

# 4. Attach to a server somebody else is running, if asked.
if [[ -n "${EXTERNAL_URL}" ]]; then
  exec "${APP_BIN}" --url "${EXTERNAL_URL}" --token "${TOKEN}" --bundle "${APP_BUNDLE_JS}"
fi

# 5. Otherwise bring up our own, on an ephemeral port.
mkdir -p "$(dirname "${DB_PATH}")"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
BASE_URL="http://127.0.0.1:${PORT}"
SERVER_LOG="${TSX}/_build/taskdesk-server.log"
"${SERVER_BIN}" --http --addr "127.0.0.1:${PORT}" --db "${DB_PATH}" >"${SERVER_LOG}" 2>&1 &
SERVER_PID=$!
APP_PID=""
CLEANED=0
cleanup() {
  [[ "${CLEANED}" -eq 1 ]] && return 0
  CLEANED=1
  if [[ -n "${APP_PID}" ]]; then
    kill "${APP_PID}" 2>/dev/null || true
    wait "${APP_PID}" 2>/dev/null || true
  fi
  kill "${SERVER_PID}" 2>/dev/null || true
  wait "${SERVER_PID}" 2>/dev/null || true
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 129' HUP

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
  exit 1
fi

echo "== TaskDesk on ${BASE_URL} (database ${DB_PATH}) =="
echo "   STDIO MCP: '${SERVER_BIN}' --stdio --db '${DB_PATH}' --subject agent-stdio"
"${APP_BIN}" --url "${BASE_URL}" --token "${TOKEN}" --bundle "${APP_BUNDLE_JS}" \
  --server-bin "${SERVER_BIN}" --db "${DB_PATH}" &
APP_PID=$!
wait "${APP_PID}"
