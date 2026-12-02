#!/usr/bin/env bash
# The upgrade test: installs TuneBouncer 0.1.0 from git, changes a setting,
# installs this checkout over it, and checks the setting is still there.
# Then puts the setting back. It changes the installed TuneBouncer on this Mac,
# which ends on this checkout's version. macOS only.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$here/.."
domain="com.captaincodeau.tunebouncer"
exe="${TUNEBOUNCER_APP_DIR:-$HOME/Applications}/TuneBouncer.app/Contents/MacOS/TuneBouncer"
# v0.1.0 by tag, or by its commit where a copy has no tags.
old_ref="v0.1.0"
git -C "$repo" rev-parse -q --verify "$old_ref^{commit}" >/dev/null || old_ref="b15eea4dd2e25e153dc045bc6427f42ec10f94f7"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/tunebouncer-upgrade.XXXXXX")" || { echo "FAIL cannot make a temp folder"; exit 1; }
orig="$(defaults read "$domain" logLevel 2>/dev/null || echo UNSET)"
cleanup() {
    if [ "$orig" = "UNSET" ]; then defaults delete "$domain" logLevel >/dev/null 2>&1
    else defaults write "$domain" logLevel -string "$orig"; fi
    [ -x "$exe" ] && "$exe" get logLevel >/dev/null 2>&1
    if [ -d "$tmp" ]; then
        if [ -x /usr/bin/trash ]; then /usr/bin/trash "$tmp" >/dev/null 2>&1
        else mkdir -p "$HOME/.Trash" && command mv "$tmp" "$HOME/.Trash/$(basename "$tmp")"; fi
    fi
}
trap cleanup EXIT
fail() { echo "FAIL $*"; exit 1; }

git -C "$repo" archive "$old_ref" | tar -x -C "$tmp" || fail "could not read $old_ref from git"
"$tmp/bin/tunebouncer" --install >/dev/null || fail "installing 0.1.0 failed"
[ "$("$exe" version)" = "0.1.0" ] || fail "0.1.0 is not the installed version"
new_level=detailed; [ "$orig" = "detailed" ] && new_level=quits
"$exe" set logLevel "$new_level" >/dev/null || fail "could not change logLevel on 0.1.0"
enabled_before="$("$exe" get enabled)"

"$repo/bin/tunebouncer" --install >/dev/null || fail "installing this checkout failed"
want="$(sed -n 's/^let tbVersion = "\(.*\)"/\1/p' "$repo/Sources/TuneBouncer.swift")"
[ "$("$exe" version)" = "$want" ] || fail "the upgrade did not install $want"
[ "$("$exe" get logLevel)" = "$new_level" ] || fail "logLevel was $new_level before the upgrade, $("$exe" get logLevel) after"
[ "$("$exe" get enabled)" = "$enabled_before" ] || fail "enabled changed in the upgrade"
"$exe" status >/dev/null || fail "the agent is not running after the upgrade"
echo "ok   upgrade 0.1.0 to $want kept logLevel=$new_level and enabled=$enabled_before; agent running"
