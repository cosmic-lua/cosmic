#!/bin/sh
# Lays out in out/ here, for Cloudflare, the site that the folder $1 has, as publish.sh made it.
set -e
site=$(cd "$1" && pwd); cd "$(dirname "$0")"
version=$(sed -n 's/.*src="\/\([0-9a-f]\{10\}\)\/app.js".*/\1/p' "$site/index.html")
[ -f "$site/$version/app.js" ] || { echo "$1 has no version" >&2; exit 1; }
rm -rf out; mkdir out
cp -r "$site"/* out
# What is there for GitHub alone.
rm -rf out/CNAME out/README.md out/source
# Versions from before publish.sh cut it in parts have it whole, and a file may have 25 MiB there at most.
rm -f out/??????????/builds.db
large=$(find out -type f -size +26214400c)
[ -z "$large" ] || { echo "too large for Cloudflare: $large" >&2; exit 1; }
cd out
# no-transform: Cloudflare writes nothing of its own into a page. A version's files never change, and it may pack them.
{
  cat <<END
/*
  X-Content-Type-Options: nosniff
  Content-Security-Policy: frame-ancestors 'self'
https://cosmic-desktop.cosmic-as.workers.dev/*
  X-Robots-Tag: noindex
END
  for page in / /index.html /invite /invite.html '/your/*' '/your-*' /voice/ '/try/*' '/docs*' '/errors*' '/guides*' '/help*'; do printf '%s\n  Cache-Control: public, max-age=0, must-revalidate, no-transform\n' "$page"; done
  for old in ??????????; do
    [ -f "$old/app.js" ] || continue
    printf '/%s/*\n  Cache-Control: public, max-age=31536000, immutable\n' "$old"
    # In place of the line above, not joined to it. sw.js keeps no version whose files have another size than files.json says.
    printf '/%s/frame.html\n  ! Cache-Control\n  Cache-Control: public, max-age=31536000, immutable, no-transform\n' "$old"
  done
} > _headers
mkdir text; mv try text/
for kind in docs errors guides help; do mkdir text/$kind; mv $kind/*.md text/$kind/; cp $kind/404.html text/$kind/; done
# A folder's page and an address without .html, as GitHub Pages answers them. `/your/:name` is for a name that has no page of its
# own, and would take the pages that lie there too.
{
  find . -name index.html ! -path './??????????/*' | sed 's|^\.\(.*/\)index\.html$|\1 &|; s| \.| |; s|$| 200|'
  for page in *.html your/*.html; do case $page in index.html|404.html) ;; *) echo "/${page%.html} /$page 200";; esac; done
  [ ! -f voice/index.html ] || echo '/voice /voice/ 301'
  for page in your/*.html; do echo "/$page /$page 200"; done
  echo '/your/:name /index.html 200'
  # The pages to read are too many for a line each. A name that has none is answered with 404.html of its folder, as 404.
  # `/docs/:name.md /docs/:name.md` after `/docs/:name` worked in `wrangler dev` and not online, where a rule to itself may be
  # dropped, or the rules sorted. So the texts lie in text/, and `:a` comes first in both orders.
  for kind in docs errors guides help; do printf '/%s/ /%s 301\n/%s/:a.md /text/%s/:a.md 200\n/%s/:name /%s/:name.html 200\n' $kind $kind $kind $kind $kind $kind; done
  printf '/try/:a.txt /text/try/:a.txt 200\n/try/:name /index.html 200\n'
} > _redirects
echo "$version"
