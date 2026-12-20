#!/bin/sh
# The weekly review's agent runs with no sandbox (ci/review.tl), and the
# runner's own user may sudo: as that user the agent could read the
# runner's memory, or change an action's code a later step runs, and so
# take the job's Actions runtime token, which saves caches that main's
# runs restore (security estimate D027). So it runs as a user of its own,
# which may not sudo, in a copy of the checkout that user owns.
#
#     sh .github/scripts/review-user.sh start   # before the review
#     sh .github/scripts/review-user.sh end     # after it, whatever its outcome
#
# `start` makes the user ($REVIEW_USER, home $REVIEW_HOME), copies the
# checkout to $REVIEW_HOME/cosmic, makes the directory the identity token
# is written to ($REVIEW_IDENTITY: the runner's user writes, the review's
# group reads), installs the pinned driver, which review.tl starts the
# agent by, root's and read-only, and boots the copy as that user. `end`
# ends every process of the user: none is left to touch what a later step
# runs. Run from the checkout's root, after the cosmic-driver action.
set -eu
# The system's own programs: none from a directory on the runner's PATH
# the agent's user might write.
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

user="$REVIEW_USER"
home="$REVIEW_HOME"

case "${1-}" in
start)
  # The runner's steps run with umask 0: nothing made here is left
  # writable by others after the check below.
  umask 022
  # No group beyond its own: not sudo, not docker, not adm. No skeleton:
  # the runner image's /etc/skel holds a .cache writable by others, which
  # bin/cosmic refuses to build in.
  sudo useradd --no-create-home --home-dir "$home" --shell /bin/bash "$user"
  # No job of its own that cron or at would start after its processes end.
  for deny in /etc/cron.deny /etc/at.deny; do
    printf '%s\n' "$user" | sudo tee -a "$deny" >/dev/null
  done
  sudo install -d -o "$user" -g "$user" -m 0700 "$home"
  # The runner image leaves system directories writable by others
  # (/usr/local/bin, /opt/pipx_bin, /usr/share, measured 2026-12-17), some
  # of them sticky (/opt/hostedtoolcache/Ruby/..., /var/crash, /run/lock):
  # a program planted there would run as the runner's user in a later
  # step, a sticky directory's too where a setup-* action puts it on PATH.
  # Each is closed, but for the shared scratch directories (/tmp, /var/tmp,
  # and /dev/shm under /dev, pruned below) and sockets, which hold no
  # program; docker's and containerd's image layers, which the user cannot
  # reach (0710), keep their own /tmp; then nothing outside them and the
  # user's own may be writable as the user, or the review does not start.
  # A snap's own /dev/null and the like, in its read-only image, are no
  # place to plant a program, and chmod cannot close them.
  sudo find / \( -path /proc -o -path /sys -o -path /dev -o -path /tmp -o -path /var/tmp -o -path /var/lib/docker \
    -o -path /var/lib/containerd \) -prune \
    -o -perm -0002 ! -type l ! -type s -exec chmod o-w {} + 2>/dev/null || true
  open=$(sudo -n -u "$user" -- find / \( -path /proc -o -path /sys -o -path /dev -o -path /tmp \
    -o -path /var/tmp -o -path "$home" \) -prune -o -writable ! -type l ! -type s ! -user "$user" \
    ! \( -type c -path "/snap/*" \) -print 2>/dev/null | head -20)
  if [ -n "$open" ]; then
    printf 'review-user.sh: %s can still write:\n%s\n' "$user" "$open" >&2
    exit 1
  fi
  sudo cp -a "$GITHUB_WORKSPACE" "$home/cosmic"
  sudo chown -R "$user:$user" "$home/cosmic"
  sudo install -d -o "$user" -g "$user" -m 0700 "$home/fixes"
  # bin/cosmic refuses a build directory its group or others may write;
  # made here, its mode is the one asked for, whatever umask runs later.
  sudo install -d -o "$user" -g "$user" -m 0700 "$home/.cache" "$home/.cache/cosmic"
  # setgid: each token file written there takes the review's group.
  sudo install -d -o "$(id -u)" -g "$user" -m 2750 "$REVIEW_IDENTITY"
  # The release itself, digest-checked: an entry point would run this
  # checkout's bin/cosmic-bootstrap, which the review's user cannot read.
  driver=$(COSMIC_BOOTSTRAP_VERIFY=1 XDG_CACHE_HOME="$RUNNER_TEMP/cache" sh bin/cosmic-bootstrap --raw-path)
  sudo install -o root -g root -m 0755 "$driver" /usr/local/bin/cosmic-review-driver
  # The runner's steps run with umask 0, which bin/cosmic refuses for its
  # build directory: the agent's user makes its files 022.
  sudo -u "$user" -H sh -c 'umask 022 && cd "$HOME/cosmic" && bin/cosmic --version'
  ;;
end)
  # A process may fork while the kill runs: again until none is left.
  # Locked and expired: nothing that asks PAM (cron) starts it again.
  sudo usermod -L -e 1 "$user" || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    # kill(-1) as the user reaches each of its processes under one lock,
    # so none forks past it; pkill -U, one whose real user it is.
    sudo -n -u "$user" -- /bin/kill -KILL -1 2>/dev/null || true
    sudo pkill -KILL -U "$user" || true
    if ! pgrep -U "$user" >/dev/null; then exit 0; fi
    sleep 1
  done
  echo "review-user.sh: processes of $user outlived ten kills" >&2
  exit 1
  ;;
*)
  echo "usage: review-user.sh start|end" >&2
  exit 2
  ;;
esac
