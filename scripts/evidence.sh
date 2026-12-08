#!/bin/sh
set -eu
cd "$(jj root)"
filter=${1:-}

change=$(jj log -r @ --no-graph -T 'change_id.short()')
title=$(jj log -r @ --no-graph -T 'description.first_line()')
parent=$(jj log -r @- --no-graph --limit 1 -T 'commit_id')
out=zig-out/evidence/$change.md
logs=$(mktemp -d "${TMPDIR:-/tmp}/jig-evidence.XXXXXX")
cleanup() { rm -rf "$logs"; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
mkdir -p zig-out/evidence

result() {
  if "$@" >"$logs/out" 2>&1; then echo passed; else echo failed; fi
}

fenced() {
  echo '```'
  tail -n "$1" "$logs/out"
  echo '```'
}

bench() {
  if [ -n "$filter" ]; then zig build bench -Dfilter="$filter"; else zig build bench; fi
}

{
  echo "# Evidence for $change: ${title:-(no description)}"
  echo
  echo "Parent: $(jj log -r @- --no-graph --limit 1 -T 'change_id.short() ++ " " ++ description.first_line()')"
  echo
  echo '## Diff'
  echo
  echo '```'
  jj diff --stat -r @
  echo '```'
  echo
  lint_status=$(result mise run lint)
  echo "## Lint: $lint_status"
  echo
  if grep -qE '^[A-Z][0-9]{3}: ' "$logs/out"; then
    grep -E '^[A-Z][0-9]{3}: ' "$logs/out" | sed 's/^/- /'
    echo
  fi
  if [ "$lint_status" = failed ]; then
    fenced 40
    echo
  fi
  echo '## Comment baselines'
  echo
  if jj diff -r @ --git lint/comments.zon >"$logs/out" 2>&1 && [ -s "$logs/out" ]; then
    echo '```diff'
    grep -E '^[-+] ' "$logs/out" || true
    echo '```'
  else
    echo 'Unchanged.'
  fi
  echo
  test_status=$(result mise run test)
  echo "## Tests: $test_status"
  echo
  if [ "$test_status" = failed ]; then
    fenced 40
    echo
  fi
  if jj diff -r @ --git -- 'glob:**/*.zig' | grep -E '^[-+]' | grep -qE 'concurrent|Mutex|Event|Queue|Group'; then
    tsan_status=$(result mise run test-tsan)
    echo "## ThreadSanitizer: $tsan_status"
    echo
    echo 'The diff changes code that uses concurrency.'
    if [ "$tsan_status" = failed ]; then
      echo
      fenced 40
    fi
  else
    echo '## ThreadSanitizer: skipped'
    echo
    echo 'The diff changes no code that uses concurrency.'
  fi
  echo
  echo '## Benchmarks'
  echo
  mkdir -p "$logs/parent"
  git --git-dir "$(jj git root)" archive "$parent" | tar -x -C "$logs/parent"
  if (cd "$logs/parent" && pnpm --dir src/web install --frozen-lockfile --offline && bench) >"$logs/before" 2>&1 &&
    bench >"$logs/after" 2>&1; then
    echo 'Times are the minimum and median CPU microseconds of one iteration. Allocations are exact.'
    echo
    echo '| Benchmark | Before us | After us | Allocations | Bytes |'
    echo '| --- | --- | --- | --- | --- |'
    awk 'FNR == 1 { file++ }
      {
        name = substr($0, 1, 32); sub(/ +$/, "", name)
        n = split(substr($0, 33), f, " ")
        if (n < 7 || f[1] !~ /^[0-9]+$/) next
        leak = (n >= 8 && f[8] == "LEAK") ? " LEAK" : ""
        if (file == 1) { before[name] = f[2] "-" f[3]; ba[name] = f[4]; bb[name] = f[6]; next }
        if (name in before) {
          printf "| %s | %s | %s-%s | %s -> %s | %s -> %s%s |\n", name, before[name], f[2], f[3], ba[name], f[4], bb[name], f[6], leak
        } else {
          printf "| %s | new | %s-%s | %s | %s%s |\n", name, f[2], f[3], f[4], f[6], leak
        }
      }' "$logs/before" "$logs/after"
  else
    echo 'The benchmarks failed:'
    echo
    echo '```'
    tail -n 20 "$logs/before" "$logs/after" 2>/dev/null
    echo '```'
  fi
} >"$out"

echo "$out"
