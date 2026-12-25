#!/bin/sh
# Lays out in out/ here, for Cloudflare, the version that the folder $1 has, which publish.sh made.
set -e
site=$(cd "$1" && pwd); cd "$(dirname "$0")"
version=$(sed -n 's/.*src="\/\{0,1\}\([0-9a-f]\{10\}\)\/app.js".*/\1/p' "$site/index.html")
[ -n "$version" ] || { echo "$1 has no version" >&2; exit 1; }
rm -rf out; mkdir out
cp -r "$site/$version" "$site/cards" "$site"/*.html "$site"/sw.js "$site"/app.webmanifest "$site"/icon-*.png out
[ ! -d "$site/your" ] || cp -r "$site/your" out
# A file may have 25 MiB there at most, and this has more. Without it `cosmic test` in a clone of cosmic compiles all first.
rm -f "out/$version/builds.db"
large=$(find out -type f -size +26214400c)
[ -z "$large" ] || { echo "too large for Cloudflare: $large" >&2; exit 1; }
cat > out/_headers <<END
/*
  X-Content-Type-Options: nosniff
  X-Robots-Tag: noindex
  Content-Security-Policy: frame-ancestors 'self'
/$version/*
  Cache-Control: public, max-age=31536000, immutable
END
# An address without .html, as GitHub Pages answers it. The last line is for a name that has no page of its own, once the page
# names its files from the root: one that does not would look for them in /your/.
{
  echo '/ /index.html 200'
  (cd out; ls your-*.html your/*.html 2>/dev/null) | while read -r page; do echo "/${page%.html} /$page 200"; done
  ! grep -q 'src="/[0-9a-f]\{10\}/app.js"' out/index.html || echo '/your/:name /index.html 200'
} > out/_redirects
echo "$version"
