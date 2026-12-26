--- Holds commands for text, beside those of busybox: each command prints what stands under it.

local Transcript = require("internal.shell.transcript")

local function test_commands_for_text()
  Transcript.holds([==[
$ cat -n a; cat -A a; cat -b a; cat -s a a | wc -l; echo x | cat a - n | tail -1
     1	one two
     2	three four five
     3	
     4	One
     5	ten	11
one two$
three four five$
$
One$
ten^I11$
     1	one two
     2	three four five

     3	One
     4	ten	11
10
a 9
$ head -n 2 a; head -2 a; head -c 5 a; echo; head -n -3 s | tail -2; head a n
one two
three four five
one two
three four five
one t
16
17
==> a <==
one two
three four five

One
ten	11

==> n <==
b 2
a 10
c 1
a 9
$ tail -n 2 s; tail -3 s; tail -c 5 s; tail -n +18 s; tail -c +48 s; tail a n
19
20
18
19
20
9
20
18
19
20

20
==> a <==
one two
three four five

One
ten	11

==> n <==
b 2
a 10
c 1
a 9
$ wc a; wc -l a; wc a n; wc -w < a; wc -c a; cat a | wc; wc -L a
 5  8 36 a
5 a
 5  8 36 a
 4  8 17 n
 9 16 53 total
8
36 a
      5       8      36
15 a
$ cut -d: -f2 c; cut -d: -f1,3 c; cut -c2-3 a; cut -c1,3 a; cut -d' ' -f2 a; cut -d' ' -s -f2 a; cut -f2- -d: c; cut -b -3 a
y
2
x:z
1:3
ne
hr

ne
en
oe
tr

Oe
tn
two
four

One
ten	11
two
four
y:z
2:3
one
thr

One
ten
$ echo hello | tr a-y b-z; echo hello | tr -d l; echo aabbcc | tr -s ab; echo 'a b' | tr ' ' '\n'; echo Hello | tr '[:upper:]' '[:lower:]'; echo abc123 | tr -cd 0-9; echo; echo abc | tr a-c A; echo a1b2 | tr -c 'a-z\n' _
ifmmp
heo
abcc
a
b
hello
123
AAA
a_b_
$ sort n; sort -k2 -n n; sort -r n; sort -k1,1 -k2,2nr n; sort -n s | tail -2; sort -t: -k2 c; sort -u n n; cut -d' ' -f1 n | sort -u; sort -k1,1 -s n; printf '1.10\n1.9\n' | sort -V; printf '2K\n1M\n5\n' | sort -h
a 10
a 9
b 2
c 1
c 1
b 2
a 9
a 10
c 1
b 2
a 9
a 10
a 10
a 9
b 2
c 1
19
20
1:2:3
x:y:z
a 10
a 9
b 2
c 1
a
b
c
a 10
a 9
b 2
c 1
1.9
1.10
5
2K
1M
$ sort n -o out; cat out; sort -c out; echo $?; sort -c n 2>/dev/null; echo $?; printf 'b\nB\na\n' | sort -f; printf ' b\na\n' | sort -b; printf 'x\0a\0' | sort -z | tr '\0' ,
a 10
a 9
b 2
c 1
0
1
a
B
b
a
 b
a,x,%
$ printf 'a\na\nb\nA\na\n' | uniq; printf 'a\na\nb\nA\na\n' | uniq -c; printf 'a\na\nb\n' | uniq -d; printf 'a\na\nb\n' | uniq -u; printf 'a\nA\nb\n' | uniq -i; printf '1 a\n2 a\n3 b\n' | uniq -f1
a
b
A
a
      2 a
      1 b
      1 A
      1 a
a
b
a
b
1 a
3 b
$ grep one a; grep -i one a; grep -v o a; grep -c o a; grep -n t a; grep -o 't[a-z]*' a; grep -l in d/f a n; grep -L in d/f a; grep zzz a; echo $?; grep -q one a; echo $?
one two
one two
One

One
ten	11
2
1:one two
2:three four five
5:ten	11
two
three
ten
d/f
a
1
0
$ grep -E 'one|ten' a; grep 'one\|ten' a; egrep '^(One|t)' a; fgrep 'a 9' n; grep -w a n; grep -x '' a | wc -l; grep -e one -e ten a; grep '[[:digit:]]\{2\}' n; grep -E '[0-9]{2}' n; grep o a n
one two
ten	11
one two
ten	11
three four five
One
ten	11
a 9
a 10
a 9
1
one two
ten	11
a 10
a 10
a:one two
a:three four five
$ grep -A1 three a; grep -B1 three a; grep -C1 '^$' a; grep -h in d/f d/g.txt; grep -H in d/f; grep -r in d; grep -m1 t a; grep -rn sub d; grep nope /nofile; echo $?
three four five

one two
three four five
three four five

One
in
d/f:in
d/f:in
one two
d/g.txt:1:sub
grep: /nofile: No such file or directory
2
$ echo x | tee t1 t2; cat t1 t2; echo y | tee -a t1 >/dev/null; cat t1; seq 3; seq 2 4; seq 1 2 7; seq 5 -2 1; seq -w 8 11; seq -s, 3; seq 0.5 0.5 2
x
x
x
x
y
1
2
3
2
3
4
1
3
5
7
5
3
1
08
09
10
11
1,2,3
0.5
1.0
1.5
2.0
$ paste c n; paste -d, c n; paste -s s; paste -sd+ s; paste -d'\n' c c; printf 'a\nb\nc\nd\n' | paste - -
x:y:z	b 2
1:2:3	a 10
	c 1
	a 9
x:y:z,b 2
1:2:3,a 10
,c 1
,a 9
1	2	3	4	5	6	7	8	9	10	11	12	13	14	15	16	17	18	19	20
1+2+3+4+5+6+7+8+9+10+11+12+13+14+15+16+17+18+19+20
x:y:z
x:y:z
1:2:3
1:2:3
a	b
c	d
$ sort n > n1; printf 'a 10\nzz\n' > n2; comm n1 n2; comm -12 n1 n2; comm -3 n1 n2
		a 10
a 9
b 2
c 1
	zz
a 10
a 9
b 2
c 1
	zz
$ nl a; nl -ba a; fold -w5 a; fold -sw8 a; printf 'a\tb\n' | expand; printf 'a\tb\n' | expand -t4; printf '        a  b\n' | unexpand; tac n; rev a
     1	one two
     2	three four five
       
     3	One
     4	ten	11
     1	one two
     2	three four five
     3	
     4	One
     5	ten	11
one t
wo
three
 four
 five

One
ten	1
1
one two
three 
four 
five

One
ten	11
a       b
a   b
	a  b
a 9
c 1
a 10
b 2
owt eno
evif ruof eerht

enO
11	net
$ echo hello | base64; echo aGVsbG8K | base64 -d; seq 60 | base64 | head -2; echo hi | base32; echo hi | base32 | base32 -d; printf 'abcd\0ef\0ghijk\n' | strings
aGVsbG8K
hello
MQoyCjMKNAo1CjYKNwo4CjkKMTAKMTEKMTIKMTMKMTQKMTUKMTYKMTcKMTgKMTkKMjAKMjEKMjIK
MjMKMjQKMjUKMjYKMjcKMjgKMjkKMzAKMzEKMzIKMzMKMzQKMzUKMzYKMzcKMzgKMzkKNDAKNDEK
NBUQU===
hi
abcd
ghijk
$ printf 'a\nb\nc\n' | shuf | sort; yes | head -2; yes no | head -1
a
b
c
y
y
no
]==], Transcript.FILES)
end

local function test_edges_of_the_text_commands()
  Transcript.holds([==[
$ cat a >> a; echo $?; cat a > g; cat g; sort -o out nope; ls out
cat: a: input file is output file
1
one two
three four five

One
ten	11
sort: nope: No such file or directory
ls: out: No such file or directory
[1]
$ cut -c5-2 a; cut -d '' -f1 a; printf 'a\nb\n' > f; paste f f; paste -s f f; paste - - < s | head -2
cut: the range 5-2 goes down
cut: -d takes one character
a	a
b	b
a	b
a	b
1	2
3	4
$ printf 'foo bar foo-x foo_y\n' > w; grep -ob foo w; grep -now foo w; grep -w oo w; echo 'a a a' | grep -ow a; echo 'a +x b' | grep -w '+x'; grep -b -n bar w
0:foo
8:foo
14:foo
1:foo
1:foo
a
a
a
a +x b
1:0:foo bar foo-x foo_y
$ printf 'aa\nbb\0cc\n' > lines; grep -c '\`b' lines; grep -c "a\'" lines; grep -c '^zz$' lines; grep -L zz lines; grep -vc zz lines; grep -zc '^cc' lines; grep -c 'a.b' lines
1
1
0
lines
2
1
0
[1]
$ mkdir -p r/e; echo foo > r/a.c; echo foo > r/b.h; echo foo > r/e/c.c; printf 'foo\0' > r/bin; grep -r --include='*.c' foo r | sort; grep -rh --exclude='*.c' --exclude-dir=e -I foo r; ln -s .. r/e/up; grep -Rl foo r | sort
r/a.c:foo
r/e/c.c:foo
foo
r/a.c
r/b.h
r/bin
r/e/c.c
$ printf 'caf\351 x\n' | tr '\351' e; printf 'h\303\251llo\377\n' | tr -cd a-z; echo; printf 'aabb\n' | tr -s ab; printf 'h\303\251\n' | tr -c 'a-z\n' _
cafe x
hllo
ab
h__
$ echo hi | tee nope/x f2; cat f2; echo 'hello wide world' | fold -sw 8; seq 9 | shuf -n3 | wc -l; seq 9999 | base32 | base32 -d | md5sum; printf abc | base64 -w0; echo
tee: nope/x: No such file or directory
hi
hi
hello 
wide 
world
3
05fda6bec6aabc94d0fc54380ace8412  -
YWJj
$ printf '%d\n' 99999999999999999999; printf '%d %s\n' 5 x 6; timeout 0.1 tail -f a; echo $?
9223372036854775807
printf: `99999999999999999999` is out of range
5 x
6 
one two
three four five

One
ten	11
124
$ sort -t : -k 2 c; sort -k 2n n; sort -u -k 1,1 n; sort -c n
1:2:3
x:y:z
c 1
b 2
a 9
a 10
a 10
b 2
c 1
sort: line 2 is out of order: a 10
[1]
]==], Transcript.FILES)
end
