#!/bin/sh
# Runs the test modules of a root caller's sandbox paths as root, in a run
# that does not sandbox its workers (`COSMIC_TEST_SANDBOX=0`): a sandboxed
# worker is never root, so the full suite skips them, or runs them as another
# user alone. A second run sandboxes
# its workers and tests what holds them. The tool is the one the
# build step made for the unprivileged runner (ci.yml's COSMIC_ROOT_TOOL);
# root keeps its caches apart, so it re-owns nothing of the runner's, and
# starts the compiles' as a copy of the runner's: the tool refuses a cache
# another user owns, and would compile the whole tree again.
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
if [ -f "${COSMIC_BUILD_CACHE-}" ]; then
  mkdir -m 0700 "$proof/build-cache"
  cp "$COSMIC_BUILD_CACHE" "$proof/build-cache/cache.db"
  export COSMIC_BUILD_CACHE="$proof/build-cache/cache.db"
fi
# A root caller's child runs as a user of its own, in whose namespace the
# runner is no one: it reaches the tool, and so starts it, only where every
# user may search the tool's directory and the two above it (cosmic/trees/ID),
# which the build makes 0700.
tree=$(dirname "$(dirname "$tool")")
trees=$(dirname "$tree")
chmod go+x "$tree" "$trees" "$(dirname "$trees")"
# The cgroup tests need the container's processes in a cgroup beside which more
# can be made: one with processes in it gives no controller to those beneath it.
# Docker mounts the container's own cgroups read-only. On a host whose
# services have cgroups nothing is moved, and those tests fail for want of it.
if grep -qx '0::/' /proc/self/cgroup; then
  mount -o remount,bind,rw /sys/fs/cgroup
  mkdir -p /sys/fs/cgroup/cosmic-tests
  while read -r pid; do
    # One that has ended since the read is left out.
    echo "$pid" > /sys/fs/cgroup/cosmic-tests/cgroup.procs || true
  done < /sys/fs/cgroup/cgroup.procs
fi
status=0
# The leg whose promises (ci/capabilities.json's list, which
# internal/build/workflows_test.tl holds this one to) fail a test that skips
# for want of one of them, such as a root worker.
COSMIC_TEST_LEG=linux-x86_64-root \
COSMIC_TEST_PROMISES=root,sandbox,landlock,userns,nest,path:/bin/sh,path:/usr/bin/setpriv,loopback,path:/sys/fs/cgroup/cosmic-tests/cgroup.procs \
timeout 900 "$tool" test cosmic/child_policy_cosmic_test.tl cosmic/child_policy_user_test.tl \
  cosmic/child_policy_root_user_test.tl cosmic/child_policy_isolate_test.tl \
  cosmic/child_policy_grants_test.tl cosmic/child_policy_overflow_link_test.tl \
  cosmic/child_policy_cgroup_test.tl \
  cosmic/child_policy_nest_test.tl:test_nest_hands_no_terminal_opened_for_its_path_alone \
  cosmic/child_policy_nest_test.tl:test_nest_hands_no_device_open_one_way \
  cosmic/tailscale_owner_test.tl cosmic/child_layers_test.tl cosmic/sandbox_caps_closed_test.tl \
  cosmic/child_policy_nest_sysfs_test.tl \
  cosmic/child/hold_test.tl:test_a_root_caller_s_tmp_is_removed_and_not_what_is_at_its_name \
  cmd/cosmic/sandbox_seal_tool_test.tl cmd/cosmic/sandbox_nest_tool_test.tl \
  cmd/cosmic/sandbox_test.tl:test_explain_prints_the_layers_and_starts_nothing \
  ci/bootstrap_test.tl:test_a_stamp_another_user_owns_is_not_taken \
  internal/build/entrypoint_test.tl:test_a_kept_answer_another_user_owns_is_not_taken \
  internal/build/host_requires_test.tl:test_root_and_proc_follow_the_host || status=$?
if [ "$status" -ne 0 ]; then
  echo "root-tests.sh: the root caller's tests failed as root (status $status; 124 is the 15 minute limit):" >&2
  echo "reproduce with: COSMIC_ROOT_TOOL=<the built cosmic> sh .github/scripts/root-tests.sh, as root" >&2
fi
# A sandboxed worker of a root runner runs a copy of the core that no other
# runner's does (/run/cosmic-sandbox-cores), so its hold is probed here too. A host
# without Landlock fails the run rather than skip it (COSMIC_TEST_PROMISES).
held=0
COSMIC_TEST_SANDBOX=1 COSMIC_TEST_PROMISES=landlock timeout 300 "$tool" test internal/build/test_hold_probe_test.tl || held=$?
if [ "$held" -ne 0 ]; then
  echo "root-tests.sh: a root runner's sandboxed worker failed its hold's tests (status $held; 124 is the 5 minute limit):" >&2
  echo "reproduce with: COSMIC_TEST_SANDBOX=1 bin/cosmic test internal/build/test_hold_probe_test.tl, as root" >&2
  [ "$status" -ne 0 ] || status=$held
fi
exit "$status"
