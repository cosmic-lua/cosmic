--- Holds the language of the shell, beside dash and bash: each command prints what stands under it.

local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Test = require("cosmic.test")
local Transcript = require("internal.shell.transcript")

-- A script starts `/bin/sh`, and a few commands read `/etc/passwd`.
Test.policy({ profiles = { "system" } })

--- The writer goes on only once its first line has come out at the end, so a command that held it would leave both waiting.
local function test_a_pipe_hands_on_what_there_is_before_it_waits()
  Transcript.holds([==[
$ mkfifo back; { echo one; read x < back; echo two $x; } | cat | grep o | while read l; do echo $l; [ "$l" = one ] && echo seen > back; done; rm back
one
two seen
$ { sleep 0.1; echo hey; } | { awk 'BEGIN { print "S" > "kept"; printf "%d\\n", 1 / 0 }' 2> /dev/null; cat; echo $?; }; rm -f kept
hey
0
]==], "")
end

local function test_the_language()
  Transcript.holds([==[
$ echo "a  b" c'd e'f \$x "$HOME" '$HOME' "\$HOME" "a\nb"
a  b cd ef $x /home/t $HOME $HOME a\nb
$ x="a b"; set -- $x; echo $#; set -- "$x"; echo $#
2
1
$ for i in "$@"; do echo "[$i]"; done; for i in $*; do echo "[$i]"; done; for i in "$*"; do echo "[$i]"; done
[A]
[B C]
[A]
[B]
[C]
[A B C]
$ echo ${x:-def} ${x-def} ${HOME:+yes} ${x:+no} ${#HOME}; y=; echo "${y:-e}" "${y-e}"; : ${z:=5}; echo $z
def def yes 7
e 
5
$ f=/a/b/c.tar.gz; echo ${f##*/} ${f#*/} ${f%.*} ${f%%.*} "${f%/*}"
c.tar.gz a/b/c.tar.gz /a/b/c.tar /a/b/c /a/b
$ a=5; echo $((a+3)) $((a*a-1)) $((a>3?10:20)) $((1<<4)) $((7/2)) $((-7/2)) $((-7%3)) $((0x1f)) $((010)) $((!0)) $((~0)); echo $((a+=2)) $a $((a==7&&1))
8 24 10 16 3 -3 -1 31 8 1 -1
7 7 1
$ if true; then echo t; elif false; then echo e; else echo f; fi; if false; then :; fi; echo $?
t
0
$ i=0; while [ $i -lt 5 ]; do i=$((i+1)); [ $i = 2 ] && continue; [ $i = 4 ] && break; echo $i; done
1
3
$ until false; do echo once; break; done; for x in; do echo no; done; echo end
once
end
$ case abc in a*) echo star;; *) echo other;; esac; case x in a|x) echo alt;; esac; case "a*" in "a*") echo lit;; esac; case zz in (a) ;; esac; echo $?
star
alt
lit
0
$ f() { echo "f $1 $#"; return 3; }; f a b; echo $?; f; g() ( x=1; echo sub ); g; echo "[$x]"
f a 2
3
f  0
sub
[]
$ cat <<EOF
> hello $1 $((1+1)) `echo hi` \$x
> 	tab
> EOF
> cat <<'EOF'
> raw $1 \n
> EOF
> cat <<-X
> 	stripped
> 	  two
> 	X
hello A 2 hi $x
	tab
raw $1 \n
stripped
  two
$ echo one > f; echo two >> f; cat < f; cat f f | wc -l; echo err 1>&2 2>/dev/null; ls nonexist 2>/dev/null; echo $?
one
two
4
err
1
$ (echo sub; exit 4); echo $?; { echo g; } > o; cat o; (cd /; pwd); pwd | grep -c /
sub
4
g
/
1
$ x=$(echo a; echo b); echo "$x" $x; echo `echo \`echo nested\``; echo $(echo $(echo deep))
a
b a b
nested
deep
$ true && echo a || echo b; false && echo a || echo b; ! true; echo $?; ! false; echo $?; true | false; echo $?
a
b
1
0
1
$ touch a.c b.c .h d; mkdir s; touch s/x.c; echo *.c; echo *; echo .h*; echo */*.c; echo [ab].c; echo [!a].c; echo ?.c; echo "*.c" '*.c' \*.c; echo no*match
a.c b.c
a.c b.c d s
.h
s/x.c
a.c b.c
b.c
a.c b.c
*.c *.c *.c
no*match
$ mkdir d; touch d/x f; ln -s d l; ln -s no dang; echo f/*; echo f/../*; echo */x; echo */no; echo ./d/*; echo no/*; echo [d]ang
f/*
f/../*
d/x l/x
*/no
./d/x
no/*
dang
$ set -e; echo a; false; echo b
a
[1]
$ set -e; if false; then :; fi; false || true; ! true; echo ok; (false; echo in); echo out
ok
[1]
$ set -u; echo a; echo $undefined; echo b
a
sh: undefined: is not set
[2]
$ x=1; (x=2; echo $x); echo $x; x=3 sh -c 'echo $x'; echo $x; export x; sh -c 'echo $x'
2
1
3
1
1
$ printf '%s-%d %5s|%-5s|%05d %x %o %c %%\n' a 12 ab cd 42 255 8 xyz; printf '%s\n' a b c; printf 'a\tb\\n\101\n'; printf '%.2f %e %g\n' 3.14159 1234.5 0.0001; printf '%b' 'x\ty\n'
a-12    ab|cd   |00042 ff 10 x %
a
b
c
a	b\nA
3.14 1.234500e+03 0.0001
x	y
$ echo "a b c" | { read x y; echo "[$x][$y]"; }; printf 'l1\nl2\n' | while read l; do echo "<$l>"; done; echo 'a\b' | { read x; echo "$x"; }; echo 'a\b' | { read -r x; echo "$x"; }
[a][b c]
<l1>
<l2>
ab
a\b
$ IFS=:; x=a:b::c; set -- $x; echo $#; for i in $x; do echo "[$i]"; done; echo $x; echo "$x"; echo "$*"
4
[a]
[b]
[]
[c]
a b  c
a:b::c
a:b::c
$ echo a:b:c | { IFS=: read p q; echo "$p|$q"; }; IFS=, ; echo x,y | { read a b; echo $b; }
a|b:c
y
$ trap 'echo bye' EXIT; echo hi; exit 5
hi
bye
[5]
$ trap 'echo sub' EXIT; (trap 'echo inner' EXIT; echo x); echo y
x
inner
y
sub
$ eval 'x=5; echo $x'; eval "echo \$x"; y='$x'; eval echo $y
5
5
5
$ echo $0 $1 $2 $# "$@"; shift; echo $1; shift; echo $#
sh A B C 2 A B C
B C
0
$ sleep 0.1 & wait; echo $?; (exit 3) & wait $!; echo $?
0
3
$ while getopts ab:c o -a -b val -c rest; do echo "$o $OPTARG"; done; echo $OPTIND
a 
b val
c 
5
$ [ -d / ] && echo d; [ ! -e /nope ] && echo ne; [ a = a -a b = b ]; echo $?; [ 1 -eq 2 -o 3 -gt 2 ]; echo $?; test -z ""; echo $?; test -n ""; echo $?; [ ]; echo $?; [ x ]; echo $?
d
ne
0
0
0
1
1
0
$ exec 3>f; echo to3 >&3; exec 3>&-; cat f; exec 4<f; read l <&4; echo "$l"; exec 4<&-
to3
to3
$ { echo out; echo err >&2; } 2>&1 | sort; { echo out; echo err >&2; } >/dev/null 2>&1; echo done
err
out
done
$ x=abc; case $x in *b*) echo has;; esac; case $x in $x) echo self;; esac
has
self
$ echo a;echo b;:;echo $?;	echo "multi
> line"
a
b
0
multi
line
$ echo a \
> b; echo "a\
> b"; echo 'a\
> b'
a b
ab
a\
b
$ f() { local v=1; echo $v; g; }; g() { echo "g:$v"; }; v=out; f; echo $v
1
g:1
out
$ echo ~ ~/x "~" a~; x=~; echo $x
/home/t /home/t/x ~ a~
/home/t
$ nonexistcmd 2>/dev/null; echo $?; echo x > plain; ./plain 2>/dev/null; echo $?; /nope/x 2>/dev/null; echo $?
127
126
127
$ if [ "$1" = A ]
> then
>   echo yes # comment
> fi
> # comment
> for a in 1 2 # c
> do echo $a
> done
yes
1
2
$ a() { return; }; false; a; echo $?; b() { true; return 7; echo no; }; b; echo $?
1
7
$ echo "${1}x$1x${2}" "${@}" ; echo "pre$@post"
AxAxB C A B C
preA B Cpost
$ set -- a b c; echo "${*}" ${#}; echo ${1#a} "[${1#a}]"; set --; echo $#; echo "$@" | wc -c
a b c 3
[]
0
1
$ x='a   b'; echo $x "$x" ${x} "${x% *}"; y="$x"; echo "$y"; z=$x; echo "$z"
a b a   b a b a  
a   b
a   b
$ for i in 1 2 3; do for j in a b; do [ $j = b ] && continue 2; echo $i$j; done; done; for i in 1 2; do while :; do break 2; done; done; echo $i
1a
2a
3a
1
$ echo $(( (1+2)*3 )) $((2**3)) 2>/dev/null || echo bad
9 8
$ unset x; echo ${x?msg}; echo after
sh: x: msg
[2]
$ readonly r=1; r=2; echo after
sh: r: is read only
[2]
$ kill -0 $$ && echo alive; umask 022; umask; type cd >/dev/null; echo $?; command -v nope; echo $?; command echo hi
alive
0022
0
127
hi
$ x="*"; echo "$x"; touch q; echo $x; set -f; echo $x
*
q
*
$ echo a | tr a b | cat - | cat; echo $?; seq 5 | head -2
b
0
1
2
$ yes | head -3; echo $?
y
y
y
0
$ cat <<A; cat <<B
> one
> A
> two
> B
one
two
$ echo x >f1 2>&1; cat f1; >empty; wc -c < empty; <f1 cat; echo hi > "a b"; cat "a b"
x
0
x
hi
$ x=5; [ "$x" -gt 3 ] && [ "$x" -lt 10 ] && echo in; [ "abc" != "abd" ] && echo ne; [ -f f ]; echo $?
in
ne
1
$ alias ll='echo aliased'
> ll x
aliased x
$ while read -r a b; do echo "$b $a"; done <<E
> 1 2
> 3 4 5
2 1
4 5 3
$ echo "$(cat <<E
> in capture $1
> E
> )"; echo "a $(echo "b c") d"
in capture A
a b c d
$ set -- -a; case $1 in -*) echo opt;; esac; case "" in "") echo empty;; esac; case 'a b' in a\ b) echo sp;; [[:alpha:]]) ;; esac; case 5 in [0-9]) echo dig;; esac; case Z in [[:upper:]]) echo up;; esac
opt
empty
sp
dig
up
$ echo ${HOME%"${HOME#?}"}; p='a/b'; echo ${p%"/b"}; q='x*y*z'; echo "${q%"*"*}" "${q#*"*"}"
/
a
x*y y*z
$ i=10; while [ $((i-=3)) -gt 0 ]; do echo $i; done; echo end $i
7
4
1
end -2
$ x=1 y=2; echo $x$y; a=1 b=$a; echo $b; x=$x$x; echo $x; e=; echo "[$e]"
12
1
11
[]
$ if ! grep -q root /etc/passwd; then echo none; else echo some; fi; grep root /etc/passwd | cut -d: -f1 | head -1
some
root
$ fact() { if [ $1 -le 1 ]; then echo 1; else echo $(( $1 * $(fact $(($1-1))) )); fi; }; fact 20
2432902008176640000
$ count() { [ $1 -gt 0 ] && count $(($1-1)) || echo done; }; count 300
done
$ for f in 1 2 3; do echo $f; done > out; cat out; while read x; do echo "r$x"; done < out; if true; then echo a; fi | cat
1
2
3
r1
r2
r3
a
$ f() { cat; }; echo piped | f; f <<X
> doc
> X
> f() { echo new; } > ff; f; cat ff
piped
doc
new
$ x=$(false); echo $?; x=$(exit 5) y=1; echo $?; false; x=1; echo $?
1
5
0
$ set -- 1 2 3; for i; do echo $i; done; while [ $# -gt 0 ]; do echo "a$1"; shift; done
1
2
3
a1
a2
a3
$ echo "a'b" 'a"b' "a\"b" a\'b "\`" "\\" '\\'
a'b a"b a"b a'b ` \ \\
$ echo a#b #comment; echo '#' "#"; echo a;#x
a#b
$ x=a; x=${x}b; echo $x; echo ${x}c$x; echo "$x"'$x'
ab
abcab
ab$x
$ false || { echo grp; false; }; echo $?; { true; } && echo ok
grp
1
ok
$ cd /usr; cd bin; pwd; cd ..; pwd; cd -; cd /nope 2>/dev/null; echo $?; cd; pwd; echo $OLDPWD
/usr/bin
/usr
/usr/bin
1
cd: /home/t: No such file or directory
/usr/bin
/usr
$ (sleep 0.05; echo late) & echo early; wait; echo end
early
late
end
$ a=1; b=2; echo $(($a+$b)) $((a+b)) $(( a == 1 ? b : 0 )) $((a||0)) $((0&&a)); echo $((1,2)) 2>/dev/null
3 3 2 1 0
2
$ echo $((2147483647*2)) $((9223372036854775807+1)) $((5%3)) $((5&3)) $((5|3)) $((5^3)) $((-5>>1))
4294967294 -9223372036854775808 2 1 7 6 -3
$ [ "a" \< "b" ] && echo lt; [ -s /etc/passwd -a -r /etc/passwd ] && echo sr; [ ! a = b ] && echo nb; [ "(" = "(" ] && echo par; test ! ""; echo $?
lt
sr
nb
par
0
$ mkdir -p a/b; touch a/b/x 'a/b/y z'; for f in a/b/*; do echo "[$f]"; done; for f in a/*/; do echo "$f"; done; echo a/b/y*; ls a/b/y*
[a/b/x]
[a/b/y z]
a/b/
a/b/y z
a/b/y z
$ exec > log; echo inlog; exec >&2; cat log >&2; echo x
inlog
x
$ echo start; exit; echo no
start
$ sh -c 'echo $0 $1' me you; sh -c 'exit 9'; echo $?; echo 'echo from file $1' > s.sh; sh s.sh arg; chmod +x s.sh; ./s.sh z
me you
9
from file arg
from file z
$ printf '#!/bin/sh\necho hb $1\n' > h; chmod 755 h; ./h q; PATH=$PWD:$PATH; h w
hb q
hb w
$ . /nope/file; echo after
.: /nope/file: No such file or directory
after
$ echo 'v=7; echo in' > lib; . ./lib; echo $v
in
7
$ echo ${x:=a b}; set -- ${x}; echo $#; set -- ${u:-"p q" r}; echo $#; echo "${u:-"in q"}"; echo ${u:-$x}
a b
2
2
in q
a b
$ y=; set -- "${n:-}" "${n-}" "${n+w}" "${y:+w}" "${n:=}" "${*:-}"; echo $#; set -- ${y:-} ${y:+"w"}; echo $#; set -- "${@+"$@"}"; echo $#; set -- a; set -- "${@+}"; echo $#
6
0
0
1
$ [ -n "${y:-}" ] && echo bug; [ -z "${y:-}" ] && echo empty
empty
$ cat <<"A B"
> q $x
> A B
> cat <<E1 && echo and
> b\
> c \$ \\ \a
> E1
q $x
bc $ \ \a
and
$ case $(echo x) in x) echo m;& y) echo no;; esac
m
no
$ [[ abc == a* ]] && echo m; [[ abc != "a*" ]] && echo n; [[ -n x && ( a < b || 1 -gt 2 ) ]] && echo and; [[ abc =~ ^a.c$ ]] && echo re; x="a b"; [[ $x == "a b" ]] && echo q
m
n
and
re
q
$ echo $'a\tb\x41\'' ; cat <<< "here $1"; x=abcdef; echo ${x:1:2} ${x:2} ${x: -2} ${x/b/X} ${x//[ac]/_} ${x/#a/S} ${x/%f/E}
a	bA'
here A
bc cdef ef aXcdef _b_def Sbcdef abcdeE
$ function f { echo fn $1; }; f 1; f() { echo x; } 2>&1; f; echo a &> o; cat o; echo b |& cat
fn 1
x
a
b
$ set -o pipefail; false | true; echo $?; set +o pipefail; false | true; echo $?
1
0
$ x=5; ((x++)) 2>/dev/null; let y=x+1; echo $y; x+=1; echo $x
7
61
$ echo -e 'a\tb\c no'; echo -n x; echo; echo -E 'a\t'; echo - -- -x; echo -nq
a	bx
a\t
- -- -x
-nq
$ printf '%q ' 'a b' c; echo; printf '%s %s\n' 1 2 3; printf '%*d|\n' 5 3; printf '%-5s|%5.2f|\n' ab 2.345; printf '%d\n' 0x10 "'A"; printf '%05.1f %+d % d\n' 2.55 3 4
'a b' c 
1 2
3 
    3|
ab   | 2.35|
16
65
002.5 +3  4
$ i=0; while read -r l; do i=$((i+1)); done <<X
> a
> b
> X
> echo $((i>1)); time_x=1; echo $time_x
1
1
$ trap 'echo got' USR1 2>/dev/null; trap - EXIT; echo ok; (exit 7) || echo $?
ok
7
$ f() { local a=1 b; b=2; echo $a $b; }; f; type f | head -1; unset -f f; f 2>/dev/null; echo $?
1 2
f is a function
127
$ IFS=$'\n'; for l in $(printf 'a b\nc d\n'); do echo "[$l]"; done
[a b]
[c d]
$ read -n 2 x <<< hello; echo $x; read a b <<< "1 2 3"; echo "$b"; read x < /dev/null; echo $?
he
2 3
1
$ echo "${1,,}" 2>/dev/null | head -c 0; echo ok; echo ${#1} ${#@}
sh: syntax: line 1: ${1, is not valid in ${name}
[2]
$ x=(a b) 2>/dev/null; echo hm
sh: syntax: line 1: this shell does not support arrays; use `set -- a b` and `$1` for a list
[2]
$ echo $RANDOM | grep -c '^[0-9]*$'; echo $SECONDS; echo ${PWD##*/} | wc -l
1
0
1
$ for ((i=0;i<3;i++)); do echo $i; done
sh: syntax: line 1: for needs a name
[2]
$ wc -l < <(echo a; echo b)
sh: syntax: line 1: < needs a file
[2]
$ echo {a,b}c {1..3}
{a,b}c {1..3}
$ x=$(cat <<E
> in $1
> E
> ); echo "$x"; f() for i in 1 2; do echo $i; done; f; (echo a; echo b) | while read x; do echo "-$x"; done; echo done
in A
1
2
-a
-b
done
]==], "")
end

local function test_edges_of_the_language()
  Transcript.holds([==[
$ { read a; head -1; read c; echo $a $c; } < s; printf '1\n2\n' | { read a; true; read b; echo $a $b; }
2
1 3
1 2
$ yes | head -1; while true; do echo x; done | head -2; set -o pipefail; yes | head -1; echo $?
y
x
x
y
141
$ mkfifo p; echo hi > p & cat p; echo $!
hi
10000001
$ set -C; echo 1 > g; echo 2 > g; echo $?; echo 3 >| g; cat g; echo x > /dev/null; echo $?
sh: g: File exists
1
3
0
$ umask 077; echo > h; umask 022; stat -c %a h; (umask 0); umask
600
0022
$ exec 3> f3; echo a >&3; exec 3>&-; cat f3; echo c >&3
a
sh: 3: Bad file descriptor
[1]
$ cat < nope; echo $?; set -e; cat < nope; echo no
sh: nope: No such file or directory
1
sh: nope: No such file or directory
[1]
$ f() { local a="x y" b=$1; echo "$a|$b"; }; f "p q"; q="1 2"; export Z=$q; echo $Z; P=~:~/x; echo $P
x y|p q
1 2
/home/t:/home/t/x
$ [ 08 -eq 8 ] && echo yes; [[ a == b && $(echo side >&2) ]] || echo no; [[ "a.c" =~ "a.c" ]] && echo m; [[ abc =~ "a.c" ]] || echo n; [[ 1+1 -eq 2 ]] && echo sum
yes
no
m
n
sum
$ [[ -z "" || x ]]; echo $?
0
$ set -- a b c d; echo "${@:2}"; echo "${*:1:2}"; echo "${@:0:2}" | wc -w; for x in "${@:3}"; do echo "<$x>"; done
b c d
a b
2
<c>
<d>
$ kill -l 15; kill -l TERM; kill -l 143; sh -c 'trap "echo T" TERM; kill $$; echo after'; trap x USR1; echo $?
TERM
15
TERM
T
after
trap: this shell cannot catch or ignore SIGUSR1; it catches HUP, INT and TERM
1
$ sh -n -c 'echo no'; sh -s a b <<< 'echo $1 $2'; sh -ce 'false; echo no'; echo $?; sh -c 'kill $$'; echo $?
a b
1
143
$ sleep 5 & kill $!; wait $!; echo $?; sleep 5 & kill %2; wait %2; echo $?; (exit 3) & wait $!; echo $?
143
143
3
$ ""; echo $?; exit 08
sh: empty command name
127
[8]
$ echo {} } a{b; echo 1 >&2 2>&1; cat <<-E
> 	hi $((1 + 2))
> 	E
> cat <<'E'
> $x
> E
{} } a{b
1
hi 3
$x
]==], Transcript.FILES)
end

local function test_jobs_pipes_and_signals()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  Transcript.holds([==[
$ set -- -ab -c x -d; while getopts abc:d o; do echo $o $OPTARG; done; echo $OPTIND; OPTIND=1; getopts ab o -b; echo $o
a
b
c x
d
5
b
$ { echo x > f; cat f; seq 100000; rm f; } | head -1; ls f; f() { yes; echo no; }; f 2>&1 | head -1; trap '' PIPE; { echo a; sleep .1; echo b || echo fail >&2; } | true
x
ls: f: No such file or directory
y
sh: echo: write error: Broken pipe
fail
$ sh -c '(kill $$); echo no'; echo $?; sh -c 'trap "echo T" TERM; (kill $$); echo yes'
143
T
yes
$ PASS='x y' env A='b c d' sh -c 'sleep .1' "" $HOME plain & jobs; wait
[1]  Running    env A='b c d' sh -c 'sleep .1' '' $HOME plain
$ mkfifo p; { read x < p; echo "ran on"; } & sleep .1; kill $!; wait $!; echo $?; timeout .1 cat p; echo $?; (sleep .1; : > p) & cat p; echo ok
143
124
ok
$ mkfifo p; { exec 4> p; sleep .1; } & cat p; { echo hi; sleep .1; } > p & cat p; cat p & sleep .1; : <> p; wait; echo ok
hi
ok
$ mkfifo p q; { exec 3< p 6> q; read l <&3; echo got $l >&6; } & exec 4> p 5< q; echo hi >&4; read r <&5; echo $r
got hi
$ (ulimit -S -n 200; ulimit -S -n; (ulimit -S -n)); [ "$(ulimit -S -n)" = 200 ] || echo as it was
200
200
as it was
$ cat < a >> a; echo $?; { cat >> g; } < a; wc -l g
cat: -: input file is output file
1
5 g
$ (sleep .3; echo late) & p=$!; i=0; while [ $i -lt 1100 ]; do : & i=$((i+1)); done; wait $p; echo done $?
late
done 0
$ [[ -v HOME ]] && echo y; [[ -v nope ]] || echo n; trap 'echo bye' EXIT; exec nosuch
y
n
sh: nosuch: command not found; run `help` to list commands
bye
[127]
]==], Transcript.FILES)
end

local function test_what_ends_a_shell_and_what_a_part_of_it_keeps()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  Transcript.holds([==[
$ sh -c 'trap "echo a; (echo b); echo c" EXIT; kill $$'; echo $?; sh -c 'kill -CONT $$; echo alive'; sh -c '(sleep .2; echo bg) & kill $$'; sleep .4; trap '' USR1; echo $?
a
b
c
143
alive
bg
trap: this shell cannot catch or ignore SIGUSR1; it catches HUP, INT and TERM
1
$ f() { local OPTIND; while getopts xy o; do echo f$o; done; }; while getopts abc o -abc; do echo $o; f -xy; done
a
fx
fy
b
fx
fy
c
fx
fy
$ (ulimit -f 1; head -c 9000 /dev/zero > f; echo $?); echo goes on; (ulimit -H -n 50; ulimit -n 60); (sleep .1; echo a) & read x < /dev/null; echo $?
0
goes on
ulimit: the soft limit cannot be above the hard one
1
a
]==], Transcript.FILES)
end
