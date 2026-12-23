#!/bin/sh
# Only this runner fixture runs as root; its fake phases prove they dropped.
# `changed`, a pull request's: only where the paths COSMIC_CI_FORMAT_CHANGED
# lists (ci/changed_paths.tl) hold one the proof stands on, or it names no list there is.
set -eu
list=${COSMIC_CI_FORMAT_CHANGED-}
if [ "${1-}" = changed ] && [ -r "$list" ] &&
  ! grep -Fqx -e ci/run_local.tl -e ci/run_local_proof.tl -e ci/cosmic-driver.pin -e bin/cosmic-bootstrap \
    -e ci/bootstrap-files.txt -e .github/scripts/leg-container.sh \
    -e .github/scripts/run-local-proof.sh "$list"; then
  echo "run-local-proof: nothing it proves changed"
  exit 0
fi
root=$(pwd -P)
driver=$(bin/cosmic-bootstrap)
proof=$(mktemp -d)
trap 'rm -rf "$proof"' EXIT HUP INT TERM
# A root proof cannot reuse the ordinary runner's portable core cache.
export XDG_CACHE_HOME="$proof/cache"
export COSMIC_PORTABLE_CACHE="$proof/cores"
# $driver is the entry point bin/cosmic-bootstrap prints, which holds a `--standalone`
# run to ci/bootstrap-files.txt, and runs the release without
# fetching it again into the cache exported above. The proof starts its runner with
# the same entry point.
"$driver" --standalone "$root/ci/run_local_proof.tl" "$root" "$driver"
