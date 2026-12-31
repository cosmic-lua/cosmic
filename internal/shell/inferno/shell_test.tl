--- Holds [`internal.shell.inferno.shell`] beside Inferno's own shell.

local Run = require("internal.shell.inferno.run")
local Test = require("cosmic.test")
local Transcript = require("internal.shell.transcript")
local type Shells = require("internal.shell.shell")

Test.policy({ profiles = { "system" } })

local INFERNO <const>: Transcript.Language = {
  name = "inferno",
  builtins = Run.builtins(),
  run = function(base: Shells.Shell, text: string): integer
    return Run.start(base, { text = text, args = { "A", "B C" }, ends = false, prints = false, prompts = false })
  end,
}

--- What stands here is what Inferno's own shell printed (inferno-os, the emulator for Linux, `load std expr string`).
local function test_it_does_as_the_shell_of_inferno()
  Transcript.holds([==[
$ @{x=5; cd /}; echo [$x]
[5]
$ {x=6} > /dev/null; echo [$x]; echo `{x=7; echo a}; echo [$x]
[6]
a
[7]
$ {raise broken} | cat; echo '['$status']'; {status bad; echo a}; status bad | cat; echo $status
[broken|]
a
bad|
$ {x=1; echo 1} | cat; echo $#x; echo a | {x=2; cat}; echo $#x
1
0
a
0
$ rescue '*' {echo got $exception} {raise broken}; echo '['$status']'
got broken
[]
$ for i in a b c { if {~ $i b} {raise break}; echo $i }; echo $i '['$status']'
a
b []
$ for i in a b c { if {~ $i b} {raise continue}; echo $i }
a
c
$ subfn two { result=($1 $1) }; echo ${two x} $#{two x}
x x 2
$ echo ${index 2 a b c} ${hd a b} ${tl a b c} ${join , a b} ${split : a:b} ${len abc} ${slice 1 3 abcd} ${toupper ab} ${padl 5 ab}! ${padr 5 ab}!
b a b c a,b a b 3 bc AB ab    !    ab !
$ if {~ a b} {echo 1} {~ a a} {echo 2} {echo 3}; if {~ a a} {echo 1; status bad}; echo $status
2
1
bad
$ echo a; exit; echo b
a
$ echo {ls | wc} '{a}' ; x={echo hi $*}; $x a b; echo $#x $x
{ls|wc} {a}
hi a b
1 {echo hi $*}
$ apply {echo '<'^$1^'>'} a 'b c'
<a>
<b c>
$ x=(1 2 3); y=$x(2); echo $y; (a b)=(1 2 3); echo $a : $b; (c d):=x; echo $c : $d
1 2 3 2
1 : 2 3
x :
$ echo no* '*'; echo hello > a.b; echo b > 'x y.b'; echo *.b [ab]*.b [~a]*.b [ab]c*; for f in *.b {echo '<'^$f^'>'}
no* *
a.b x y.b a.b x y.b [ab]c*
<a.b>
<x y.b>
$ no a; echo '['$status']'; no; echo '['$status']'; ntest 0; echo '['$status']'; status abc; echo '['$status']'
[yes]
[]
[false]
[abc]
$ echo hi |[1] cat; {echo e >[1=2]} |[2] sed s/e/f/; {echo out; echo err >[1=2]} >[2=1] | sed 's/^/| /'
hi
f
| out
| err
$ cat <{echo sub}; echo "{echo -n a b}^x
sub
a bx
$ echo ${unquote 'a ''b c'''} ${bquote {a b} 'c d'} ${quote {a b} 'c d'}
a b c {a b} 'c d' '{a b}' 'c d'
$ x=5; {x:=6; x=7; echo $x}; echo $x; fn a { b := 1; echo $b $#b }; a; echo $#b
7
5
1 1
0
$ ~ abc 'a*' && echo y; ~ (a b) a; echo '['$status']'; ~ b '[^a]' || echo n; ~ x (a x) && echo y
y
[]
y
$ echo ${expr 1 2 +} ${expr 7 -2 /} ${expr -7 2 %} ${expr -8 1 '>>'} ${expr -r 16 255} ${expr 16rff} ${expr 1 5 seq}
3 -3 -1 -4 16rff 255 1 2 3 4 5
$ x=(a b); echo $"x^! $#x^!; echo pre$x; x=(a b c); echo $x^.md pre^$x $x^$x; echo ($x (d e)) $#x
a b! 2!
prea preb
a.md b.md c.md prea preb prec aa bb cc
a b c d e 3
$ y=`{echo -n 'a b
> c'}; echo $#y; ifs=':'; echo `{echo a:b c}
3
a b c

$ for i in {echo no}; echo $status; for j in a b {fn $j {echo $0}}; b

{echo $0}
$ $nosuch; echo empty; '' ; echo '['$status']'
empty
[]
$ if {no $x} {echo none}; x=''; if {no $x} {echo none} {echo some}
none
some
$ echo ${join ' ' ()} ${join , a}! ${split ab xaybz}
 a ! x y z
$ x={echo $1}; $x hi; {echo $*} a b; fn g {$1 z}; g {echo got $1}
hi
a b
got z
$ echo a | {echo b; cat}; { echo c } | cat | cat; echo '['$status']'
b
a
c
[]
$ while {~ $#l 0 1 2} {l=(x $l)}; echo $l
x x x
$ x=(a b) echo $x
$ echo 'It''s 5 o''clock; "Tom" paid $3 & left = ok'; echo a#b # c
It's 5 o'clock; "Tom" paid $3 & left = ok
a
$ echo ${splitr abcd bd} ${splitl abcd cd} ${fields : a::b} ${tolower AB}
abcd  ab cd a  b ab
$ { echo $#*; for i in $* { echo '['^$i^']' } } red 'light blue' x
3
[red]
[light blue]
[x]
$ fn kind { if {~ $1 start run} {echo starting} {~ $1 stop} {echo stopping} {echo usage: start or stop} }; kind run; kind stop; kind
starting
stopping
usage: start or stop
$ if {ls nosuch >/dev/null >[2]/dev/null} {echo ok} {echo failed}
failed
$ { echo one; echo two >[1=2] } > all.log >[2=1]
> cat all.log; echo three >> all.log; cat < all.log
one
two
one
two
three
$ echo 'red  wine
> milk' > list; getlines { echo '<'^$line^'>' } < list; getlines { (n v)=${split ' ' $line}; echo $v of $n } < list
<red  wine>
<milk>
wine of red
of milk
$ echo '4
> 15' > nums; n=0; for i in `{cat nums} { n=${expr $n $i +} }; echo $n
19
$ echo site > name; echo > b.md; echo > a.md; d=`{cat name}
> mkdir $d
> ls *.md | sort > $d/index
> cat site/index
a.md
b.md
$ echo > a; if {ftest -e a && ftest -e b} {echo both} {echo missing}; if {and {ftest -f a} {ftest -d .}} {echo yes}
missing
yes
$ port=8080; echo 'host=localhost
> port='$port'
> url=http://localhost:'$port'/' > app.conf; cat app.conf
host=localhost
port=8080
url=http://localhost:8080/
$ { echo '{"id": "'$1'", "columns": 2}' } m7
{"id": "m7", "columns": 2}
$ for i in a.md 'b c.txt' d.png e { if {~ $i '*.md' '*.txt'} {echo $i text} {~ $i '*.png'} {echo $i image} {echo $i other} }
a.md text
b c.txt text
d.png image
e other
$ fn twice { $*; $* }; twice echo hi there; fn twice; whatis twice >[2] /dev/null || echo gone
hi there
hi there
gone
$ x=(red 'dark green' blue); x=($x white); echo $#x; echo ${index 2 $x}; echo ${quote $x}; echo $"x
4
dark green
red 'dark green' blue white
red dark green blue white
$ n=3
> while {! {~ $n 0}} { echo $n; n=${expr $n 1 -} }
> echo go
3
2
1
go
$ x=1; {x=2; {x:=3; x=4}; echo $x}; echo $x; y=(); echo $#y; z=''; echo $#z; n=x; echo $$n
2
2
0
1
2
$ echo $1 $2; {echo $#* $1} q; echo $*; * = (n m); echo $2
A B C
1 q
A B C
m
$ fn f {echo $0 : $* : $1}; f a 'b c'; x=f; $x d; {fn g {echo in}}; g
{echo $0 : $* : $1} : a b c : a
{echo $0 : $* : $1} : d : d
in
$ or {status a} {status b} {echo c}; and {echo a} {status b} {echo c}; echo '['$status']'; ! {status a}; echo '['$status']'
c
a
[b]
[]
$ x=`{echo a b; echo c}; echo $#x $x(2); echo ${env} > /dev/null; echo `{echo '*'}
3 a b c 2
*
$ rescue 'fail:*' {echo r $exception; status s} {raise fail:x}; echo $status; {rescue b {echo b} {raise b}; echo after}
r fail:x
s
b
after
$ echo ${hd ()} $#{hd ()} ${tl a} ${index 9 a b}!; echo ${loaded} > /dev/null; {}; echo '['$status']'
0 !
[]
$ echo ${drop abcxa a-c} ${take abcxa a-c} ${drop aab a} ${take aab a}
xa abc b aa
$ echo ${expr 2 62 '<<' 2 x} ${expr 0 9223372036854775807 - 2 -}
0 9223372036854775807
]==], "", INFERNO)
end

local function test_what_it_says_of_a_fault()
  Transcript.holds([==[
$ x=1; y:=2; sh -c 'echo [$x] [$y]'; {z=3; sh -c 'echo $z'}; l=(a 'b c'); sh -c 'echo "$l"'; fn hi {echo hi $1}; sh -c 'printenv fn-hi'
[1] []
3
a 'b c'
'{echo hi $1}'
$ x=(a b); x^c
inferno: xc: command not found; run `help` to list commands
[127]
$ false; echo '['$status']'; nosuch; echo '['$status']'; sh -c 'x=q; export x; exit 3'; echo '['$status']'
[1]
inferno: nosuch: command not found; run `help` to list commands
[127]
[3]
$ {raise broken} > /dev/null; echo after
inferno: nothing rescued the exception `broken`
[1]
$ rescue x {echo no $exception} {raise xy}; echo after
inferno: nothing rescued the exception `xy`
[1]
$ x=(a b c); echo $x^(1 2)
inferno: `$x^(1 2)`: lists of 3 and 2 words cannot be joined
[1]
$ echo $nosuch^a
inferno: `$nosuch^a`: `$nosuch` is an empty list, which cannot be joined to a word
[1]
$ echo ${nosuch a} after
inferno: ${nosuch}: no such substitution
[1]
$ x=1; echo ${x}
inferno: ${x}: no such substitution; the variable is $x
[1]
$ echo ${expr 3 x} ${expr +} after
inferno: expr: `x` needs two numbers before it, as in ${expr 2 3 x}
[1]
$ echo ${expr 1 0 /} after
inferno: expr: division by zero
[1]
$ echo a=b
inferno: -c:1: syntax error: a word with `=` in it needs quotes: write 'a=b'; an assignment is a command of its own
inferno: `cosmic sh --inferno --help` describes the language
[1]
$ if (~ a b) echo c
inferno: usage: if {condition} {commands} [{condition} {commands}]... [{others}]; `~` is no block
inferno: `cosmic sh --inferno --help` describes the language
[1]
$ if {~ a b} {echo a} else {echo b}
inferno: usage: if {condition} {commands} [{condition} {commands}]... [{others}]; `else` is no block
inferno: `cosmic sh --inferno --help` describes the language
[1]
$ for x in a b; do echo $x; done
inferno: usage: for name in [word...] {commands}
inferno: `cosmic sh --inferno --help` describes the language
[1]
$ echo "hi there"
inferno: -c:1: syntax error: only ' quotes text, as in 'two words'; `"` stands before a block, as in "{date}
inferno: `cosmic sh --inferno --help` describes the language
[1]
$ echo $(ls)
inferno: -c:1: syntax error: `$(` is not a form of this shell: write `{command} for the words that a command prints
inferno: `cosmic sh --inferno --help` describes the language
[1]
$ echo {a
> b
inferno: -c:1: syntax error: the `{` that opens here is not closed
inferno: `cosmic sh --inferno --help` describes the language
[1]
$ echo 'a
inferno: -c:1: syntax error: the quote ' that opens here is not closed
inferno: `cosmic sh --inferno --help` describes the language
[1]
$ export x
inferno: export: this shell has no `export`; every program gets the variables: write name=value
[127]
$ [ a = a ] && echo yes; [ 'a = b' ]
inferno: -c:1: syntax error: a word with `=` in it needs quotes: write '='; an assignment is a command of its own
inferno: `cosmic sh --inferno --help` describes the language
[1]
$ run nosuch.sh; echo $status
inferno: nosuch.sh: No such file or directory
bad script path
$ echo 'echo in $0 $*; fn made {echo made}; exit; echo no' > s; run s a b; made
in s a b
$ flag e +; ~ a b; echo not
[1]
$ flag x +; x=(a 'b c'); echo $x
echo a 'b c'
a b c
$ status 300
[1]
$ exit 4
[4]
$ whatis echo sed if x f hd; x=(1 '2 3'); fn f {ls | wc}; subfn g {result=1}; whatis x f g
builtin echo
builtin sed
builtin if
inferno: x: not found
inferno: f: not found
${hd}
builtin hd
x=(1 '2 3')
fn f {ls|wc}
subfn g {result=1}
$ sleep 0.1 & echo $#apid; wait; echo done
1
done
$ echo ${pid} | sed -E 's/[0-9]+/N/'; mkdir a; cd a; pwd; echo $PWD; path=(/x /y); sh -c 'echo $PATH'
N
DIR/a
DIR/a
/x:/y
$ read | cat; echo a b > f; x="{read < f}; echo $x; printf '%s-' a b; echo
a b

a-b-
$ load std expr; load tk; echo after
inferno: load tk: there is no such module; std, expr and string are always loaded
[1]
$ echo ${expr -9223372036854775807 1 - -1 /} ${expr -9223372036854775807 1 - _}; whatis '' >[2] /dev/null; echo '['$status']'
-9223372036854775808 -9223372036854775808
[not found]
$ fn f {f}; rescue 'nested*' {echo $exception} {f}
inferno: commands are nested too deep
nested too deep
$ echo '#!/bin/sh
> echo a program' > let; chmod +x let; let; path=(. $path); let
inferno: let: this shell has no `let`; write n=${expr $n 1 +}
a program
$ x=1; echo ${drop a-c abcxa}
-c
]==], "", INFERNO)
end
