--- Holds `/env`, the variables of a shell as files.

local Test = require("cosmic.test")
local Transcript = require("internal.shell.transcript")

Test.policy({ profiles = { "system" } })

local function test_a_file_is_a_variable()
  Transcript.holds([==[
$ export A=1 B='two words'; C=3; ls /env; cat /env/B; echo; [ -e /env/C ] || echo no C
A
B
HOME
PATH
PWD
TMPDIR
TZ
USER
two words
no C
$ echo -n work > /env/mode; echo "[$mode]"; sh -c 'echo $mode'; echo -n ' more' >> /env/mode; echo "[$mode]"
[work]
work
[work more]
$ C=3; echo -n 4 > /env/C; echo $C; sh -c 'echo $C'
4
4
$ export A=1; rm /env/A; echo "[$A]"; cat /env/A; echo $?; rm -rf /env/HOME; echo "[$HOME]"
[]
cat: /env/A: No such file or directory
1
[]
$ export A=1; cp /env/A /env/B; echo $B; mv /env/B /env/C; echo "[$B]" $C; echo two > f; cp f /env/D; echo $D; sed -i s/1/9/ /env/A; echo $A
1
[] 1
two
9
$ export A=1; cat /env/./A /env/x/../A; ln -s /usr/bin up; cat up/../env/A; cd /env; [ -d .. ] && ls -d ../usr /env/../usr; ls -d ../usr/; cd /; /env/../bin/echo b
11cat: up/../env/A: No such file or directory
../usr
/env/../usr
../usr/
b
$ export A=old; cd /env; pwd; pwd -P; cat A; echo; echo -n new > A; echo $A; cat ../env/A; echo; echo [AB]; realpath A; cd -P /env; pwd
/env
/env
old
new
new
A
/env/A
/env
$ export A=x; grep -l x /env/A; find /env -name A; stat -c '%s %F' /env/A; [ -d /env ] && [ -f /env/A ] && [ -s /env/A ] && echo yes
/env/A
/env/A
1 regular file
yes
$ touch /env/T; sh -c 'echo "[${T-none}]"'; read x < /env/HOME; echo $x
[]
/home/t
]==], "")
end

local function test_each_shell_has_its_own()
  Transcript.holds([==[
$ export A=1; (echo -n 2 > /env/A; echo $A); echo $A; echo -n 3 | { cat > /env/A; echo $A; } | cat; echo $A; x=$(rm /env/A; cat /env/A 2>&1); echo $A $x
2
1
3
1
1 cat: /env/A: No such file or directory
$ A=5 cat /env/A; echo; cat /env/A 2>&1; export A=1; { sleep 0.1; cat /env/A; echo; } & A=2; cat /env/A; echo; wait
5
cat: /env/A: No such file or directory
2
1
$ export A=1; f() { local A=2; cat /env/A; echo; }; f; cat /env/A
2
1%
]==], "")
end

local function test_what_no_variable_can_be()
  Transcript.holds([==[
$ export A=1; readonly A; echo 2 > /env/A; echo $? $A; rm /env/A; echo $? $A
sh: A: is read only
1 1
rm: /env/A: Permission denied
1 1
$ echo 2 > /env/a-b; echo $?; printf 'a\0b' > /env/Z; echo $? "[$Z]"
sh: `a-b` cannot be the name of a variable
1
sh: a variable cannot hold a zero byte
1 []
$ mkdir /env/d; rmdir /env; echo $?; echo x > /env/A/b; echo $?; echo x > /env; echo $?; /bin/cat /env/HOME 2> /dev/null; echo $?
mkdir: /env/d: Operation not permitted
rmdir: /env: Operation not permitted
1
sh: /env/A/b: Not a directory
1
sh: /env: Is a directory
1
1
]==], "")
end
