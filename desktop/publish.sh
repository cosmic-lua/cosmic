#!/bin/sh
# Lays the page out in the folder $1, as gh-pages has it: index.html, and everything else in a folder named by what it
# holds, so that a cache never mixes two versions. `files.json` there lists every other file of the version with its
# size. The version before stays, for a cached index.html.
set -e
here=$(cd "$(dirname "$0")" && pwd); web=$here/../cmd/cosmic/static/desktop; out=$here/out; cd "$1"
[ -f "$out/core.wasm" ] && [ -f "$out/pages/names.json" ] || { echo "programs.sh makes the programs first" >&2; exit 1; }
# The names count too, since the parts of a program are told apart by theirs.
version=$(for at in "$web" "$out"; do (cd "$at"; find . -type f ! -name '.*' | LC_ALL=C sort | xargs sha256sum); done | sha256sum | cut -c1-10)
before=$(sed -n 's/.*src="\/\{0,1\}\([0-9a-f]\{10\}\)\/app.js".*/\1/p' index.html 2>/dev/null || true)
# The same version again leaves the one before as it is.
[ "$before" = "$version" ] || for old in ??????????; do [ -d "$old" ] && [ "$old" != "$before" ] && [ "$old" != "$version" ] && [ -f "$old/app.js" ] && rm -r "$old"; done
if [ ! -d "$version" ]; then
  # The service worker does not keep launcher.bin, which `cosmic download` alone asks for.
  # Whole, or not there: a run that is cut off leaves nothing that the next one takes for a version.
  rm -rf making; mkdir making; cp -rL "$web/fonts" "$web/apps" "$out/cosmic" making/
  cp "$web"/*.js "$web"/*.mjs "$web"/frame.html "$web"/*.md "$web"/*.css "$out"/*.wasm "$out/launcher.bin" making; chmod -R a+rX making
  rm making/sw.js making/sw-off.js
  (cd making; find . -type f ! -name launcher.bin | LC_ALL=C sort | sed 's|^\./||' | while read -r name; do printf '%s"%s":%d' "$comma" "$name" "$(wc -c < "$name")"; comma=,; done | sed '1s/^/{/; $s/$/}/') > files.json
  mv files.json making/
  # What `cosmic test` in a clone of cosmic starts with (core/wasm/test_cache.mjs), which no start of the desktop reads.
  # In parts of the size that `builds` in kernel.js names, as Cloudflare takes no file over 25 MiB.
  [ ! -f "$out/builds.db" ] || { (cd making; split -b 20971520 -a 1 "$out/builds.db" builds.db.); chmod a+r making/builds.db.*; }
  mv making "$version"
fi
# What browsers ask for at the root alone. To end the service worker everywhere, publish sw-off.js as sw.js.
cp "$web/sw.js" "$web/app.webmanifest" "$web"/icon-*.png .
# An address that is no more has no page left here, which would name a version that is gone.
rm -rf ./*.html your
for kind in docs errors guides help; do rm -rf "$kind" "$kind.md"; done
sed "s|href=\"/style.css\"|href=\"/$version/style.css\"|; s|src=\"/app.js\"|src=\"/$version/app.js\"|" "$web/index.html" > index.html
# What the host answers any other address with: the page itself, which knows what to say to it (`spoken` in app.js).
cp index.html 404.html
# The pages to read (cmd/cosmic/pages.tl), which name the version's files.
cp -r "$out/pages/." .; chmod -R a+rX docs errors guides help
find docs errors guides help docs.html errors.html guides.html help.html -name '*.html' -exec sed -i -E "s@(href|src)=\"/(style\.css|pages\.css|pages\.js)\"@\1=\"/$version/\2\"@" {} +
# The addresses of cmd/cosmic/tabos/story.tl: use.cosmic.as/your/database is your/database.html, the same page with a preview of its own.
node "$here/cards.mjs" . index.html
echo "$version"
