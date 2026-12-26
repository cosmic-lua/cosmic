#!/bin/sh
# What the job `deploy` of desktop.yml does with Cloudflare's token: puts the store there, from STORE, and then the site, from SITE.
set -eu
# It keeps its files there, and its secret OWNER. The cosmic is main's own, of the job `site`.
chmod +x "$STORE/cosmic"
(cd "$STORE/project" && ../cosmic deploy --name cosmic-boxes cmd/boxes)
# The site goes up only beside a store that refuses who does not sign, as it may ask what only the newer one knows.
code=
for _ in 1 2 3 4 5 6; do
  code=$(curl -sS --max-time 20 -o "$RUNNER_TEMP/answer" -w '%{http_code}' "https://cosmic-boxes.cosmic-as.workers.dev/1/$(printf '%064d' 0)") || true
  [ "$code" != 401 ] || break
  sleep 10
done
[ "$code" = 401 ] || { echo "the store answers $code; desktop/store/README.md says how a person gives it OWNER"; cat "$RUNNER_TEMP/answer"; exit 1; }
CONFIG=$SITE/wrangler.json cosmic-ci cloudflare-deploy
