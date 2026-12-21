#!/bin/bash
# Can an unsandboxed process find, by a marker rule, every process under one profile, setsid escapees too?
set -u
mkdir -p /tmp/x; clang -O1 -o /tmp/check probe2.c || exit 1
D=$(realpath $(mktemp -d)); A=$D/mark-A; B=$D/mark-B; touch $A $B $A-not $B-not
mkdir -p $D/w
for m in A B; do
  M=$([ $m = A ] && echo $A || echo $B)
  printf '(version 1)\n(deny default)\n(import "system.sb")\n(allow process-fork)\n(allow process-exec)\n(allow file-read-metadata)\n(allow file-read* (subpath "/usr") (subpath "/bin") (subpath "/System") (subpath "/Library") (subpath "/private/etc") (subpath "/dev") (literal "/") (literal "/private") (literal "/private/var"))\n(allow file-read* (subpath "%s/w"))\n(allow file-write* (subpath "%s/w"))\n(allow file-read-data (literal "%s"))\n(deny file-read-data (literal "%s-not"))\n' "$D" "$D" "$M" "$M" > $D/$m.sb
done
# A: a shell that starts a setsid'd escapee (perl POSIX::setsid), then exits.
sandbox-exec -f $D/A.sb /bin/sh -c "/usr/bin/perl -e 'use POSIX; fork and exit; POSIX::setsid(); \$0=\"escapee\"; open F, \">$D/w/esc.pid\"; print F \$\$; close F; sleep 120' & sleep 60 & echo \$! > $D/w/a.pid; wait" &
sandbox-exec -f $D/B.sb /bin/sleep 120 & echo $! > $D/b.pid
sleep 120 & echo $! > $D/plain.pid
sleep 3
echo "A sleep $(cat $D/w/a.pid) escapee $(cat $D/w/esc.pid) B $(cat $D/b.pid) plain $(cat $D/plain.pid)"
ps -o pid,ppid,pgid,sess,command -p $(cat $D/w/a.pid),$(cat $D/w/esc.pid),$(cat $D/b.pid) || true
/tmp/check $A $(cat $D/w/a.pid) $(cat $D/w/esc.pid) $(cat $D/b.pid) $(cat $D/plain.pid)
echo "--- with marker B"
/tmp/check $B $(cat $D/b.pid)
# Stop then kill what the scan finds for A.
for p in $(/tmp/check $A | awk '/marked pid/ {print $3}'); do kill -STOP $p; done
for p in $(/tmp/check $A | awk '/marked pid/ {print $3}'); do kill -KILL $p; done
sleep 1; echo "--- after kill"; /tmp/check $A $(cat $D/w/esc.pid)
kill $(cat $D/b.pid) $(cat $D/plain.pid) 2>/dev/null
