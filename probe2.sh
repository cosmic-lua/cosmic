#!/bin/bash
# Can an unsandboxed process find, by a marker rule, every process under one profile, setsid escapees too?
set -u
clang -O1 -o /tmp/check probe2.c || exit 1
D=$(mktemp -d); A=/private/var/empty/cosmic-run-AAAA; B=/private/var/empty/cosmic-run-BBBB
for m in A B; do
  M=$([ $m = A ] && echo $A || echo $B)
  printf '(version 1)\n(deny default)\n(import "system.sb")\n(allow process-fork)\n(allow process-exec)\n(allow file-read*)\n(allow file-write* (subpath "%s"))\n(allow file-read-data (literal "%s"))\n' "$D" "$M" > $D/$m.sb
done
# A: a shell that starts a setsid'd escapee (perl POSIX::setsid), then exits.
sandbox-exec -f $D/A.sb /bin/sh -c "perl -e 'use POSIX; fork and exit; POSIX::setsid(); \$0=\"escapee\"; open F, \">$D/esc.pid\"; print F \$\$; close F; sleep 120' & sleep 60 & echo \$! > $D/a.pid; wait" &
sandbox-exec -f $D/B.sb /bin/sleep 120 & echo $! > $D/b.pid
sleep 120 & echo $! > $D/plain.pid
sleep 3
echo "A sleep $(cat $D/a.pid) escapee $(cat $D/esc.pid) B $(cat $D/b.pid) plain $(cat $D/plain.pid)"
ps -o pid,ppid,pgid,sess,command -p $(cat $D/a.pid),$(cat $D/esc.pid),$(cat $D/b.pid) || true
/tmp/check $A $(cat $D/a.pid) $(cat $D/esc.pid) $(cat $D/b.pid) $(cat $D/plain.pid)
echo "--- with marker B"
/tmp/check $B $(cat $D/b.pid)
# Stop then kill what the scan finds for A.
for p in $(/tmp/check $A | awk '/marked pid/ {print $4}'); do kill -STOP $p; done
for p in $(/tmp/check $A | awk '/marked pid/ {print $4}'); do kill -KILL $p; done
sleep 1; echo "--- after kill"; /tmp/check $A $(cat $D/esc.pid)
kill $(cat $D/b.pid) $(cat $D/plain.pid) 2>/dev/null
