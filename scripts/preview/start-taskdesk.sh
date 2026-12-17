#!/bin/bash
set -euo pipefail

smoke=0
case "${1:-}" in
  "") ;;
  --smoke) smoke=1 ;;
  *) printf 'Usage: %s [--smoke]\n' "$0" >&2; exit 2 ;;
esac
if [[ $# -gt 1 ]]; then
  printf 'Usage: %s [--smoke]\n' "$0" >&2
  exit 2
fi

bundle_dir="$(cd -- "$(dirname -- "$0")" && pwd -P)"
server_bin="$bundle_dir/taskdesk-server"
app_bin="$bundle_dir/TaskDesk.app/Contents/MacOS/TaskDesk"
runtime_dir="$(mktemp -d "${TMPDIR:-/tmp}/taskdesk-launch.XXXXXX")"
server_log="$runtime_dir/server.log"
server_pid=""
app_pid=""
# shellcheck disable=SC2329
cleanup() {
  if [[ -n "$app_pid" ]]; then
    kill "$app_pid" 2>/dev/null || true
    wait "$app_pid" 2>/dev/null || true
  fi
  if [[ -n "$server_pid" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf -- "$runtime_dir"
}
trap 'cleanup' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

if [[ "$smoke" == 1 ]]; then
  db="$runtime_dir/taskdesk.db"
else
  data_dir="$HOME/Library/Application Support/TaskDesk"
  mkdir -p -- "$data_dir"
  db="$data_dir/taskdesk.db"
fi

"$server_bin" --http --addr 127.0.0.1:0 --db "$db" >"$server_log" 2>&1 &
server_pid=$!
base_url=""
for ((attempt = 0; attempt < 100; attempt++)); do
  if ! kill -0 "$server_pid" 2>/dev/null; then
    break
  fi
  base_url="$(sed -nE 's|^Listening on (http://127\.0\.0\.1:[0-9]+)$|\1|p' "$server_log")"
  if [[ -n "$base_url" ]]; then
    break
  fi
  sleep 0.1
done

if [[ -z "$base_url" ]] ||
  ! curl --fail --silent --show-error --noproxy 127.0.0.1 --max-time 5 "$base_url/ping" >/dev/null; then
  printf 'TaskDesk server failed to start.\n' >&2
  cat "$server_log" >&2
  exit 1
fi

printf 'TaskDesk on %s (database %s)\n' "$base_url" "$db"
app_args=(--url "$base_url" --db "$db" --server-bin "$server_bin"
  --bundle "$bundle_dir/TaskDesk.app/Contents/Resources/app.bundle.js")
if [[ "$smoke" == 1 ]]; then
  curl --fail --silent --show-error --noproxy 127.0.0.1 --max-time 5 \
    --header 'Authorization: Bearer human-alice' "$base_url/tasks" >/dev/null
  printf 'PASS packaged server /ping and /tasks\n'
  app_args+=(--smoke)
fi

# Waiting on a background child lets Bash run the shutdown traps immediately.
"$app_bin" "${app_args[@]}" &
app_pid=$!
status=0
wait "$app_pid" || status=$?
app_pid=""
exit "$status"
