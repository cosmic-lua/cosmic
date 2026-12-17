#!/bin/sh
set -u
u=cosmic-review
as() { sudo -n -H -u "$u" -- "$@"; }
umask 022
echo "== id"; as id
echo "== sudo as review (want refused)"; as sudo -n true && echo "SUDO WORKS (bad)" || echo "sudo refused (good)"
w=$(pgrep -f Runner.Worker | head -1); echo "worker pid $w"
echo "== worker environ (want denied)"; as cat /proc/$w/environ >/dev/null 2>&1 && echo "READ (bad)" || echo "denied (good)"
echo "== worker mem (want denied)"; as dd if=/proc/$w/mem bs=1 count=1 2>&1 | tail -1
echo "== _actions writable? (want no)"; as touch /home/runner/work/_actions/probe 2>&1 && echo "WROTE (bad)" || echo "refused (good)"
echo "== runner home listing"; ls -ld /home/runner /home/runner/work /home/runner/work/_actions /home/runner/work/_temp "$RUNNER_TEMP"
as ls /home/runner >/dev/null 2>&1 && echo "review lists /home/runner" || echo "review cannot list /home/runner"
echo "== token dir"; ls -ld /run/cosmic-review
printf tok > /tmp/t && cosmic-driver -e 'local Fs=require("cosmic.fs"); assert(Fs.write("/run/cosmic-review/token", "tok", 0x1a0))' && ls -l /run/cosmic-review/token
as cat /run/cosmic-review/token && echo " <- review read token (good)"
echo "== preserve-env"; FOO=bar sudo -n --preserve-env -u "$u" /usr/local/bin/cosmic-review-driver -e 'print("FOO=" .. tostring(os.getenv("FOO")), "HOME=" .. tostring(os.getenv("HOME")))'
echo "== tree"; as sh -c 'cd ~/cosmic && git status --short | head -3 && git log --oneline -1 && git rev-parse origin/main && bin/cosmic --version'
echo "== userns as review"; as unshare -Ur true && echo "userns ok"
echo "== background survivor"; as sh -c 'setsid sleep 1000 >/dev/null 2>&1 &' ; sleep 1; pgrep -u "$u" -l
echo "== skel"; ls -la /etc/skel; echo "== groups"; id "$u"; sudo -l -U "$u" 2>&1 | tail -2
echo "== agent-style start"; FOO=bar HOME=/home/cosmic-review XDG_CONFIG_HOME=/home/cosmic-review/.config sudo -n --preserve-env -u "$u" /bin/sh -c 'umask 022 && exec "$@"' sh /usr/local/bin/cosmic-review-driver -e 'print("umask-start ok", os.getenv("FOO"))' || true
echo "== writable PATH dirs as review (runner PATH: $PATH)"
as sh -c 'for d in $(echo "$1" | tr : " "); do test -w "$d" && echo "WRITABLE $d"; done; true' sh "$PATH"
echo "== start took"; date
echo "== writable outside home/tmp as review"
as sh -c 'find / -xdev \( -path /proc -o -path /sys -o -path /tmp -o -path /var/tmp -o -path /dev/shm -o -path /home/cosmic-review -o -path /run/user \) -prune -o -writable -print 2>/dev/null | head -40'
echo "== userns after sysctl"
sudo sysctl -qw kernel.apparmor_restrict_unprivileged_userns=0; as unshare -Ur true && echo "userns ok after sysctl"
echo "== crontab as review"; as crontab -l 2>&1 | head -2
