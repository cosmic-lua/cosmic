--- Holds `sed`, beside that of busybox and of GNU: each command prints what stands under it.

local Transcript = require("internal.shell.transcript")

local function test_sed()
  Transcript.holds([==[
$ sed 's/o/0/' a; sed 's/o/0/g' a; sed 's/o/0/2' a; sed -n 's/one/X/p' a; sed 's/\(o\)\(n\)/\2\1/' a; sed -E 's/(t)(\w+)/[\2\1]/g' a; sed 's/t.*/<&>/' a; sed 's|/|-|g;s/x/\//' c
0ne two
three f0ur five

One
ten	11
0ne tw0
three f0ur five

One
ten	11
one tw0
three four five

One
ten	11
X two
noe two
three four five

One
ten	11
one [wot]
[hreet] four five

One
[ent]	11
one <two>
<three four five>

One
<ten	11>
/:y:z
1:2:3
$ sed 2d a; sed '$d' a; sed '/^$/d' a; sed -n '2,3p' a; sed -n '/three/,/ten/p' a; sed '2,$d' a; sed '2!d' a; sed -n '$=' a; sed -n '2~2p' s | head -3; sed -n '/One/,+1p' a; sed '/one/,/three/d' a
one two

One
ten	11
one two
three four five

One
one two
three four five
One
ten	11
three four five

three four five

One
ten	11
one two
three four five
5
2
4
6
One
ten	11

One
ten	11
$ sed '1a\
> after' a; sed '1a hello' a; sed '1i\  x' a; sed '2c new' a; sed '2,3c new' a; sed -e 1d -e 's/O/o/' a
one two
after
three four five

One
ten	11
one two
hello
three four five

One
ten	11
  x
one two
three four five

One
ten	11
one two
new

One
ten	11
one two
new
One
ten	11
three four five

one
ten	11
$ sed ':a;N;$!ba;s/\n/,/g' a; sed -n 'H;${x;s/\n/,/g;p}' a; sed '1!G;h;$!d' a; sed 'N;P;D' a; sed 'n;d' a; sed '$!N;s/\n/ /' s | head -3
one two,three four five,,One,ten	11
,one two,three four five,,One,ten	11
ten	11
One

three four five
one two
one two
three four five

One
ten	11
one two

ten	11
1 2
3 4
5 6
$ sed y/abc/xyz/ n; sed 's/a/\n/' n; sed 5q s; sed -n '3{p;q}' s; sed '3q;s/1/x/' s; sed 2q5 s; echo $?; sed -n l a | head -9; sed = n; sed 's/a/A/;t;s/b/B/' n
y 2
x 10
z 1
x 9
b 2

 10
c 1

 9
1
2
3
4
5
3
x
2
3
1
2
5
one two$
three four five$
$
One$
ten\t11$
1
b 2
2
a 10
3
c 1
4
a 9
B 2
A 10
c 1
A 9
$ sed -i 's/a/Z/' n; cat n; sed -i.bak 's/Z/Y/' n; cat n n.bak; sed -n 'w out' n; cat out; sed '1r c' n; sed -s -n '1p' a n; echo 's/x/y/' > sc; sed -f sc c; sed 's/x/y/w wf' c; cat wf
b 2
Z 10
c 1
Z 9
b 2
Y 10
c 1
Y 9
b 2
Z 10
c 1
Z 9
b 2
Y 10
c 1
Y 9
b 2
x:y:z
1:2:3
Y 10
c 1
Y 9
one two
b 2
y:y:z
1:2:3
y:y:z
1:2:3
y:y:z
$ echo abc | sed 's/b*/X/g'; echo aaa | sed 's/a/b/2g'; echo 'a.b' | sed 's/\./-/'; echo 'a/b' | sed 's,/,:,'; echo hello | sed 's/l\{2\}/L/'; echo ab | sed 's/[^a]/-/'; echo 'a b' | sed 's/ /\t/'; echo foo | sed 's/\(f\|g\)o/x/'; echo FOO | sed 's/foo/x/I'; printf 'no nl' | sed 's/n/m/'
XaXcX
abb
a-b
a:b
heLo
a-
a	b
xo
x
mo nl%
$ sed 's/a' a; echo $?; sed k a; echo $?; sed '{p' a; echo $?; sed p nofile; echo $?; sed '/a/{s/1/x/;s/x/y/}' n; sed '/a/!{s/$/!/}' n; sed -n '/b/,/c/{/c/!p}' n; sed 's/x/[&]/;# comment' c
sed: the script, at character 4: the closing `/` is missing
1
sed: the script, at character 2: no command `k`
1
sed: the script, at character 3: { has no }
1
sed: nofile: No such file or directory
1
b 2
a y0
c 1
a 9
b 2!
a 10
c 1!
a 9
b 2
a 10
[x]:y:z
1:2:3
]==], Transcript.FILES)
end

local function test_edges_of_sed()
  Transcript.holds([==[
$ cp a b; sed -i 2q a b; cat a b; printf x > n; sed 'p' n; echo; sed '$a z' n; sed -n 'p;p' n n; echo; sed 'w o' n; cat o; echo; sed -i 's/x/y/' n; wc -c < n
one two
three four five
one two
three four five

One
ten	11
x
x
x
z
x
x
x
x
xx
1
$ echo 'a b/c d' | sed 's/[[:space:]/]/_/g'; echo a.b | sed 's/\x61/\x41\t/'; echo 'a]b' | sed 's/[]/]/X/'; sed -s -n '$p' a s; chmod 640 a; sed -i 1d a; stat -c %a a
a_b_c_d
A	.b
aXb
ten	11
20
640
]==], Transcript.FILES)
end
