#!/bin/sh
# Runs ci.yml's Linux legs in their image on a container of their own,
# started by a step rather than by the job's `container:`, which the
# runner creates before any step can set up its host (see the platform
# job's comment on the sandbox): the host's actions (checkout, caches,
# uploads) run on the host, and every `run` step runs in the container,
# through the shell this installs.
#
#     sh .github/scripts/leg-container.sh start IMAGE
#     leg-shell [--root | --admin] SCRIPT
#
# `start`, from the checkout's root on the host, pulls IMAGE (logged in
# to ghcr.io as $ACTOR with $TOKEN, and out again) and starts it as the
# container `cosmic-leg` with the options this file names -- none from
# its caller, so this file's hash names every one -- then puts
# `leg-shell` on the job's PATH ($GITHUB_PATH). The container holds
# $GITHUB_WORKSPACE's parent and $RUNNER_TEMP at their host paths, so
# the checkout, the caches the host restored, the runner's script and
# file-command files (GITHUB_ENV, GITHUB_OUTPUT, GITHUB_STEP_SUMMARY,
# ...) are where a step and an action alike find them, and its /tmp is
# $RUNNER_TEMP/leg/tmp (see below); --init puts a
# reaper at PID 1, as the job's container had. It runs on Docker's
# default bridge network, as a job container's network of its own
# would, with nothing else on it. The first `leg-shell --admin` starts
# `cosmic-leg-admin` beside it: the same image with the same options and
# binds, and CAP_SYS_ADMIN (see below). ci.yml removes both (`docker rm
# -f cosmic-leg cosmic-leg-admin`) before the job's last step.
#
# `leg-shell SCRIPT`, a step's shell (`leg-shell {0}`), runs `sh -e
# SCRIPT` in the container as `runner`, the unprivileged builder a
# step creates first; `--root` runs it as root, for that step;
# `--admin` runs it as root in `cosmic-leg-admin`, for the root tests
# alone. It runs
# where the step does (its working-directory), and passes the step's
# variables whose names the runner, the job or the driver use --
# GITHUB_*, RUNNER_*, COSMIC_*, CI, TARGET, XDG_CACHE_HOME -- as a job
# container's steps took them; a step's variable named otherwise does
# not reach the container, so add its name below. PATH is the image's,
# after what steps from `start` on added to the job's ($GITHUB_PATH),
# as a job container's was: a step's PATH is those additions, then the
# PATH `start` ran with, which `start` records. So a directory a step
# added before `start` is part of that record and never reaches the
# container, which is right, as it names the host's; one added after
# `start` does, and must be where the container has it too (under
# $RUNNER_TEMP or the workspace, as cosmic-driver.sh's is).
set -eu

container=cosmic-leg
state=$RUNNER_TEMP/leg

# Starts the leg's image as the container `$1`, with the options `start`
# says why of, and more (`--cap-add SYS_ADMIN` for the admin container).
run_container() {
  name=$1
  shift
  docker run -d --name "$name" --init --security-opt systempaths=unconfined \
    --security-opt "seccomp=$RUNNER_TEMP/seccomp.json" --security-opt apparmor=cosmic-leg "$@" \
    -v "$(dirname "$GITHUB_WORKSPACE"):$(dirname "$GITHUB_WORKSPACE")" -v "$RUNNER_TEMP:$RUNNER_TEMP" \
    -v "$state/tmp:/tmp" --entrypoint tail "$(cat "$state/image")" -f /dev/null >/dev/null
}

if [ "${1-}" = start ]; then
  [ $# -eq 2 ] || { echo "usage: leg-container.sh start IMAGE" >&2; exit 2; }
  image=$2
  echo "$TOKEN" | docker login ghcr.io -u "$ACTOR" --password-stdin
  # A pull that fails (ghcr.io's token endpoint has dropped the
  # connection: todo ci-leg-setup-ghcr-pull-eof) is tried again after
  # 10 s and then 30 s; the third failure fails the step.
  for wait in 10 30 ''; do
    pulled=0
    docker pull -q "$image" || pulled=$?
    [ "$pulled" -ne 0 ] && [ -n "$wait" ] || break
    echo "leg-container.sh: docker pull exited $pulled; trying again in $wait s" >&2
    sleep "$wait"
  done
  docker logout ghcr.io
  [ "$pulled" -eq 0 ] || exit "$pulled"
  mkdir -p "$state/bin"
  # What spawn's sandbox needs of the host and the container, each said
  # in ci.yml's comment on the platform job's sandbox: the host's
  # restriction of unprivileged user namespaces off, a seccomp profile
  # that lets a user namespace be made, and an AppArmor profile that
  # lets it mount. Every option the container starts with is here, so
  # the hash of this file names it (ci.yml's "name the leg's container").
  [ ! -e /proc/sys/kernel/apparmor_restrict_unprivileged_userns ] ||
    sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
  sh .github/scripts/seccomp-profile.sh "$RUNNER_TEMP/seccomp.json"
  # The container's AppArmor profile: Docker's own (docker-default, as
  # moby's profiles/apparmor/template.go writes it) with mount, umount,
  # pivot_root and userns allowed, which a confined child needs to place
  # its own root and /proc (core/sandbox_root.c); the rest of
  # docker-default's denials (writes under /proc and /sys, /proc/kcore,
  # /sys/firmware, /sys/kernel/security) hold, where
  # apparmor=unconfined dropped them all.
  sudo apparmor_parser -r /dev/stdin <<'PROFILE'
#include <tunables/global>
profile cosmic-leg flags=(attach_disconnected,mediate_deleted) {
  #include <abstractions/base>
  network,
  capability,
  file,
  umount,
  mount,
  pivot_root,
  userns,
  signal (receive) peer=unconfined,
  signal (send,receive) peer=cosmic-leg,
  deny @{PROC}/* w,
  deny @{PROC}/{[^1-9],[^1-9][^0-9],[^1-9s][^0-9y][^0-9s],[^1-9][^0-9][^0-9][^0-9/]*}/** w,
  deny @{PROC}/sys/[^k]** w,
  deny @{PROC}/sys/kernel/{?,??,[^s][^h][^m]**} w,
  deny @{PROC}/sysrq-trigger rwklx,
  deny @{PROC}/kcore rwklx,
  deny /sys/[^f]*/** wklx,
  deny /sys/f[^s]*/** wklx,
  deny /sys/fs/[^c]*/** wklx,
  deny /sys/fs/c[^g]*/** wklx,
  deny /sys/fs/cg[^r]*/** wklx,
  deny /sys/firmware/** rwklx,
  deny /sys/devices/virtual/powercap/** rwklx,
  deny /sys/kernel/security/** rwklx,
  ptrace (trace,read,tracedby,readby) peer=cosmic-leg,
}
PROFILE
  # systempaths=unconfined: Docker masks parts of a container's /proc
  # (binding /dev/null over /proc/kcore, /proc/keys and the like, and
  # /proc/sys read-only), and the kernel lets a user namespace mount a
  # procfs of its own only where the one it has is wholly visible
  # (mount_too_revealing; subset=pid does not escape it). Without it, a
  # confined child falls back to the container's /proc, read-only
  # (core/sandbox_root.c's `place_proc`), so it sees the container's
  # processes and cannot confine one of its own. The container's own
  # user is unprivileged for every step but the builder's creation, and
  # its /proc/sys is root's to write, as on the host.
  #
  # /tmp is a directory of the host's, on its ext4. The container's own
  # /tmp is on Docker's overlayfs, which refuses an idmapped mount (EINVAL;
  # probed on a hosted runner's kernel 7.0, 2026-12-20): with it, every
  # sandbox test that maps a scratch directory to the sandbox's user
  # skipped on this leg.
  #
  # An idmapped mount of that ext4 is made in the container's mount
  # namespace, which is the host's user namespace's: it needs CAP_SYS_ADMIN
  # there (EPERM without, the root tests' run 2026-12-20). So the root
  # tests (.github/scripts/root-tests.sh) run in a second container,
  # `cosmic-leg-admin`, which holds it and which their step starts
  # (`leg-shell --admin`), so no other job has one; every other step runs
  # in `cosmic-leg`, which does not. In cosmic-leg-admin root is near the
  # host's own root, on pull requests too (Will chose that, 2026-12-20),
  # which the job's ephemeral runner bounds.
  mkdir -p "$state/tmp"
  chmod 1777 "$state/tmp"
  printf '%s' "$image" > "$state/image"
  run_container "$container"
  # What a later step's PATH adds to this one's is what the steps
  # between added to the job's; the image's own follows it in the
  # container (see above).
  printf '%s' "$PATH" > "$state/host-path"
  docker exec "$container" sh -c 'printf %s "$PATH"' > "$state/container-path"
  cp .github/scripts/leg-container.sh "$state/bin/leg-shell"
  chmod 755 "$state/bin/leg-shell"
  echo "$state/bin" >> "$GITHUB_PATH"
  exit 0
fi

user=runner
case ${1-} in
  --root) user=root; shift ;;
  --admin)
    user=root
    container=$container-admin
    shift
    docker inspect "$container" >/dev/null 2>&1 || run_container "$container" --cap-add SYS_ADMIN
    ;;
esac
[ $# -eq 1 ] || { echo "usage: leg-shell [--root | --admin] SCRIPT" >&2; exit 2; }
script=$1

host_path=$(cat "$state/host-path")
case $PATH in
  *"$host_path") added=${PATH%"$host_path"} ;;
  *) echo "leg-shell: this step's PATH does not end with the job's first: $PATH" >&2; exit 2 ;;
esac

set --
for name in $(awk 'BEGIN { for (name in ENVIRON) print name }'); do
  case $name in
    GITHUB_* | RUNNER_* | COSMIC_* | CI | TARGET | XDG_CACHE_HOME) set -- "$@" -e "$name" ;;
  esac
done
exec docker exec -u "$user" -w "$(pwd)" -e "PATH=$added$(cat "$state/container-path")" "$@" \
  "$container" sh -e "$script"
