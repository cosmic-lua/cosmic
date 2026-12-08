#!/bin/sh
# S4 probe: Seatbelt behaviour on a macOS runner. Prints results; never fails.
T=$(mktemp -d); T=$(cd "$T" && pwd -P)
echo "T=$T TMPDIR=$TMPDIR"; sw_vers
BASE='(version 1)(deny default)(allow file-read-metadata)(allow file-read-data (literal "/"))(allow sysctl-read)(allow process-fork)(allow signal (target self))(allow process-info-pidinfo (target self))
(allow file-read* file-map-executable (subpath "/usr") (subpath "/bin") (subpath "/sbin") (subpath "/System/Library") (subpath "/Library/Apple/System/Library") (subpath "/System/Cryptexes") (subpath "/System/Volumes/Preboot/Cryptexes") (subpath "/private/var/db/dyld") (subpath "/private/var/select") (subpath "/private/var/db/timezone") (literal "/etc/passwd") (literal "/etc/group") (literal "/private/etc/localtime"))
(allow file-read-data file-write-data (literal "/dev/null") (literal "/dev/dtracehelper"))
(allow file-read* (literal "/dev/urandom") (literal "/dev/random") (literal "/dev/zero"))
(allow process-exec (subpath "/usr/bin") (subpath "/bin"))'
run() { label=$1; prof=$2; shift 2; out=$(sandbox-exec -p "$prof" "$@" 2>&1 </dev/null); echo "== $label rc=$? :: $(echo "$out" | head -5 | tr '\n' '|')"; }
denies() { sleep 2; log show --last "${1:-20s}" --style compact --predicate 'sender == "Sandbox" OR eventMessage CONTAINS "Sandbox:"' 2>/dev/null | grep -i deny | sed 's/.*Sandbox: //' | sort | uniq -c | sort -rn | head -30; }

echo "#### 1 u grant"
nc -lkU "$T/a.sock" >/dev/null 2>&1 & A=$!
nc -lkU "$T/b.sock" >/dev/null 2>&1 & B=$!
sleep 1
run "nosandbox a" '(version 1)(allow default)' /usr/bin/nc -U "$T/a.sock"
run "literal a" "$BASE (allow network-outbound (literal \"$T/a.sock\"))" /usr/bin/nc -U "$T/a.sock"
run "literal b" "$BASE (allow network-outbound (literal \"$T/a.sock\"))" /usr/bin/nc -U "$T/b.sock"
run "unix-socket a" "$BASE (allow network-outbound (remote unix-socket (path-literal \"$T/a.sock\")))" /usr/bin/nc -U "$T/a.sock"
run "unix-socket b" "$BASE (allow network-outbound (remote unix-socket (path-literal \"$T/a.sock\")))" /usr/bin/nc -U "$T/b.sock"
run "none a" "$BASE" /usr/bin/nc -U "$T/a.sock"
VT=$(echo "$T" | sed 's|^/private||')
run "literal a via /var link" "$BASE (allow network-outbound (literal \"$T/a.sock\"))" /usr/bin/nc -U "$VT/a.sock"
run "literal subpath dir a" "$BASE (allow network-outbound (subpath \"$T\"))" /usr/bin/nc -U "$T/a.sock"
denies 30s
kill $A $B

echo "#### 2 xcrun shims"
xcode-select -p; ls -l /var/db/xcode_select_link; echo "DEVELOPER_DIR=$DEVELOPER_DIR"
for t in git python3 make clang; do
  echo "-- $t: $(xcrun --find $t 2>&1) shim=$(grep -c libxcselect /usr/bin/$t 2>/dev/null) size=$(stat -f %z /usr/bin/$t)"
  otool -L /usr/bin/$t 2>/dev/null | head -6
done
for t in true ls cat env sed; do echo "-- $t shim=$(grep -c libxcselect /usr/bin/$t /bin/$t 2>/dev/null | tr '\n' ' ')"; done
echo "count of /usr/bin shims: $(grep -l libxcselect /usr/bin/* 2>/dev/null | wc -l)"
grep -l libxcselect /usr/bin/* 2>/dev/null | tr '\n' ' '; echo
GIT=$(xcrun --find git); PY=$(xcrun --find python3)
run "git plain base" "$BASE" /usr/bin/git --version
denies 15s
run "git + tool rx" "$BASE (allow process-exec file-read* file-map-executable (literal \"$GIT\"))" /usr/bin/git --version
denies 15s
DEV=$(xcode-select -p)
run "git + tool rx + link + dev r" "$BASE (allow process-exec file-read* file-map-executable (literal \"$GIT\")) (allow file-read* (literal \"/private/var/db/xcode_select_link\") (subpath \"$DEV\"))" /usr/bin/git --version
denies 15s
run "git + DEVELOPER_DIR env, tool rx" "$BASE (allow process-exec file-read* file-map-executable (literal \"$GIT\"))" /usr/bin/env DEVELOPER_DIR="$DEV" /usr/bin/git --version
denies 15s
run "python3 + tool rx + link + dev r" "$BASE (allow process-exec file-read* file-map-executable (literal \"$PY\")) (allow file-read* (literal \"/private/var/db/xcode_select_link\") (subpath \"$DEV\"))" /usr/bin/python3 -c 'print(1)'
denies 15s

echo "#### 3 procargs2"
/bin/sleep 300 S4SECRETARG & S=$!
sleep 1
ls -l /bin/ps
run "ps allow default" '(version 1)(allow default)' /bin/ps -ww -o args= -p $S
run "ps deny sysctl-read" '(version 1)(allow default)(deny sysctl-read)' /bin/ps -ww -o args= -p $S
run "ps deny procargs2 name" '(version 1)(allow default)(deny sysctl-read (sysctl-name "kern.procargs2"))' /bin/ps -ww -o args= -p $S
run "ps deny process-info*" '(version 1)(allow default)(deny process-info*)' /bin/ps -ww -o args= -p $S
run "ps deny process-info* others" '(version 1)(allow default)(deny process-info* (target others))' /bin/ps -ww -o args= -p $S
run "ps deny process-info-pidinfo" '(version 1)(allow default)(deny process-info-pidinfo)' /bin/ps -ww -o args= -p $S
run "ps deny process-info-listpids" '(version 1)(allow default)(deny process-info-listpids)' /bin/ps -ww -o args= -p $S
run "ps deny mach-task-name" '(version 1)(allow default)(deny mach-task-name)' /bin/ps -ww -o args= -p $S
run "ps deny mach*" '(version 1)(allow default)(deny mach*)' /bin/ps -ww -o args= -p $S
run "ps base" "$BASE" /bin/ps -ww -o args= -p $S
run "ps base no sysctl" "$(echo "$BASE" | sed 's/(allow sysctl-read)//')" /bin/ps -ww -o args= -p $S
run "ps base no sysctl, hw/kern allow" "$(echo "$BASE" | sed 's/(allow sysctl-read)/(allow sysctl-read (sysctl-name-prefix "hw.") (sysctl-name-prefix "kern.ostype") (sysctl-name-prefix "kern.osrelease") (sysctl-name-prefix "kern.version") (sysctl-name-prefix "kern.osversion"))/')" /bin/ps -ww -o args= -p $S
run "ps base, deny process-info* others" "$BASE (deny process-info* (target others))" /bin/ps -ww -o args= -p $S
run "true base no sysctl" "$(echo "$BASE" | sed 's/(allow sysctl-read)//')" /usr/bin/true
denies 60s
kill $S

echo "#### 4 getcwd"
mkdir -p "$T/cwd/inner"; cd "$T/cwd/inner"
run "pwd -P base" "$BASE" /bin/pwd -P
run "sh pwd base" "$BASE" /bin/sh -c 'pwd; echo ok'
denies 15s
run "pwd -P + cwd read-data" "$BASE (allow file-read-data (literal \"$T/cwd/inner\"))" /bin/pwd -P
run "sh + cwd read-data" "$BASE (allow file-read-data (literal \"$T/cwd/inner\"))" /bin/sh -c 'pwd; echo ok'
denies 15s
run "pwd -P + cwd and parents read-data" "$BASE (allow file-read-data (literal \"$T/cwd/inner\") (literal \"$T/cwd\") (literal \"$T\"))" /bin/pwd -P
run "pwd -P + file-read* cwd" "$BASE (allow file-read* (literal \"$T/cwd/inner\"))" /bin/pwd -P
run "sh + file-read* cwd" "$BASE (allow file-read* (literal \"$T/cwd/inner\"))" /bin/sh -c 'pwd; echo ok'
run "sh PWD set, base" "$BASE" /usr/bin/env PWD="$T/cwd/inner" /bin/sh -c 'pwd; echo ok'
denies 30s
echo done
