#!/usr/bin/env bash
# Builds TuneBouncer to a temp folder and runs its own checks. Needs no
# running Music and changes no installed setting. macOS only.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
exec "$here/../bin/tunebouncer" --selftest
