#!/bin/sh
# Publishes main's check memo ($FILE, the gzip of its checks.db) as the
# asset checks.db.gz of the release tagged check-memo, which a fresh
# clone downloads (internal/build/check_memo_seed.tl): only where $SHA,
# the commit whose push made it, comes after the commit of the memo
# published now (the asset's label), so a run that ends after a newer one
# never puts an older memo back. Not "only main's tip": main's ci takes
# about as long as the queue takes to land the next PR, so a tip rule
# would seldom publish. The release is no
# prerelease and never the latest, so neither promote.yml nor a reader of
# releases/latest sees it. The new asset is uploaded under a name of its
# own and renamed once the old one is gone, so a download finds a whole
# asset or, for a moment, none, which it reads as no memo.
set -eu

tag=check-memo
asset=checks.db.gz

# A failed gh call prints the reply's body (not --jq's answer) and its
# cause on stderr, so a 404's body tells "no release yet" apart from any
# other failure, which stops the run.
if ! id="$(gh api "repos/$REPO/releases/tags/$tag" --jq .id)"; then
  case "$id" in
  *'"status":"404"'*) id= ;;
  *)
    echo "check memo: cannot read the release $tag: $id" >&2
    exit 1
    ;;
  esac
fi
if [ -n "$id" ]; then
  published="$(gh api "repos/$REPO/releases/$id/assets?per_page=100" --jq ".[] | select(.name == \"$asset\") | .label // \"\"")"
  case "$published" in
  "$SHA")
    echo "check memo: $SHA's is published already"
    exit 0
    ;;
  ?*)
    # ahead: $SHA comes after the published commit.
    if ! status="$(gh api "repos/$REPO/compare/$published...$SHA?per_page=1" --jq .status)"; then
      echo "check memo: cannot compare $SHA with the published $published (the asset's label names no commit here?)" >&2
      exit 1
    fi
    if [ "$status" != ahead ]; then
      echo "check memo: $SHA is $status of the published $published: not published"
      exit 0
    fi
    ;;
  esac
fi
if [ -z "$id" ]; then
  id="$(gh api -X POST "repos/$REPO/releases" -f tag_name="$tag" -f target_commitish="$SHA" \
    -f name="check memo" -F prerelease=false -f make_latest=false \
    -f body="The tree checks' memo of main's last push, which a fresh clone's first cosmic fix downloads (internal/build/check_memo_seed.tl). Not a release of cosmic." \
    --jq .id)"
fi
gh api "repos/$REPO/releases/$id/assets?per_page=100" --jq ".[] | select(.name == \"$asset.new\") | .id" |
  while read -r stale; do gh api -X DELETE "repos/$REPO/releases/assets/$stale"; done
new="$(gh api -X POST "https://uploads.github.com/repos/$REPO/releases/$id/assets?name=$asset.new" \
  -H "Content-Type: application/gzip" --input "$FILE" --jq .id)"
gh api "repos/$REPO/releases/$id/assets?per_page=100" --jq ".[] | select(.name == \"$asset\") | .id" |
  while read -r old; do gh api -X DELETE "repos/$REPO/releases/assets/$old"; done
gh api -X PATCH "repos/$REPO/releases/assets/$new" -f name="$asset" -f label="$SHA" --jq .name >/dev/null
echo "check memo: published $SHA's as $tag/$asset ($(wc -c < "$FILE") bytes)"
