#!/bin/sh
# The steps of bench.yml, in a checkout's ci/ on the runner itself.
#
#     sh ../.github/scripts/bench.sh fetch|boot|compare
#
# `fetch` brings the commit AGAINST names on origin, a branch or a whole
# commit id, and writes `sha=` to $GITHUB_OUTPUT. `boot` builds this
# checkout's tool. `compare` times BENCHES, words with spaces between, on
# this checkout and on the commit OLD, for ROUNDS rounds.
set -eu
# A runner's steps run with umask 0, which bin/cosmic refuses for its build directory.
umask 022
cd ..
export COSMIC_ZIG_CACHE="${COSMIC_ZIG_CACHE_SEED-}/zig-cache"

case "${1-}" in
fetch)
  if [ -z "$AGAINST" ]; then
    echo "bench.sh: main has no commit it left main at: give \`against\`" >&2
    exit 2
  fi
  # A whole commit id as it is, any other word as a branch, so that none is a refspec, a tag or an option.
  want=$AGAINST
  if [ "${#want}" -ne 40 ] || [ -n "$(printf %s "$want" | tr -d 0-9a-f)" ]; then
    git check-ref-format "refs/heads/$want" || {
      echo "bench.sh: $want is no branch's name nor a whole commit id" >&2
      exit 2
    }
    want=refs/heads/$want
  fi
  # The depth leaves out the history, which a compare does not read.
  git fetch --quiet --no-tags --depth=1 origin "$want" || {
    echo "bench.sh: origin has no branch or whole commit id $AGAINST" >&2
    exit 2
  }
  sha=$(git rev-parse --verify 'FETCH_HEAD^{commit}')
  echo "sha=$sha" >> "$GITHUB_OUTPUT"
  git log -1 --format='old: %H %s' "$sha"
  git log -1 --format='new: %H %s' HEAD
  ;;
boot)
  # A bench runs once as a test first, in the test sandbox, which makes user namespaces: Ubuntu 24.04 refuses them.
  if [ -e /proc/sys/kernel/apparmor_restrict_unprivileged_userns ]; then
    sudo sysctl -qw kernel.apparmor_restrict_unprivileged_userns=0
  fi
  cosmic-ci zig-restat
  bin/zig build boot
  ;;
compare)
  # Runners of one name are not all one machine.
  if [ -e /proc/cpuinfo ]; then lscpu | grep -E '^(Model name|CPU\(s\)):'; else sysctl -n machdep.cpu.brand_string hw.ncpu; fi
  # A word each, and none a pattern of files.
  set -f
  # shellcheck disable=SC2086
  set -- $BENCHES
  if [ $# -eq 0 ]; then
    echo "bench.sh: \`benches\` names no file; every bench of the tree would take hours" >&2
    exit 2
  fi
  exec bin/cosmic test --bench --against "$OLD" --rounds "$ROUNDS" -- "$@"
  ;;
*)
  echo "usage: bench.sh fetch|boot|compare" >&2
  exit 2
  ;;
esac
