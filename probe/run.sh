#!/bin/sh
# Runs probe/pidinfo under each Seatbelt profile variant.
set -u
cc -O1 -o /tmp/pidinfo probe/pidinfo.c || exit 1
sleep 300 & other=$!
base='(version 1)
(deny default)
(allow file-read-metadata)
(allow file-read*)
(allow process-exec)
(allow sysctl-read)
(allow signal (target self))
(allow process-info-pidinfo (target self))'
for extra in "" \
  "(deny process-info*)" \
  "(deny process-info* (target others))" \
  "(deny process-info-listpids)" \
  "(deny process-info-pidinfo)" \
  "(deny process-info-pidinfo (target others))" \
  "(deny process-info-pidfdinfo) (deny process-info-pidfileportinfo) (deny process-info-rusage) (deny process-info-codesignature) (deny process-info-dirtycontrol) (deny process-info-setcontrol)" \
  "(deny sysctl-read)" \
  "(deny sysctl*)" \
  "(deny mach-task-name)" \
  "(deny mach-task*)" \
  "(deny process*  (target others))" \
  "(deny process-info* (target others)) (deny process-info* (target same-sandbox))" \
  ; do
  echo "=== profile extra: ${extra:-none}"
  for t in "" "$other" 1; do
    echo "--- target ${t:-ppid}"
    sandbox-exec -p "$base
$extra" /tmp/pidinfo $t 2>&1
    echo "exit $?"
  done
done
echo "=== unsandboxed"
/tmp/pidinfo $other
kill $other
log show --last 5m --style compact --predicate 'eventMessage CONTAINS "Sandbox:" AND eventMessage CONTAINS "pidinfo"' 2>/dev/null | grep -o 'deny([0-9]*) [a-z*-]*[^)]*' | sort | uniq -c | head -50
