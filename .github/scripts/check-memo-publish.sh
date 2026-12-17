#!/bin/sh
# Publishes main's check memo ($FILE, the gzip of its checks.db) as the
# file checks.db.gz of one commit, with no parent, at the ref
# refs/check-memo/main, which a fresh clone reads and downloads from
# raw.githubusercontent.com (internal/build/check_memo_seed.tl). Not a
# release asset: the repository's releases are immutable, so an asset
# cannot be replaced. No clone or fetch of branches and tags brings the
# ref, and the commits it leaves behind are unreachable.
#
# Only where $SHA, the commit whose push made the memo, comes after the
# commit of the memo published now (named by the message of the ref's
# commit), so a run that ends after a newer one never puts an older memo
# back. Not "only main's tip": main's ci takes about as long as the queue
# takes to land the next PR, so a tip rule would seldom publish.
set -eu

ref=check-memo/main
name=checks.db.gz

# A failed gh call prints the reply's body (not --jq's answer) and its
# cause on stderr, so a 404's body tells "no memo yet" apart from any
# other failure, which stops the run.
if ! at="$(gh api "repos/$REPO/git/ref/$ref" --jq .object.sha)"; then
  case "$at" in
  *'"status":"404"'*) at= ;;
  *)
    echo "check memo: cannot read the ref $ref: $at" >&2
    exit 1
    ;;
  esac
fi
if [ -n "$at" ]; then
  message="$(gh api "repos/$REPO/git/commits/$at" --jq .message)"
  published="$(printf '%s\n' "$message" | sed -n 's/^check memo of \([0-9a-f]*\)$/\1/p')"
  case "$published" in
  "$SHA")
    echo "check memo: $SHA's is published already"
    exit 0
    ;;
  ?*)
    # ahead: $SHA comes after the published commit.
    # A published commit main no longer has (404) is replaced.
    if ! status="$(gh api "repos/$REPO/compare/$published...$SHA?per_page=1" --jq .status)"; then
      case "$status" in
      *'"status":"404"'*) status=ahead ;;
      *)
        echo "check memo: cannot compare $SHA with the published $published: $status" >&2
        exit 1
        ;;
      esac
    fi
    if [ "$status" != ahead ]; then
      echo "check memo: $SHA is $status of the published $published: not published"
      exit 0
    fi
    ;;
  esac
fi

body="$(mktemp)"
trap 'rm -f "$body"' EXIT
{
  printf '{"encoding":"base64","content":"'
  base64 -w0 "$FILE"
  printf '"}'
} > "$body"
blob="$(gh api -X POST "repos/$REPO/git/blobs" --input "$body" --jq .sha)"
printf '{"tree":[{"path":"%s","mode":"100644","type":"blob","sha":"%s"}]}' "$name" "$blob" > "$body"
tree="$(gh api -X POST "repos/$REPO/git/trees" --input "$body" --jq .sha)"
commit="$(gh api -X POST "repos/$REPO/git/commits" -f message="check memo of $SHA" -f tree="$tree" --jq .sha)"
if [ -n "$at" ]; then
  gh api -X PATCH "repos/$REPO/git/refs/$ref" -f sha="$commit" -F force=true --jq .object.sha >/dev/null
else
  gh api -X POST "repos/$REPO/git/refs" -f ref="refs/$ref" -f sha="$commit" --jq .object.sha >/dev/null
fi
echo "check memo: published $SHA's at refs/$ref ($commit, $(wc -c < "$FILE") bytes)"
