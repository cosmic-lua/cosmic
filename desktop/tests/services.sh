#!/bin/sh
# Starts the trial on the loopback: Headscale, the front door, two plain sites and the tabs site.
# `sh services.sh stop` ends them. Needs COSMIC (main of 2026-12-24 or later) and HEADSCALE.
D=$(cd "$(dirname "$0")" && pwd); cd "$D" || exit 1
if [ "$1" = stop ]; then [ -f pids ] && xargs kill < pids 2>/dev/null; rm -f pids; exit 0; fi
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy
rm -rf hs; mkdir -p hs log; : > pids; chmod 700 hs; rm -f door.db*
sed "s|@D@|$D|g" hs.yaml > hs/config.yaml
bg() { log=$1; shift; "$@" > "log/$log" 2>&1 & echo $! >> pids; }
up() { n=0; until grep -q '^up' "log/$1"; do n=$((n+1)); [ $n -gt 60 ] && { echo "$1 did not start"; tail -5 "log/$1"; exit 1; }; sleep .5; done; }
bg headscale "$HEADSCALE" serve -c hs/config.yaml
n=0; until "$HEADSCALE" -c hs/config.yaml health >/dev/null 2>&1; do n=$((n+1)); [ $n -gt 40 ] && { tail -5 log/headscale; exit 1; }; sleep .5; done
"$HEADSCALE" -c hs/config.yaml users create t >/dev/null 2>&1
AUTH=$("$HEADSCALE" -c hs/config.yaml preauthkeys create --user 1 --reusable --ephemeral --expiration 2h -o json 2>/dev/null | sed -n 's/.*"key": *"\([^"]*\)".*/\1/p'); export AUTH; echo "$AUTH" > hs/auth
export SITES="notes=notes:80,evil=evil:80" SETUP="${SETUP:-first-key-word}"
NAME=notes bg notes "$COSMIC" site.tl
NAME=evil bg evil "$COSMIC" site.tl
for s in notes evil; do up $s; done; echo "services are up"
