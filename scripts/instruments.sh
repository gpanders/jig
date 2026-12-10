#!/bin/sh
# Records an Instruments trace of jig's core and prints where it spent its time.
#
#   scripts/instruments.sh [session-id] [options]
#
# The core runs as jig serve --stdio and receives attach, subscribe, replay,
# and stop requests on standard input, so the trace covers startup, opening
# the session, and replay, ending when the core exits. Without a session id,
# the core starts without a session file.
#
# Spans need a build with -Dtrace. Samples need only symbols:
#
#   zig build -Dtrace -Doptimize=ReleaseFast
#
# Options:
#   --bin <path>         the jig binary (default: zig-out/bin/jig)
#   --output <path>      the trace (default: scratch/jig.trace)
#   --time-limit <secs>  the longest recording (default: 20)
#   --cwd <dir>          where the core runs, which picks the session directory
#
# The session directory follows the working directory, so run this from the
# project the session belongs to, or pass --cwd.
#
# This records startup. A run does not finish when jig is started by the
# recorder, so record every process instead and run jig yourself:
#
#   xcrun xctrace record --all-processes --output scratch/jig.trace --time-limit 20s &
#   sleep 2 && jig            # then use jig as usual
#
# To profile the TUI, start jig in a terminal and attach to it:
#
#   xcrun xctrace record --template 'Time Profiler' --attach "$(pgrep -n jig)" \
#       --output scratch/jig.trace --time-limit 30s

set -eu

bin=zig-out/bin/jig
output=scratch/jig.trace
time_limit=20
cwd=$(pwd)
session=

while [ $# -gt 0 ]; do
    case "$1" in
        --bin) bin=$2; shift 2 ;;
        --output) output=$2; shift 2 ;;
        --time-limit) time_limit=$2; shift 2 ;;
        --cwd) cwd=$2; shift 2 ;;
        -h|--help) sed -n '2,33p' "$0"; exit 0 ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) session=$1; shift ;;
    esac
done

command -v xcrun > /dev/null || { echo "xcrun not found: this needs macOS" >&2; exit 1; }
[ -x "$bin" ] || { echo "no binary at $bin: build it first" >&2; exit 1; }
bin=$(cd "$(dirname "$bin")" && pwd)/$(basename "$bin")
cwd=$(cd "$cwd" && pwd)
case "$output" in
    /*) ;;
    *) output=$(pwd)/$output ;;
esac
mkdir -p "$(dirname "$output")"
rm -rf "$output"

if [ -n "$session" ]; then
    set -- --session "$session"
else
    set -- --no-session
fi

script_dir=$(cd "$(dirname "$0")" && pwd)
requests=$(mktemp)
fifo=$requests.fifo
trap 'rm -f "$requests" "$fifo"' EXIT

# A regular file does not work here: the launched process reads it before the
# recorder starts and exits. A fifo keeps the launch waiting for the writer.
mkfifo "$fifo"
printf '{"id":1,"method":"attach","params":{"version":1,"name":"instruments"}}\n' > "$requests"
if [ -n "$session" ]; then
    printf '{"id":2,"method":"subscribe","params":{"agent":"%s"}}\n' "$session" >> "$requests"
    printf '{"id":3,"method":"replay","params":{"agent":"%s"}}\n' "$session" >> "$requests"
fi
# The core ends on `stop`, so the recording ends with it and not at the limit.
printf '{"id":4,"method":"stop"}\n' >> "$requests"
(cat "$requests" > "$fifo") &
writer=$!

cd "$cwd"
# The environment of this shell reaches the core, so HOME and XDG_STATE_HOME
# pick the config and the sessions.
if ! xcrun xctrace record --template 'Time Profiler' --launch \
    --output "$output" --time-limit "${time_limit}s" \
    --target-stdin "$fifo" --no-prompt \
    -- "$bin" serve --stdio --no-init "$@" > /dev/null; then
    echo "xctrace failed; its output was hidden. Run it by hand to see why." >&2
    exit 1
fi
wait "$writer" || true

echo
spans=$(python3 "$script_dir/profile.py" spans "$output")
printf '%s\n' "$spans"
if [ "$(printf '%s\n' "$spans" | wc -l)" -le 1 ]; then
    echo "no spans: build with -Dtrace to get them: zig build -Dtrace -Doptimize=ReleaseFast"
fi
echo
python3 "$script_dir/profile.py" samples "$output" 15
