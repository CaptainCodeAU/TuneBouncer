#!/usr/bin/env bash
# The real test: with TuneBouncer installed and on, start Apple Music and check
# that it is closed within a few seconds and that a log line says so.
# macOS only. Starts Music (it is closed again at once).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tb="$here/../bin/tunebouncer"
fail() { echo "FAIL $*"; exit 1; }
music_running() { [ -n "$(pgrep -x Music)" ]; }

"$tb" status >/dev/null || fail "the agent is not running; install it first: bin/tunebouncer --install"
[ "$("$tb" get enabled)" = "on" ] || fail "TuneBouncer is off; switch it on: tunebouncer on"
level="$("$tb" get logLevel)"
[ "$level" = "off" ] && "$tb" set logLevel quits >/dev/null
before="$("$tb" log 100000 | grep -c 'closed com.apple.Music')"

open -g -a Music || fail "could not start Music"
for _ in 1 2 3 4 5 6 7 8 9 10; do
    sleep 1
    music_running || break
done
[ "$level" = "off" ] && "$tb" set logLevel off >/dev/null

music_running && fail "Music is still running after 10 seconds"
after="$("$tb" log 100000 | grep -c 'closed com.apple.Music')"
[ "$after" -gt "$before" ] || fail "Music closed, but no new log line says so"
echo "ok   Music was closed and logged: $("$tb" log 1)"
