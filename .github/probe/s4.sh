#!/bin/sh
# S4 probe round 3: KERN_PROCARGS2 read directly (python ctypes) under Seatbelt denies.
PY=$(xcrun --find python3); echo "PY=$PY"
/bin/sh -c 'sleep 300; : S4SECRETARG' & S=$!
sleep 1
"$PY" .github/probe/pa.py $S
run() { label=$1; prof=$2; out=$(sandbox-exec -p "$prof" "$PY" .github/probe/pa.py $S 2>&1 </dev/null); echo "== $label rc=$? :: $(echo "$out" | tail -3 | tr '\n' '|')"; }
run "allow default" '(version 1)(allow default)'
run "deny sysctl-read" '(version 1)(allow default)(deny sysctl-read)'
run "deny sysctl*" '(version 1)(allow default)(deny sysctl*)'
run "deny sysctl-read except argmax" '(version 1)(allow default)(deny sysctl-read)(allow sysctl-read (sysctl-name "kern.argmax"))'
run "deny name kern.procargs2" '(version 1)(allow default)(deny sysctl-read (sysctl-name "kern.procargs2"))'
run "deny prefix kern.proc" '(version 1)(allow default)(deny sysctl-read (sysctl-name-prefix "kern.proc"))'
run "deny prefix kern." '(version 1)(allow default)(deny sysctl-read (sysctl-name-prefix "kern."))'
run "deny process-info*" '(version 1)(allow default)(deny process-info*)'
run "deny mach-task*" '(version 1)(allow default)(deny mach-task*)'
sleep 2
log show --last 60s --style compact --predicate 'eventMessage CONTAINS "Sandbox:"' 2>/dev/null | grep -i "python" | sed 's/.*Sandbox: //' | sort | uniq -c | sort -rn | head -40
kill $S
echo done
