#!/bin/sh
# Runs the test modules of a root caller's sandbox paths as root, in a run
# that does not sandbox its workers (`COSMIC_TEST_SANDBOX=0`): a sandboxed
# worker is never root, so the full suite skips them. The tool is the one the
# build step made for the unprivileged runner (ci.yml's COSMIC_ROOT_TOOL);
# root keeps its caches apart, so it re-owns nothing of the runner's.
# ci.yml runs it in the leg's admin container (`leg-shell --admin`), which
# holds CAP_SYS_ADMIN and a /tmp that maps, so its idmapped mounts are made;
# a start it refuses (a cache leaf, a core's mode) fails here.
set -eu
[ "$(id -u)" -eq 0 ] || { echo 'root tests require root' >&2; exit 1; }
tool=${COSMIC_ROOT_TOOL:?set by the step that names the built tool}
proof=$(mktemp -d)
trap 'rm -rf "$proof"' EXIT HUP INT TERM
export XDG_CACHE_HOME="$proof/cache"
export COSMIC_PORTABLE_CACHE="$proof/cache/cores"
export COSMIC_TEST_SANDBOX=0
export COSMIC_VERDICT_CACHE=0
status=0
timeout 900 "$tool" test cosmic/child_policy_cosmic_test.tl cosmic/child_policy_user_test.tl \
  cosmic/child_policy_root_user_test.tl cosmic/child_policy_isolate_test.tl \
  cosmic/child_policy_grants_test.tl cosmic/child_policy_overflow_link_test.tl || status=$?
if [ "$status" -ne 0 ]; then
  echo "root-tests.sh: the root caller's tests failed as root (status $status; 124 is the 15 minute limit):" >&2
  echo "reproduce with: COSMIC_TEST_SANDBOX=0 bin/cosmic test cosmic/child_policy_*_test.tl, as root" >&2
fi
exit "$status"
