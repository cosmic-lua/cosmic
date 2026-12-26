--- Holds commands for bytes, differences and archives, beside those of busybox: each command prints what stands under it.

local Transcript = require("internal.shell.transcript")

local function test_commands_for_data()
  Transcript.holds([==[
$ md5sum a n; sha1sum a; sha256sum a | sha256sum -c; echo $?; sha512sum < a; sha256sum a n > s1; echo zz >> n; sha256sum -c s1; echo $?; cksum a; sha3sum a; cat a | sha3sum -a 256
00fc472b7227766e4d9cd319650eef79  a
2e1e420da05257e2e67a8de72c10d0df  n
6aa8f16d2f3ba65d4bcc9ff81669fb2130099085  a
a: OK
0
dfae0e802505812ff3b8632760b99ef62ffb34ab202e1aba191143f30eec01916d21f36dcdf7d32023c63cd6a8224911b4be67ccab2638bd9a477a693e066e29  -
a: OK
n: FAILED
sha256sum: 1 of 2 computed checksums did NOT match
1
1882969843 36 a
4a47f3f555eb402fc2b3012b27d0becd5c7887aff53b0a597ac715a2  a
e0d3057d9a873c8bdde26c08b8598336a13a21e46ee45db9be0949a8ed19fc63  -
$ od a | head -3; od -c a; od -An -tx1 a; od -x a | head -2; od -b n; od -An -tu1 -N4 a; od -j3 -N5 -c a; head -c 40 /dev/zero | od; head -c 64 /dev/zero | od -v | wc -l; od -tx4 a | head -1; od -td2 -An -N6 a
0000000 067157 020145 073564 005157 064164 062562 020145 067546
0000020 071165 063040 073151 005145 047412 062556 072012 067145
0000040 030411 005061
0000000   o   n   e       t   w   o  \n   t   h   r   e   e       f   o
0000020   u   r       f   i   v   e  \n  \n   O   n   e  \n   t   e   n
0000040  \t   1   1  \n
0000044
 6f 6e 65 20 74 77 6f 0a 74 68 72 65 65 20 66 6f
 75 72 20 66 69 76 65 0a 0a 4f 6e 65 0a 74 65 6e
 09 31 31 0a
0000000 6e6f 2065 7774 0a6f 6874 6572 2065 6f66
0000020 7275 6620 7669 0a65 4f0a 656e 740a 6e65
0000000 142 040 062 012 141 040 061 060 012 143 040 061 012 141 040 071
0000020 012
0000021
 111 110 101  32
0000003       t   w   o  \n
0000010
0000000 000000 000000 000000 000000 000000 000000 000000 000000
*
0000040 000000 000000 000000 000000
0000050
5
0000000 20656e6f 0a6f7774 65726874 6f662065
  28271   8293  30580
$ hexdump -C a; hexdump a | head -3; head -c 100 /dev/zero | hexdump -C; hexdump -n 5 -C a; xxd a | head -3; xxd -p a; xxd a | xxd -r | cmp - a; xxd -p a | xxd -r -p | cmp - a; echo $?; xxd -l 5 a; xxd -s 3 -l 4 a
00000000  6f 6e 65 20 74 77 6f 0a  74 68 72 65 65 20 66 6f  |one two.three fo|
00000010  75 72 20 66 69 76 65 0a  0a 4f 6e 65 0a 74 65 6e  |ur five..One.ten|
00000020  09 31 31 0a                                       |.11.|
00000024
0000000 6e6f 2065 7774 0a6f 6874 6572 2065 6f66
0000010 7275 6620 7669 0a65 4f0a 656e 740a 6e65
0000020 3109 0a31
00000000  00 00 00 00 00 00 00 00  00 00 00 00 00 00 00 00  |................|
*
00000060  00 00 00 00                                       |....|
00000064
00000000  6f 6e 65 20 74                                    |one t|
00000005
00000000: 6f6e 6520 7477 6f0a 7468 7265 6520 666f  one two.three fo
00000010: 7572 2066 6976 650a 0a4f 6e65 0a74 656e  ur five..One.ten
00000020: 0931 310a                                .11.
6f6e652074776f0a746872656520666f757220666976650a0a4f6e650a74
656e0931310a
0
00000000: 6f6e 6520 74                             one t
00000003: 2074 776f                                 two
$ cmp a a; echo $?; cp a a2; echo x >> a2; cmp a a2; echo $?; cmp a n; echo $?; cmp -s a n; echo $?; cmp -l n c; echo $?
0
cmp: EOF on a
1
a n differ: byte 1, line 1
1
1
1 142 170
2  40  72
3  62 171
4  12  72
5 141 172
6  40  12
8  60  72
9  12  62
10 143  72
11  40  63
12  61  12
cmp: EOF on c
1
$ cp a a2; sed -i 's/three/3/;1d' a2; echo new >> a2; diff -u a a2 | tail -n +3; echo $?; diff -q a a2; diff a a > /dev/null; echo $?; mkdir q; cp a q; diff -rq . q | sort; diff -s a a; diff a nofile; echo $?
@@ -1,5 +1,5 @@
-one two
-three four five
+3 four five
 
 One
 ten	11
+new
0
Files a and a2 differ
0
Only in .: a2
Only in .: c
Only in .: d
Only in .: n
Only in .: q
Only in .: s
Files a and a are identical
diff: nofile: No such file or directory
2
$ cp a o1; sed 's/One/Uno/' a > o2; diff -u o1 o2 > p; patch o1 < p; cmp o1 o2; echo $?; patch -R o1 < p; cmp o1 a; echo $?; patch -i p o1; patch o1 < p; echo $?
patching file o1
0
patching file o1
0
patching file o1
patching file o1
patch: o1: hunk 1 does not match the text near line 1
patch: o1 is as it was
1
$ dd if=a of=o1 bs=4 count=2 2>/dev/null; cat o1; echo; dd if=a bs=2 skip=2 count=3 2>/dev/null; echo; printf 1234567890 > o2; printf AB | dd of=o2 bs=1 seek=3 conv=notrunc 2>/dev/null; cat o2; echo; printf AB | dd of=o2 bs=1 seek=3 2>/dev/null; cat o2; echo; echo abc | dd conv=ucase 2>/dev/null; dd if=nofile; echo $?
one two

two
th
123AB67890
123AB
ABC
dd: nofile: No such file or directory
1
$ split -l 2 s; ls x*; cat xab; rm x*; split -b 5 s p; ls p*; split -l 4 -a 3 s q; ls q*; split -l1 /dev/null; ls
xaa
xab
xac
xad
xae
xaf
xag
xah
xai
xaj
3
4
paa
pab
pac
pad
pae
paf
pag
pah
pai
paj
pak
qaaa
qaab
qaac
qaad
qaae
a
c
d
n
paa
pab
pac
pad
pae
paf
pag
pah
pai
paj
pak
qaaa
qaab
qaac
qaad
qaae
s
$ tar cf t.tar a d; tar tf t.tar; mkdir u; tar xf t.tar -C u; diff -r d u/d && echo same; tar czf t.tgz a n; tar tzf t.tgz; tar xzOf t.tgz n; tar -cf - d | tar -tf -; tar xf t.tar nofile; echo $?; mkdir v; tar xvf t.tar -C v a; ls v; tar -C d -cf w.tar f; tar tf w.tar
a
d/
d/f
d/g.txt
same
a
n
b 2
a 10
c 1
a 9
d/
d/f
d/g.txt
tar: nofile: not in the archive
2
a
a
f
$ gzip -k a; ls a.gz; zcat a.gz | cmp - a; echo $?; rm a; gunzip a.gz; ls; gzip < n | gunzip; bzip2 -c n | bunzip2; gzip n; ls n*; gzip -d n.gz; cat n; gunzip nofile.gz; echo $?; gzip -c a > two.gz; gzip -c n >> two.gz; zcat two.gz; echo junk | gunzip; echo $?; xz -c /dev/null | wc -c
a.gz
0
a
c
d
n
s
b 2
a 10
c 1
a 9
b 2
a 10
c 1
a 9
n.gz
b 2
a 10
c 1
a 9
gunzip: nofile.gz: No such file or directory
1
one two
three four five

One
ten	11
b 2
a 10
c 1
a 9
gunzip: -: compress: not a gzip stream
1
32
$ zip -q z a n; unzip -l z | tail -1; unzip -p z n | head -1; rm a; unzip -q z a; cmp a a && ls; unzip z a; echo $?; zip z a; echo $?; tar xf nope.tar; echo $?
       53                     2 files
b 2
a
c
d
n
s
z.zip
Archive:  z.zip
unzip: a: there is one already, and it was left; -o writes over what is there, -n leaves it and says nothing
1
zip: z.zip: there is one already, and this zip adds to none; remove it first
1
tar: nope.tar: No such file or directory
2
]==], Transcript.FILES)
end

local function test_edges_of_the_data_commands()
  Transcript.holds([==[
$ mkdir -p x/s y/k; echo 1 > x/f; echo 1 > x/s/g; echo 2 > y/f; echo z > y/s; echo q > y/k/n; diff -r x y; diff -rN x y
diff -r x/f y/f
1c1
< 1
---
> 2
Only in y: k
File x/s is a directory while file y/s is a regular file
diff -rN x/f y/f
1c1
< 1
---
> 2
diff -rN x/k/n y/k/n
0a1
> q
File x/s is a directory while file y/s is a regular file
[1]
$ cp n m; dd if=c of=m bs=1 seek=3 conv=notrunc 2> /dev/null; cat m; dd if=c of=m bs=2 seek=1 count=1 2> /dev/null; cat m; echo; dd if=/dev/zero of=o bs=1M seek=5 count=0 2> /dev/null; stat -c %s o
b 2x:y:z
1:2:3
9
b x:
5242880
$ md5sum a n > m; echo x > n; md5sum --status -c m; echo $?; md5sum --quiet -c m 2> /dev/null; echo $?; head -c 100000 /dev/zero | od; od -An -tx1 -j3 -N20 a c; seq 5 | xxd -p | xxd -r -p | head -2; xxd -i < c
1
n: FAILED
1
0000000 000000 000000 000000 000000 000000 000000 000000 000000
*
0303240
 20 74 77 6f 0a 74 68 72 65 65 20 66 6f 75 72 20
 66 69 76 65
1
2
  0x78, 0x3a, 0x79, 0x3a, 0x7a, 0x0a, 0x31, 0x3a, 0x32, 0x3a, 0x33, 0x0a
$ tar -cf t.tar a -C d f; tar -tf t.tar; tar --exclude=g.txt -cf t.tar d; tar -tf t.tar; mkdir o; tar -xf t.tar -C o; find o | sort; cd d; tar -cf t.tar ../a 2> /dev/null; tar -tf t.tar
a
f
d/
d/f
o
o/d
o/d/f
a
$ ln -s a l; gzip l; echo $?; gzip -S .q a; ls a*; gunzip -S .q a.q; ls a; zip -qr q.zip d; mkdir o; unzip -qj q.zip -d o; ls o; zstd -q -19 s; zstd -dc s.zst | tail -1
gzip: l: it is a link, and is left; -f takes what it leads to
1
a.q
a
f
g.txt
20
$ seq 3 > f; printf -- '--- f\n+++ f\n@@ -1,2 +1,2 @@\n 1\n-2\n+X\n' > p; patch -p0 < p; cat f; mkdir out; ln -s ../a out/l; printf -- '--- out/l\n+++ out/l\n@@ -1,2 +1,2 @@\n-one two\n+X\n three four five\n' > p; patch -p0 < p; head -1 a
patching file f
1
X
3
patch: the patch names `out/l`, and `out/l` is a link; name the file to patch it all the same
one two
]==], Transcript.FILES)
end

--- What git writes of a file that moves, is copied, or changes its mode, as GNU patch does it; and names that it refuses.
local function test_a_git_patch_moves_copies_and_sets_modes()
  Transcript.holds([==[
$ printf 'diff --git a/a b/o/h\nrename from a\nrename to o/h\n--- a/a\n+++ b/o/h\n@@ -1,2 +1,2 @@\n-one two\n+X\n three four five\ndiff --git a/n b/m\nsimilarity index 100%%\ncopy from n\ncopy to m\ndiff --git a/c b/c\nold mode 100644\nnew mode 104755\ndiff --git a/e b/e\nnew file mode 100755\n' > p; patch -p1 < p; ls; head -1 o/h; cmp n m; ls -l c e | cut -c1-10; patch -R -p1 < p; ls; head -1 a; ls -l c | cut -c1-10
patching file o/h (renamed from a)
patching file m (copied from n)
patching file c
patching file e
c
d
e
m
n
o
p
s
X
-rwxr-xr-x
-rwxr-xr-x
patching file a (renamed from o/h)
patching file m
patching file c
patching file e
a
c
d
n
o
p
s
one two
-rw-r--r--
$ printf 'diff --git a/a b/c\nrename from a\nrename to c\n' > p; patch -p1 < p; echo $?; ls
patch: c: the patch makes this file, and it is there already
1
a
c
d
n
p
s
$ printf 'diff --git a/l b/l\nnew file mode 120000\n--- /dev/null\n+++ b/l\n@@ -0,0 +1 @@\n+a\n' > p; patch -p1 < p; echo $?; printf -- '--- /dev/null\n+++ b/.GIT/hooks/x\n@@ -0,0 +1 @@\n+a\n' | patch -p1; echo $?; printf -- '--- /dev/null\n+++ b//../x\n@@ -0,0 +1 @@\n+a\n' | patch -p1; echo $?; ls -A
patch: l: the patch makes a link or a submodule, and only files are patched
1
patch: the patch names `.GIT/hooks/x`, which is git's own; name the file to patch it all the same
2
patch: the patch names `../x`, which is outside of this directory
2
a
c
d
n
p
s
]==], Transcript.FILES)
end

--- A patch works its files out before it writes any: files change places, a copy is of the file as it was, and a refusal, a
--- file that is not a copy any more, or one that is none leaves what is there.
local function test_a_patch_loses_no_file()
  Transcript.holds([==[
$ printf 'diff --git a/a b/n\nrename from a\nrename to n\ndiff --git a/n b/a\nrename from n\nrename to a\n' > p; patch -p1 < p; head -1 a n; patch -p1 < p; head -1 a; printf 'diff --git a/a b/n\nrename from a\nrename to n\ndiff --git a/n b/u\nrename from n\nrename to u\n' | patch -p1; head -1 n u; ls a
patching file n (renamed from a)
patching file a (renamed from n)
==> a <==
b 2

==> n <==
one two
patching file n (renamed from a)
patching file a (renamed from n)
one two
patching file n (renamed from a)
patching file u (renamed from n)
==> n <==
one two

==> u <==
b 2
ls: a: No such file or directory
[1]
$ printf -- 'diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1,2 +1,2 @@\n-one two\n+X\n three four five\ndiff --git a/a b/z\ncopy from a\ncopy to z\n' > p; patch -p1 < p; head -1 a z; patch -R -p1 < p; ls; head -1 a; patch -R -p1 < p; echo $?; ls; head -1 a
patching file a
patching file z (copied from a)
==> a <==
X

==> z <==
one two
patching file a
patching file z
a
c
d
n
p
s
one two
patching file a
patch: a: hunk 1 does not match the text near line 1
patch: a is as it was
patch: no file `z` to patch
1
a
c
d
n
p
s
one two
$ cp n m; echo more >> m; printf 'diff --git a/n b/m\ncopy from n\ncopy to m\n' | patch -R -p1; echo $?; tail -1 m; printf 'diff --git a/n b/a\nrename from n\nrename to a\ndiff --git a/a b/z\nrename from a\nrename to z\n--- a/a\n+++ b/z\n@@ -1 +1 @@\n-no\n+yes\n' | patch -p1; echo $?; head -1 a n
patching file m
patch: m is no longer a copy of n, and is kept
1
more
patching file a (renamed from n)
patching file z (renamed from a)
patch: a: hunk 1 does not match the text near line 1
patch: a is as it was
patch: the patch writes over `a` and did not move it; no file is changed
1
==> a <==
one two

==> n <==
b 2
$ printf 'diff --git a/a b/n\nrename from a\nrename to n\ndiff --git a/n b/a/x\nrename from n\nrename to a/x\n' | patch -p1; head -1 n a/x; cd d; : > e; printf 'diff --git a/e b/f\nrename from e\nrename to f\ndiff --git a/f b/h\nrename from f\nrename to h\n' | patch -E -p1; wc -c f h; ls
patching file n (renamed from a)
patching file a/x (renamed from n)
==> n <==
one two

==> a/x <==
b 2
patching file f (renamed from e)
patching file h (renamed from f)
0 f
3 h
3 total
f
g.txt
h
$ printf 'diff --git a/a b/a\ndeleted file mode 100644\n--- a/a\n+++ /dev/null\n@@ -1,5 +0,0 @@\n-one two\n-three four five\n-\n-One\n-ten\t11\ndiff --git a/a/x b/a/x\nnew file mode 100644\n--- /dev/null\n+++ b/a/x\n@@ -0,0 +1 @@\n+1\ndiff --git a/a/y b/a/y\nnew file mode 100644\n--- /dev/null\n+++ b/a/y\n@@ -0,0 +1 @@\n+2\n' > p; patch -p1 < p; ls -A a; printf 'diff --git a/c b/c\ncopy from c\ncopy to c\n' | patch -R -p1; echo $?; ls -A
patching file a
patching file a/x
patching file a/y
x
y
patch: the patch moves or copies `c` to itself
2
a
c
d
n
p
s
$ mkfifo d/x; printf 'diff --git a/a b/n\nrename from a\nrename to n\ndiff --git a/n b/a/x\nrename from n\nrename to a/x\ndiff --git a/c b/q/r/c\nrename from c\nrename to q/r/c\ndiff --git a/s b/d/x/y\nrename from s\nrename to d/x/y\n' > p; patch -s -p1 < p; echo $?; head -1 a n c; ls -A . d; printf -- '--- a/n\n+++ /dev/null\n@@ -1 +0,0 @@\n-b 2\n' | patch n; echo $?; head -1 n
patch: d/x: File exists
patch: no file is changed
1
==> a <==
one two

==> n <==
b 2

==> c <==
x:y:z
.:
a
c
d
n
p
s

d:
f
g.txt
x
patching file n
patch: n has more in it than the patch deletes, and is kept
1
a 10
$ printf -- '--- a/a\n+++ b/a\n@@ -1,2 +1,2 @@\n-one two\n+X\n three four five\n--- a/../x\n+++ b/../x\n@@ -0,0 +1 @@\n+a\n' | patch -p1; echo $?; head -1 a; printf 'diff --git a/a b/d/../../q\nrename from a\nrename to d/../../q\n' | patch -p1; ln -s d l; printf 'diff --git a/a b/l/q\ncopy from a\ncopy to l/q\n' | patch -p1; printf 'diff --git a/d b/e\nrename from d\nrename to e\n' | patch -p1; echo $?; printf 'diff --git a/a b/a\ndeleted file mode 100644\n' | patch -p1; echo $?; ls d; head -1 a
patching file a
patch: the patch names `../x`, which is outside of this directory
2
one two
patch: the patch names `d/../../q`, which is outside of this directory
patch: the patch names `l/q`, and `l` is a link; name the file to patch it all the same
patch: d: it is a dir, and only files are patched
1
patching file a
patch: a has more in it than the patch deletes, and is kept
1
f
g.txt
one two
]==], Transcript.FILES)
end

local function test_refusals_and_line_ends()
  Transcript.holds([==[
$ gzip -f -S '' a; echo $?; head -1 a; ln -s l l; readlink -f l; echo $?; timeout infinity echo b
gzip: `` is no ending of a name
usage: gzip [-cdfkv] [-1 to -9] [FILE]...
2
one two
1
b
$ mkdir x y; echo 1 > x/f; echo 1 > y/f; echo n > y/new; echo 2 >> y/f; diff -ruN x y > p; cp -r x z; cd z; patch -p1 < ../p; cat new f
patching file f
patching file new
n
1
2
$ for s in '$!N;P;D' G x 'h;g' P; do printf 'a\nb' | sed "$s" | od -c; done
0000000   a  \n   b
0000003
0000000   a  \n  \n   b  \n  \n
0000006
0000000  \n   a  \n
0000003
0000000   a  \n   b
0000003
0000000   a  \n   a  \n   b  \n   b
0000007
]==], Transcript.FILES)
end
