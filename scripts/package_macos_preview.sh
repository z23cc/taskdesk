#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  "") verify=0 ;;
  --verify) verify=1 ;;
  *) printf 'Usage: %s [--verify]\n' "$0" >&2; exit 2 ;;
esac
if [[ $# -gt 1 ]]; then
  printf 'Usage: %s [--verify]\n' "$0" >&2
  exit 2
fi
if [[ "$(uname -s)" != Darwin ]]; then
  printf 'The TaskDesk preview must be built on macOS.\n' >&2
  exit 1
fi

script_dir="$(cd -- "$(dirname -- "$0")" && pwd -P)"
root="$(cd -- "$script_dir/.." && pwd -P)"
dist="$root/_build/dist"
name="TaskDesk-macOS-Preview"

bash "$script_dir/run.sh" --bundle-only

mkdir -p -- "$dist"
staging="$(mktemp -d "$dist/.preview.XXXXXX")"
cold_dir=""
cleanup() {
  rm -rf -- "$staging"
  if [[ -n "$cold_dir" ]]; then
    rm -rf -- "$cold_dir"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

preview="$staging/$name"
zip="$staging/$name.zip"
mkdir -- "$preview"
app="$root/_build/macos/TaskDesk.app"
if [[ ! -s "$app/Contents/Resources/app.bundle.js" ]]; then
  printf 'The signed TaskDesk app is missing its TSX bundle.\n' >&2
  exit 1
fi
ditto "$app" "$preview/TaskDesk.app"
install -m 755 "$root/_build/native/debug/build/z23cc/taskdesk_server/cmd/main/main.exe" \
  "$preview/taskdesk-server"
install -m 755 "$script_dir/preview/start-taskdesk.sh" "$preview/start-taskdesk.sh"
install -m 644 "$script_dir/preview/PREVIEW-README.md" "$preview/PREVIEW-README.md"

{
  printf '\n## This build\n\n'
  for executable in TaskDesk.app/Contents/MacOS/TaskDesk taskdesk-server; do
    arch="$(lipo -archs "$preview/$executable")"
    min_os="$(vtool -show-build "$preview/$executable" | awk '$1 == "minos" {print $2}')"
    printf -- '- %s targets %s on macOS %s or newer.\n' "$executable" "$arch" "$min_os"
  done
} >> "$preview/PREVIEW-README.md"
ditto -c -k --norsrc --keepParent "$preview" "$zip"

if [[ "$verify" == 1 ]]; then
  cold_dir="$(mktemp -d '/tmp/taskdesk preview.XXXXXX')"
  (
    cd /tmp
    ditto -x -k "$zip" "$cold_dir"
    cd "$cold_dir"
    codesign --verify --deep --strict "$name/TaskDesk.app"
    printf 'PASS strict signature verification after extraction in /tmp\n'
    env -i PATH=/usr/bin:/bin TMPDIR="$PWD" "./$name/start-taskdesk.sh" --smoke
    printf 'PASS packaged TaskDesk.app smoke from /tmp\n'
  )
fi

rm -rf -- "${dist:?}/$name"
mv -- "$preview" "$dist/$name"
mv -f -- "$zip" "$dist/$name.zip"
printf 'Preview folder and ZIP are in %s\n' "$dist"
