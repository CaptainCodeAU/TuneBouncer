#!/usr/bin/env bash
# Live checks of 0.2.0's other changes, with TuneBouncer installed and on:
#   - Music set as the replacement app is not closed;
#   - opening TuneBouncer.app again shows a hidden menu-bar icon;
#   - Music started 7 times in a minute is closed every time, and "loop" is logged.
# Starts and stops Music; puts back the settings it changes. macOS only.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tb="$here/../bin/tunebouncer"
app="${TUNEBOUNCER_APP_DIR:-$HOME/Applications}/TuneBouncer.app"
music_running() { [ -n "$(pgrep -x Music)" ]; }
wait_music() {
    for _ in $(seq "$2"); do
        if [ "$1" = running ]; then music_running && return 0; else music_running || return 0; fi
        sleep 1
    done
    return 1
}
orig_repl="$("$tb" get replacementApp)"
orig_icon="$("$tb" get menuBarIcon)"
orig_level="$("$tb" get logLevel)"
# Which keys were stored at all: a key left unset takes its default, and
# "set" would write the default out as a stored key, so those are deleted again.
domain="com.captaincodeau.tunebouncer"
unset_keys=""
for k in replacementApp menuBarIcon logLevel; do
    defaults read "$domain" "$k" >/dev/null 2>&1 || unset_keys="$unset_keys $k"
done
restore() {
    "$tb" set replacementApp "${orig_repl:-off}" >/dev/null
    "$tb" set menuBarIcon "$orig_icon" >/dev/null
    "$tb" set logLevel "$orig_level" >/dev/null
    for k in $unset_keys; do defaults delete "$domain" "$k" >/dev/null 2>&1; done
    pkill -x Music
}
trap restore EXIT
fail() { echo "FAIL $*"; exit 1; }

"$tb" status >/dev/null || fail "the agent is not running; install it first: bin/tunebouncer --install"
[ "$("$tb" get enabled)" = "on" ] || fail "TuneBouncer is off; switch it on: tunebouncer on"
[ "$orig_level" = "off" ] && "$tb" set logLevel quits >/dev/null

# The replacement app is never closed.
"$tb" set replacementApp com.apple.Music >/dev/null
open -g -a Music
wait_music running 10 || fail "Music did not start"
sleep 4
music_running || fail "Music was closed though it is the replacement app"
"$tb" log 50 | grep -q "not closing com.apple.Music: it is the replacement app" || fail "no log line says Music is exempt"
"$tb" set replacementApp "${orig_repl:-off}" >/dev/null
pkill -x Music; wait_music gone 10
echo "ok   Music as the replacement app was not closed, and the log says why"

# Opening the app again shows the icon.
"$tb" set menuBarIcon off >/dev/null
sleep 1
open "$app"
sleep 3
[ "$("$tb" get menuBarIcon)" = "on" ] || fail "opening TuneBouncer.app again did not show the icon"
echo "ok   opening TuneBouncer.app again showed the hidden icon"

# The loop guard.
before="$("$tb" log 100000 | grep -c 'loop: com.apple.Music started')"
for _ in 1 2 3 4 5 6 7; do
    open -g -a Music
    wait_music running 10
    wait_music gone 10 || fail "Music was not closed in the loop"
done
after="$("$tb" log 100000 | grep -c 'loop: com.apple.Music started')"
[ "$after" -eq $((before + 1)) ] || fail "expected one new loop line, found $((after - before))"
echo "ok   Music started 7 times was closed every time; the loop was logged once"
