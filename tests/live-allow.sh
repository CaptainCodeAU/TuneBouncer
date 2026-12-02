#!/usr/bin/env bash
# The live test of `tunebouncer allow`: with TuneBouncer installed and on,
# checks Music may run when allowed, and is closed again once the allowance
# ends. Starts and stops Music. Takes about a minute. macOS only.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tb="$here/../bin/tunebouncer"
fail() { "$tb" allow off >/dev/null 2>&1; pkill -x Music; echo "FAIL $*"; exit 1; }
music_running() { [ -n "$(pgrep -x Music)" ]; }
wait_music() { # wait_music running|gone SECONDS
    for _ in $(seq "$2"); do
        if [ "$1" = running ]; then music_running && return 0; else music_running || return 0; fi
        sleep 1
    done
    return 1
}

"$tb" status >/dev/null || fail "the agent is not running; install it first: bin/tunebouncer --install"
[ "$("$tb" get enabled)" = "on" ] || fail "TuneBouncer is off; switch it on: tunebouncer on"
enabled_was_unset=""
defaults read com.captaincodeau.tunebouncer enabled >/dev/null 2>&1 || enabled_was_unset=1
music_running && { pkill -x Music; wait_music gone 10 || fail "Music was running and would not stop"; }

# Until Music quits.
"$tb" allow | grep -q "until it quits" || fail "allow did not say until it quits"
open -g -a Music || fail "could not start Music"
wait_music running 10 || fail "Music did not start"
sleep 4
music_running || fail "Music was closed while allowed"
pkill -x Music
wait_music gone 10 || fail "Music did not quit"
sleep 2
[ "$("$tb" status --json | sed -n 's/.*"allowance": "\([^"]*\)".*/\1/p')" = "none" ] || fail "the allowance did not end when Music quit"
open -g -a Music
sleep 3
wait_music gone 10 || fail "Music was not closed after the allowance ended"
echo "ok   allow: Music ran until it quit, then was closed again"

# Timed.
"$tb" allow 12s >/dev/null || fail "allow 12s failed"
open -g -a Music
wait_music running 10 || fail "Music did not start under allow 12s"
sleep 3
music_running || fail "Music was closed during allow 12s"
wait_music gone 20 || fail "Music still ran 20 seconds after allow 12s should have ended"
echo "ok   allow 12s: Music ran, then was closed when the time was up"

# allow off ends it early.
"$tb" allow 10m >/dev/null
open -g -a Music
wait_music running 10 || fail "Music did not start under allow 10m"
"$tb" allow off >/dev/null
wait_music gone 10 || fail "Music still ran after allow off"
echo "ok   allow off: Music was closed again at once"

# While TuneBouncer is off, allow changes nothing.
"$tb" off >/dev/null
out="$("$tb" allow 5m)"
"$tb" on >/dev/null
# "on" stores enabled; if it was unset before (the default, on), unset it again.
[ -n "$enabled_was_unset" ] && defaults delete com.captaincodeau.tunebouncer enabled >/dev/null 2>&1
echo "$out" | grep -q "Changed nothing" || fail "allow while off did not say it changed nothing"
[ "$("$tb" status --json | sed -n 's/.*"allowance": "\([^"]*\)".*/\1/p')" = "none" ] || fail "allow while off set an allowance"
echo "ok   allow while off: says so and changes nothing"
