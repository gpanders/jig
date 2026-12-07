#!/bin/sh
set -eu
jig=$1
root=$(mktemp -d "$2/run.XXXXXX")
mkdir -p "$root/home" "$root/tmp" "$root/work"
export HOME="$root/home"
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_STATE_HOME="$HOME/.local/state"
export XDG_DATA_HOME="$HOME/.local/share"
export XDG_CACHE_HOME="$HOME/.cache"
export XDG_RUNTIME_DIR="$root/tmp"
export TMPDIR="$root/tmp"
export EDITOR=true
cd "$root/work"
exec "$jig" --no-init --model fake
