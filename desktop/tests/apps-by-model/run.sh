#!/bin/sh
# Starts the page of gh-pages ($1) at 8090 and runs both arms, REPS times, LANES at a time. CLAUDE and OUT as apps.cjs takes them.
set -u
here=$(cd "$(dirname "$0")" && pwd); export OUT=${OUT:-/tmp/apps} MODEL=${MODEL:-haiku}
node "$here/serve.mjs" "$1/" 8090 & web=$!; trap 'kill $web' EXIT; sleep 1
for rep in $(seq 1 "${REPS:-3}"); do for task in ${TASKS:-groceries spending focus tip journal weather windows}; do for arm in ${ARMS:-page teal}; do echo "$arm $rep $task"; done; done; done |
  xargs -P "${LANES:-2}" -L 1 node "$here/apps.cjs"
