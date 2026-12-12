#!/bin/sh
# Round 2: deny process-info* then allow pidinfo for self; tools; sysctl name filters.
set -u
cc -O1 -o /tmp/pidinfo probe/pidinfo.c || exit 1
sleep 300 & other=$!
head='(version 1)
(deny default)
(allow file-read-metadata)
(allow file-read*)
(allow process-exec)
(allow process-fork)
(allow sysctl-read)
(allow signal (target self))'
for mid in "(allow process-info-pidinfo (target self))" \
  "(deny process-info*)
(allow process-info-pidinfo (target self))" \
  "(deny process-info*)
(allow process-info-pidinfo (target self))
(deny sysctl-read (sysctl-name-prefix \"kern.proc\"))" \
  "(deny process-info*)
(allow process-info-pidinfo (target self))
(deny sysctl-read (sysctl-name \"kern.procargs2\"))" \
  ; do
  echo "=== profile mid: $mid" | tr '\n' ' '; echo
  for t in self "" "$other"; do
    echo "--- target ${t:-ppid}"
    sandbox-exec -p "$head
$mid" /tmp/pidinfo $t 2>&1
    echo "exit $?"
  done
  echo "--- tools"
  sandbox-exec -p "$head
$mid" /bin/sh -c "/usr/sbin/lsof -p $PPID -Fn 2>&1 | head -3; echo lsof=\$?; /usr/bin/pgrep -l sleep 2>&1 | head -2; echo pgrep=\$?; /usr/bin/true; echo true=\$?; /bin/sh -c 'echo \$\$' ; /usr/bin/python3 -c 'import os; print(os.getpid())' 2>&1 | tail -1" 2>&1
done
kill $other
log show --last 5m --style compact --predicate 'eventMessage CONTAINS "Sandbox:"' 2>/dev/null | grep -o 'deny([0-9]*) [a-z*-]* [a-zA-Z]*' | sort | uniq -c | head -40
