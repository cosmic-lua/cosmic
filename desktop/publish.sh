#!/bin/sh
# Lays the page out in the folder $1, as gh-pages has it: index.html, and everything else in a folder named by what it
# holds, so that a cache never mixes two versions. The version before stays, for a cached index.html.
set -e
web=$(cd "$(dirname "$0")/web" && pwd); cd "$1"
version=$(cat "$web"/*.js "$web"/*.mjs "$web"/*.html "$web"/*.css "$web"/*.md "$web"/*.wasm "$web"/fonts/* | sha256sum | cut -c1-10)
before=$(sed -n 's/.*src="\([0-9a-f]\{10\}\)\/app.js".*/\1/p' index.html 2>/dev/null || true)
# The same version again leaves the one before as it is.
[ "$before" = "$version" ] || for old in ??????????; do [ -d "$old" ] && [ "$old" != "$before" ] && [ "$old" != "$version" ] && [ -f "$old/app.js" ] && rm -r "$old"; done
if [ ! -d "$version" ]; then
  # Whole, or not there: a run that is cut off leaves nothing that the next one takes for a version.
  rm -rf making; mkdir making; cp -r "$web/fonts" making/
  cp "$web"/*.js "$web"/*.mjs "$web"/frame.html "$web"/*.md "$web"/style.css "$web"/*.wasm making; chmod 644 making/*.*
  rm making/sw.js making/sw-off.js
  (cd making && find . -type f | sed 's|^\./||' | sort | sed 's/.*/"&"/' | paste -sd, | sed 's/.*/[&]/') > files.json && mv files.json making/
  mv making "$version"
fi
# What browsers ask for at the root alone. To end the service worker everywhere, publish sw-off.js as sw.js.
cp "$web/sw.js" "$web/app.webmanifest" "$web"/icon-*.png .
sed "s|href=\"style.css\"|href=\"$version/style.css\"|; s|src=\"app.js\"|src=\"$version/app.js\"|" "$web/index.html" > index.html
# The addresses of web/scenes.js: use.cosmic.as/a-database is a-database.html, the same page.
for scene in $(sed -n "s/^  '\([a-z-]*\)': {title.*/\1/p" "$web/scenes.js"); do cp index.html "$scene.html"; done
echo "$version"
