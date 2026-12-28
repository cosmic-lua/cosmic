--- Holds that the shell runs the system's own programs, with their streams, variables and status.

local Test = require("cosmic.test")
local Transcript = require("internal.shell.transcript")

Test.policy({ profiles = { "system" } })

local function test_programs_of_the_system()
  Transcript.holds([==[
$ /bin/echo a | tr a b | /bin/cat; /bin/sh -c 'echo out; echo err >&2; exit 3' 2>&1 | sort; x=5 /bin/sh -c 'echo $x'; /bin/sh -c 'exit 4'; echo $?
b
err
out
5
4
]==], "")
end

--- A program of a web page is a database alone, so the shell reads none as a script; here the system refuses to run it.
local function test_a_database_is_no_script()
  Transcript.holds([==[
$ printf 'SQLite format 3\0\necho ran\n' > d; chmod 755 d; ./d 2> /dev/null; echo $?
126
]==], "")
end

local function test_programs_that_share_descriptors()
  Transcript.holds([==[
$ /bin/echo hi > /dev/null; echo $?; /bin/sh -c 'echo e >&2; echo rc $?' 2> /dev/null; /bin/cat < /dev/null; echo q | /bin/cat > /dev/null; echo $?
0
rc 0
0
$ echo hello | /bin/cat 3<&0; seq 3 | { exec 3<&0; /bin/cat; }; seq 100000 | { exec 3<&0; /bin/cat; } | tail -1
hello
1
2
3
100000
$ mkfifo p; head -1 p & yes > p; echo after; yes | /bin/cat 2> /dev/null | head -1; sh -c "kill \$\$"; echo $?
y
after
y
143
]==], "")
end
