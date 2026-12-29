--- Holds commands for files, `find` too, beside those of busybox: each command prints what stands under it.

local Transcript = require("internal.shell.transcript")

local function test_commands_for_files()
  Transcript.holds([==[
$ ls; ls -1 d; ls -a d; ls -d d; ls d a; ls -R; ls nope; echo $?; ls -F; ls -r; ls -S s d/f a; ls -A; ls -p
a
c
d
n
s
f
g.txt
.
..
f
g.txt
d
a

d:
f
g.txt
.:
a
c
d
n
s

./d:
f
g.txt
ls: nope: No such file or directory
1
a
c
d/
n
s
s
n
d
c
a
s
a
d/f
a
c
d
n
s
a
c
d/
n
s
$ cp a b; cat b | head -1; cp -r d e; ls e; cp a n d; ls d; cp nope x; echo $?; cp d q; echo $?; cp -v a z; cp a d/; cp -r d d2/ ; ls d2; cp a a; echo $?
one two
f
g.txt
a
f
g.txt
n
cp: nope: No such file or directory
1
cp: `d` is a directory; use -r to copy directories
1
'a' -> 'z'
a
f
g.txt
n
cp: `a` and `a` are the same file
1
$ mv a b; ls; mv b d; ls d; mv d dd; ls; mv nope x; echo $?; mv s n dd; ls dd; echo 1 > p; echo 2 > q; mv p q; cat q
b
c
d
n
s
b
f
g.txt
c
dd
n
s
mv: nope: No such file or directory
1
b
f
g.txt
n
s
1
$ rm a; ls; rm d; echo $?; rm -r d; ls; rm nope; echo $?; rm -f nope; echo $?; rm -rf nope s; ls; rm -f; echo $?
c
d
n
s
rm: `d` is a directory; use -r to remove directories
1
c
n
s
rm: nope: No such file or directory
1
0
c
n
0
$ mkdir x y; mkdir -p p/q/r; mkdir x; echo $?; mkdir u/v; echo $?; mkdir -m 700 m; stat -c %a m; rmdir x y; rmdir p; echo $?; rmdir -p p/q/r; ls
mkdir: x: File exists
1
mkdir: u/v: No such file or directory
1
700
rmdir: p: Directory not empty
1
a
c
d
m
n
s
$ ln -s a l; readlink l; cat l | head -1; ls -l l | cut -c1-4; ln a h; stat -c %h a; ln -s nope bad; cat bad; echo $?; ln -s a l; echo $?; ln -sf n l; readlink l; ln -s ../a d/up; cat d/up | head -1; readlink -f d/up; realpath d/../a; ls -F l
a
one two
lrwx
2
cat: bad: No such file or directory
1
ln: l: File exists
1
n
one two
DIR/a
DIR/a
l@
$ touch t; ls t; wc -c t; touch -d '2020-01-02 03:04:05' t; stat -c %Y t; touch -r t u; stat -c %y u | cut -c1-19; touch -c none; ls none; date -r t +%F; touch -t 202001020304.05 t; stat -c %Y t
t
0 t
1577934245
2020-01-02 03:04:05
ls: none: No such file or directory
2020-01-02
1577934245
$ chmod 600 a; stat -c %a a; chmod u+x,g+r a; stat -c %a a; chmod go= a; stat -c %A a; chmod a+r a; stat -c %a a; chmod -R 700 d; stat -c '%a %n' d/f; chmod =r a; stat -c %a a; chmod zz a; echo $?; ls -l a | cut -c1-10
600
740
-rwx------
744
700 d/f
444
chmod: `zz` is not a valid mode; write 755, u+x or go-w
1
-r--r--r--
$ basename /a/b.c; basename /a/b.c .c; basename a/; dirname /a/b/c; dirname a; dirname /a; dirname a/b/; basename /; dirname /
b.c
b
a
/a/b
.
/
a
/
/
$ stat -c '%n %s %F' a; du -s nope 2>/dev/null; echo $?; mktemp -u | wc -l; x=$(mktemp); test -f $x && echo f; rm $x; x=$(mktemp -d); test -d $x && echo d; rmdir $x; mktemp ab.XXXXXX | cut -c1-3
a 36 regular file
1
1
f
d
ab.
$ truncate -s 5 a; wc -c a; truncate -s 1k z; wc -c z; install -m 644 n nn; stat -c %a nn; install -d i/j; ls i; install -D n k/l/m; cat k/l/m | wc -l
5 a
1024 z
644
j
4
$ find . | sort; find d -type f | sort; find . -name '*.txt'; find . -maxdepth 1 -type f | sort; find . -name d -prune -o -print | sort; find d -mindepth 1 | sort; find nope; echo $?
.
./a
./c
./d
./d/f
./d/g.txt
./n
./s
d/f
d/g.txt
./d/g.txt
./a
./c
./n
./s
.
./a
./c
./n
./s
d/f
d/g.txt
find: nope: No such file or directory
1
$ find d -type f -exec echo got {} \; | sort; find d -type f -exec echo all {} + | wc -l; find . -empty; touch e; mkdir ee; find . -empty | sort; find . -size +30c -type f | sort; find . ! -type d -a \( -name a -o -name c \) | sort
got d/f
got d/g.txt
1
./e
./ee
./a
./s
./a
./c
$ touch -d '2001-01-01' old; find . -mtime +10; find . -newer old -type f | wc -l; find . -name old -delete; ls; find d -delete; ls -d d; find . -type f -print0 | tr '\0' '\n' | sort; find . -iname A; find . -path './a'; find a c; chmod 700 a; find . -perm 700 -type f; find . -perm -100 -type f
./old
6
a
c
d
n
s
ls: d: No such file or directory
./a
./c
./n
./s
./a
./a
a
c
./a
./a
$ find . -type f -exec grep -l one {} \; ; find . -name '*' -type f | xargs wc -l | tail -1; find . -type f -exec false \; -print; find -name a; find . -type d -exec test -f {}/f \; -print; find . -name a -quit; find . -zzz; echo $?
./a
33 total
./a
./d
find: no test `-zzz`
1
]==], Transcript.FILES)
end

local function test_cp_and_mv_take_the_marks_of_a_file_along()
  Transcript.holds([==[
$ mkdir w; cd w; mkdir d; echo t > a.md; echo m > a.md.marks.svg; cp a.md b.md; mv a.md c.md; ls; cat b.md.marks.svg
b.md
b.md.marks.svg
c.md
c.md.marks.svg
d
m
$ mkdir w; cd w; mkdir d; echo t > b.md; echo m > b.md.marks.svg; cp b.md c.md; cp -v b.md d; mv -v c.md d/; ls . d
'b.md' -> 'd/b.md'
'b.md.marks.svg' -> 'd/b.md.marks.svg'
'c.md' -> 'd/c.md'
'c.md.marks.svg' -> 'd/c.md.marks.svg'
.:
b.md
b.md.marks.svg
d

d:
b.md
b.md.marks.svg
c.md
c.md.marks.svg
$ mkdir w; cd w; mkdir d; echo t > b.md; echo m > b.md.marks.svg; cp b.md c.md; mv *.md* d; cd d; mkdir e; mv *.md* e; echo $?; mv e/b.md.marks.svg e/b.md .; cp -v b.md ./b.md.marks.svg e; mv b.md ./b.md.marks.svg e; ls . e
0
'b.md' -> 'e/b.md'
'./b.md.marks.svg' -> 'e/b.md.marks.svg'
.:
e

e:
b.md
b.md.marks.svg
c.md
c.md.marks.svg
$ mkdir w; cd w; mkdir d; echo t > b.md; echo m > b.md.marks.svg; echo new > n; mv n b.md; cat b.md b.md.marks.svg; echo old > o; cp -n b.md o; mv -n b.md o; cp -s b.md l; cp nope x; mv nope x; ls
new
m
cp: nope: No such file or directory
mv: nope: No such file or directory
b.md
b.md.marks.svg
d
l
o
$ mkdir w; cd w; mkdir d; echo t > b.md; echo m > b.md.marks.svg; cp b.md c.md; mv *.md* d; mkdir k; echo k > k.marks.svg; mv k/ j; cp -r d f; ls f; ls -d j*
b.md
b.md.marks.svg
c.md
c.md.marks.svg
j
j.marks.svg
$ echo t > b.md; echo m > b.md.marks.svg; mv b.md b.md.marks.svg; ls b*; cat b.md.marks.svg
b.md.marks.svg
t
$ echo t > b; echo m > b.marks.svg; cp -u b e; echo own > e; echo mine > e.marks.svg; cp -u b e; echo n | cp -ui b e; cat e.marks.svg; ln -s /dev/null nul; cp b nul; cp b /dev/null; echo $?; mkdir k; ln -s k l.marks.svg; echo l > l; cp l p; ls nul* p*
mine
0
nul
p
$ echo t > b; echo m > b.marks.svg; echo x > e; echo y > e.marks.svg; echo n | cp -i b e 2> q; cat e e.marks.svg; echo y | cp -i b e 2> q; cat e e.marks.svg; echo o > e.marks.svg; echo y | mv -i b e 2> q; cat e e.marks.svg; ls b*
x
y
t
m
t
m
ls: b*: No such file or directory
[1]
$ mkdir w w/k; cd w; echo m > k.marks.svg; cp -r k j; echo x > j.marks.svg; cp -rn k j; cat j.marks.svg; echo o > z.marks.svg; mv -n k z; cat z.marks.svg; mkdir z/f z.d z.d.marks.svg; cp -r z.d q; mv z.d z.d.marks.svg; ls
x
m
j
j.marks.svg
q
z
z.d.marks.svg
z.marks.svg
]==], Transcript.FILES)
end

local function test_edges_of_the_file_commands()
  Transcript.holds([==[
$ ln -f a a; cp -lf a a; cp -sf a a; head -1 a; ln -s a l; cp -P l a; head -1 a; cp l a; head -1 a; cp -a l m; readlink m
ln: `a` and `a` are the same file
cp: `a` and `a` are the same file
cp: `a` and `a` are the same file
one two
cp: `l` and `a` are the same file
one two
cp: `l` and `a` are the same file
one two
a
$ mkdir e; echo old > e/f; mv -T d e; echo $?; mv a nope/x; mv a a; ls; mkdir g; mv -T d g; ls g
mv: d to e: Directory not empty
1
mv: a to nope/x: No such file or directory
mv: `a` and `a` are the same file
a
c
d
e
n
s
f
g.txt
$ install nope b; install a a; head -1 a; install -m 600 a b; stat -c %a b
install: nope: No such file or directory
install: `a` and `a` are the same file
one two
600
$ cp -r d d/x; ls d; cp -r d h; ls h; ln -s nope q; readlink -f q | wc -l; realpath q/x; echo $?
cp: cannot copy a directory into itself: `d/x`
f
g.txt
f
g.txt
1
realpath: q/x: No such file or directory
1
$ find d -xdev -type f | sort; cd d; find . -name f -execdir echo {} \;; find . -name f -execdir ls {} +; find . -name nope -o -name f -print; find . -type f -delete; ls
d/f
d/g.txt
./f
find: -execdir takes one file at a time; end it with \;
./f
$ touch -d 2001-01-01 d/f; cp -u a d/f; head -1 d/f; mktemp -u --suffix=.c aXXXX | wc -c; chmod -R u+x d; stat -c %a d/f
one two
8
744
]==], Transcript.FILES)
end
