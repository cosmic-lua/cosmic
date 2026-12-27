#!/bin/sh
# Lays out in the new folder $1 the project of the store's program, cmd/boxes, and of the sign-in's, cmd/sign_in, for `cosmic build`, which takes none of cosmic's own tree, and cmd/deploy, which puts it at Cloudflare.
set -e
from=$(cd "$(dirname "$0")" && pwd)
mkdir "$1"; mkdir -p "$1/cmd" "$1/desktop/store" "$1/desktop/sign_in"
cp -R "$from/cmd/boxes" "$from/../sign_in/cmd/sign_in" "$from/../../cmd/deploy" "$1/cmd/"; cp "$from/boxes.tl" "$1/desktop/store/"; cp "$from/../sign_in/relay.tl" "$1/desktop/sign_in/"
