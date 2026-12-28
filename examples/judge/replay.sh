#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: replay.sh [--cwd DIR] [--limit N] [--skip-llm] [--format session|corpus] <jsonl-path>

Starts an ephemeral headless Jig core (--no-session) with your real init.lua
and active judge overlays, replays the transcript or corpus through the judge
without executing any tools, prints the JSON report, and stops the core.
EOF
  exit 2
}

cwd="$PWD"
limit=""
skip_llm="false"
format=""
path=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cwd) cwd="$2"; shift 2 ;;
    --limit) limit="$2"; shift 2 ;;
    --skip-llm) skip_llm="true"; shift ;;
    --format) format="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) path="$1"; shift ;;
  esac
done

[[ -n "$path" ]] || usage

jig_bin="${JIG_BIN:-jig}"
log_file="$(mktemp "${TMPDIR:-/tmp}/judge-replay.XXXXXX")"
sid=""

cleanup() {
  if [[ -n "$sid" ]]; then
    "$jig_bin" session stop "$sid" >/dev/null 2>&1 || true
  fi
  rm -f "$log_file"
}
trap cleanup EXIT

started="$("$jig_bin" session start --no-session --cwd "$cwd" --log-file "$log_file" --json)"
sid="$(printf '%s' "$started" | jq -r '.id')"

params="$(jq -n \
  --arg agent "$sid" \
  --arg path "$path" \
  --arg format "$format" \
  --arg limit "$limit" \
  --argjson skip_llm "$skip_llm" \
  '{
    agent: $agent,
    name: "judge.replay",
    args: (
      { path: $path, skip_llm: $skip_llm }
      + (if $format != "" then { format: $format } else {} end)
      + (if $limit != "" then { limit: ($limit | tonumber) } else {} end)
    )
  }')"

resp="$("$jig_bin" session rpc "$sid" action_run "$params" --attach --timeout 600)"
if printf '%s' "$resp" | jq -e '.error != null' >/dev/null 2>&1; then
  printf '%s\n' "$resp" | jq '.error' >&2
  exit 1
fi
printf '%s\n' "$resp" | jq '.result'
