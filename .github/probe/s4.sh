#!/bin/sh
# S4 probe round 2: procargs2 with a copied (not setuid) ps; xcrun tool started directly.
T=$(mktemp -d); T=$(cd "$T" && pwd -P)
BASE='(version 1)(deny default)(allow file-read-metadata)(allow file-read-data (literal "/"))(allow sysctl-read)(allow process-fork)(allow signal (target self))(allow process-info-pidinfo (target self))
(allow file-read* file-map-executable (subpath "/usr") (subpath "/bin") (subpath "/sbin") (subpath "/System/Library") (subpath "/Library/Apple/System/Library") (subpath "/System/Cryptexes") (subpath "/System/Volumes/Preboot/Cryptexes") (subpath "/private/var/db/dyld") (subpath "/private/var/select") (subpath "/private/var/db/timezone") (literal "/etc/passwd") (literal "/etc/group") (literal "/private/etc/localtime"))
(allow file-read-data file-write-data (literal "/dev/null") (literal "/dev/dtracehelper"))
(allow file-read* (literal "/dev/urandom") (literal "/dev/random") (literal "/dev/zero"))
(allow process-exec (subpath "/usr/bin") (subpath "/bin"))'
run() { label=$1; prof=$2; shift 2; out=$(sandbox-exec -p "$prof" "$@" 2>&1 </dev/null); echo "== $label rc=$? :: $(echo "$out" | head -5 | tr '\n' '|')"; }
denies() { sleep 2; log show --last "${1:-20s}" --style compact --predicate 'eventMessage CONTAINS "Sandbox:"' 2>/dev/null | grep -i deny | grep -v "searchparty\|imagent\|adprivacy\|systemstats\|linkd\|calaccess\|donotdisturb" | sed 's/.*Sandbox: //' | sort | uniq -c | sort -rn | head -30; }

echo "#### 3 procargs2"
cp /bin/ps "$T/ps"; ls -l "$T/ps"
PS="$T/ps"
/bin/sh -c 'sleep 300; : S4SECRETARG' & S=$!
sleep 1
P="(allow process-exec file-read* file-map-executable (literal \"$PS\"))"
q() { run "$1" "$2" "$PS" -ww -o args= -p $S; }
q "ps allow default" '(version 1)(allow default)'
q "ps deny sysctl-read" '(version 1)(allow default)(deny sysctl-read)'
q "ps deny sysctl kern.procargs2" '(version 1)(allow default)(deny sysctl-read (sysctl-name "kern.procargs2"))'
q "ps deny sysctl prefix kern.procargs" '(version 1)(allow default)(deny sysctl-read (sysctl-name-prefix "kern.procargs"))'
q "ps deny sysctl prefix kern." '(version 1)(allow default)(deny sysctl-read (sysctl-name-prefix "kern."))'
q "ps deny process-info*" '(version 1)(allow default)(deny process-info*)'
q "ps deny process-info* others" '(version 1)(allow default)(deny process-info* (target others))'
q "ps deny process-info-pidinfo" '(version 1)(allow default)(deny process-info-pidinfo)'
q "ps deny process-info-listpids" '(version 1)(allow default)(deny process-info-listpids)'
q "ps deny process-info-codesignature" '(version 1)(allow default)(deny process-info-codesignature)'
q "ps deny mach-task*" '(version 1)(allow default)(deny mach-task*)'
q "ps deny mach-priv*" '(version 1)(allow default)(deny mach-priv*)'
q "ps deny system*" '(version 1)(allow default)(deny system*)'
q "ps deny sysctl*" '(version 1)(allow default)(deny sysctl*)'
q "ps base" "$BASE $P"
q "ps base no sysctl" "$(echo "$BASE" | sed 's/(allow sysctl-read)//') $P"
q "ps base, sysctl deny kern.procargs2 after" "$BASE $P (deny sysctl-read (sysctl-name \"kern.procargs2\"))"
q "ps base, deny process-info* after" "$BASE $P (deny process-info*)"
run "ps self base" "$BASE $P" "$PS" -ww -o args= -p '$$'
denies 90s
kill $S

echo "#### 2b xcrun tool direct"
DEV=$(xcode-select -p); GIT=$(xcrun --find git); PY=$(xcrun --find python3)
run "xcode git direct, tool rx" "$BASE (allow process-exec file-read* file-map-executable (literal \"$GIT\"))" "$GIT" --version
run "xcode git direct, dev r, tool rx" "$BASE (allow file-read* file-map-executable (subpath \"$DEV\")) (allow process-exec (literal \"$GIT\"))" "$GIT" --version
run "xcode python3 direct, dev r+x" "$BASE (allow file-read* file-map-executable (subpath \"$DEV\")) (allow process-exec (literal \"$PY\"))" "$PY" -c 'print(1)'
denies 30s
ls -la "$(getconf DARWIN_USER_TEMP_DIR)" | grep xcrun
echo done
