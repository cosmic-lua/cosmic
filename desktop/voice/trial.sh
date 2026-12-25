#!/bin/sh
# Lays out in the folder $1 what https://use.cosmic.as/voice/ has: the engine, which build.sh made, and a page to try it with.
set -e
here=$(cd "$(dirname "$0")" && pwd); web=$here/../../cmd/cosmic/static/desktop
name=$(sed -n 's,.*/voice/\([0-9a-f]\{10\}\.wasm\).*,\1,p' "$web/voice.js")
[ -f "$here/out/$name" ] || { echo "build.sh makes $name first" >&2; exit 1; }
mkdir -p "$1"; cp "$here/out/$name" "$here/index.html" "$here/trial.js" "$web/hear.js" "$web/voice.js" "$web/voice-worker.js" "$1"
