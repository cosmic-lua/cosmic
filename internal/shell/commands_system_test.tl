--- Holds commands that run others, and those about time and the machine: each command prints what stands under it.

local Transcript = require("internal.shell.transcript")

local function test_commands_that_run_others()
  Transcript.holds([==[
$ expr 1 + 2; expr 7 / 2; expr 2 '*' 3; expr 5 % 3; expr a = a; expr a = b; echo $?; expr length hello; expr substr hello 2 3; expr hello : 'he'; expr hello : 'h\(.*\)o'; expr 3 '<' 10; expr '(' 1 + 2 ')' '*' 3; expr 1 '|' 0; expr 0; echo $?; expr index hello l
3
3
6
2
1
0
1
5
ell
2
ell
1
9
1
0
1
3
$ date -u -d @0; date -u -d @86400 +%F; date -u -d '2024-02-29 12:00:00' '+%Y %j %a %b %H:%M %s'; date -d '2024-01-01' +%A; date -u -d @1e9; echo $?
Thu Jan  1 00:00:00 UTC 1970
1970-01-02
2024 060 Thu Feb 12:00 1709208000
Monday
date: `@1e9` is no time; write 2024-02-29 13:45, @0, or `2 days ago`
1
$ cal 2 2024; cal 12 2023; cal 2024 | head -10
   February 2024
Su Mo Tu We Th Fr Sa
             1  2  3
 4  5  6  7  8  9 10
11 12 13 14 15 16 17
18 19 20 21 22 23 24
25 26 27 28 29
   December 2023
Su Mo Tu We Th Fr Sa
                1  2
 3  4  5  6  7  8  9
10 11 12 13 14 15 16
17 18 19 20 21 22 23
24 25 26 27 28 29 30
31
                              2024

      January               February               March
Su Mo Tu We Th Fr Sa  Su Mo Tu We Th Fr Sa  Su Mo Tu We Th Fr Sa
    1  2  3  4  5  6               1  2  3                  1  2
 7  8  9 10 11 12 13   4  5  6  7  8  9 10   3  4  5  6  7  8  9
14 15 16 17 18 19 20  11 12 13 14 15 16 17  10 11 12 13 14 15 16
21 22 23 24 25 26 27  18 19 20 21 22 23 24  17 18 19 20 21 22 23
28 29 30 31           25 26 27 28 29        24 25 26 27 28 29 30
                                            31
$ env -i A=1 B=2 env | sort; env X=5 sh -c 'echo $X'; printenv HOME; printenv NOPE; echo $?; env -u HOME sh -c 'echo [$HOME]'
A=1
B=2
5
/home/t
1
[]
$ echo 1 2 3 | xargs; echo 1 2 3 | xargs -n1 echo a; printf 'a b\nc\n' | xargs -I{} echo '<{}>'; printf 'a b\0c\0' | xargs -0 -n1 echo; echo | xargs echo x; echo | xargs -r echo x; echo a | xargs false; echo $?; printf "'a b' c" | xargs -n1; echo 1 2 3 4 | xargs -n2 -P2 echo | sort; echo a | xargs sh -c 'echo $0 $1' z
1 2 3
a 1
a 2
a 3
<a b>
<c>
a b
c
x
123
a b
c
1 2
3 4
z a
$ timeout 0.2 sleep 5; echo $?; timeout 5 echo hi; timeout 5 false; echo $?; sleep 0.01; echo ok
124
hi
1
ok
$ tty; echo $?; uname | wc -l; nproc | wc -l
not a tty
1
1
1
$ echo 'echo in $1; exit 4' > f.sh; sh f.sh A; echo $?; sh -c 'echo $0 $1' a b; echo 'echo stdin' | sh; sh -e -c 'false; echo no'; echo $?; sh -x f.sh 2>&1 | head -1
in A
4
a b
stdin
1
+ echo in
$ nope; echo $?; type ls cd; help pwd | head -1; ls --nope; echo $?
sh: nope: command not found; `help` lists the shell's own
127
ls is a command of cosmic's
cd is a command of the shell
pwd is a command of the shell itself: `cosmic help sh` describes the language
ls: no option --nope
usage: ls [-1aAdFhilnrRsStuxC] [FILE]...
2
$ seq 3 | less; less a | head -1; more d/f; hd d/f
1
2
3
one two
in
00000000  69 6e 0a                                          |in.|
00000003
$ (sleep 0.05; echo late) & echo first; wait; { sleep 5; echo no; } & kill $!; wait; echo $?
first
late
0
]==], Transcript.FILES)
end

local function test_edges_of_the_system_commands()
  Transcript.holds([==[
$ timeout 0.1 sleep 5; echo $?; timeout -s KILL 0.1 sleep 5; echo $?; timeout --preserve-status 0.1 sleep 5; echo $?; timeout 0 true; echo $?; env - A=1 env; timeout 0.1 sleep infinity; echo $?
124
137
143
0
A=1
124
$ printf 'a b\nc  \nd\ne\n' | xargs -L 1; printf 'a b\nc d\ne\n' | xargs -L 2 echo; echo a b c | xargs -n1 sh -c 'echo $0; exit 255'; echo $?; echo 'a "b c" d' | xargs -n1
a b
c d
e
a b c d
e
a
124
a
b c
d
$ date -d '2024-01-31 1 month' +%F; date -d '2024-03-09 12:00 1 day' '+%F %T'; TZ='<+03>-3' date -d @0 '+%H %z %Z'; TZ=EST5EDT,M3.2.0,M11.1.0 date -d @1720000000 '+%z %Z'
2024-03-02
2024-03-10 12:00:00
03 +0300 +03
-0400 EDT
$ env -i env; sh -c 'echo $$' | grep -c '^2000000[0-9]$'
1
]==], Transcript.FILES)
end
