#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(mktemp -d /tmp/jig-fuzz.XXXXXX)
trap 'rm -rf "$root"' EXIT
bombadil terminal fuzz --specification "${BOMBADIL_SPEC:-$here/tui.ts}" --quiescence-timeout-ms 50 \
  --time-limit-run 30s "$@" -- "$here/jig.sh" "$PWD/zig-out/bin/jig" "$root"
