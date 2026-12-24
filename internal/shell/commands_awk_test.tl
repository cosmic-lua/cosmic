--- Holds `awk`, beside that of busybox and gawk: each command prints what stands under it.

local Transcript = require("internal.shell.transcript")

local function test_awk()
  Transcript.holds([==[
$ awk '{print $1}' a; awk 'NR==2' a; awk -F, '{print $2, NF}' x; awk 'END{print NR}' a; awk '/one/{print NR": "$0}' a; awk 'BEGIN{print 1+2*3^2, 7%3, -3^2, 1/4, 1e6, 1e20, 0.1+0.2, 100000*100000}'; echo '3 4' | awk '{$2="x";print;print NF;$5="y";print;NF=2;print}'
one
three

One
ten
three four five
awk: x: No such file or directory
5
1: one two
19 1 -9 0.25 1000000 1e+20 0.3 10000000000
3 x
2
3 x   y
3 x
$ seq 10 | awk '{s+=$1} END{print s, s/NR}'; seq 5 | awk 'NR%2'; seq 10 | awk '/3/,/5/'; awk 'BEGIN{for(i=0;i<3;i++)printf "%d-",i;print ""; while(i>0){i--; if(i==1)continue; print i}; do{i++}while(i<5);print i}'; awk 'BEGIN{x["a"]=1;x["b"]=2;delete x["a"];for(k in x)print k,x[k];if(!("a" in x))print "no";print length(x)}'
55 5.5
1
3
5
3
4
5
0-1-2-
2
0
5
b 2
no
1
$ awk 'BEGIN{print length("hello"),substr("hello",2,3),index("hello","ll"),toupper("abc"),substr("hello",0,2),substr("hello",-1),substr("hello",4,100)}'; awk 'BEGIN{s="foo bar foo";n=gsub(/foo/,"[&]",s);print n,s;sub(/bar/,"\\&",s);print s;gsub(/o*/,"x",s);print s}'; awk 'BEGIN{n=split("a:b:c",q,":");print n,q[1],q[3];n=split("  a b  ",r);print n,r[1];print match("xxabc",/abc/),RSTART,RLENGTH; print split("",e), length(e)}'
5 ell 3 ABC h hello lo
2 [foo] bar [foo]
[foo] & [foo]
x[xfx]x x&x x[xfx]x
3 a c
2 a
3 3 3
0 0
$ awk 'function f(n){return n<2?1:n*f(n-1)} BEGIN{print f(10);print f(5)}'; awk 'function g(a,k){a[k]=k*2} BEGIN{g(z,3);print z[3]; h=5; ch(h); print h} function ch(x){x=9}'; awk 'function r(a,  i){for(i in a)s+=a[i];return s} BEGIN{a[1]=1;a[2]=5;print r(a)}'
3628800
120
6
5
6
$ awk 'BEGIN{printf "%5d|%-5s|%05.1f|%x|%c|%c|%s%%\n",42,"ab",3.14159,255,65,"hello",50; printf "%s\n"; printf("%s %s\n","a","b"); x=sprintf("%03d",7);print x; printf "%*d\n",6,42; printf "%i %e %g\n", 3.9, 12345.678, 0.0001}'
   42|ab   |003.1|ff|A|h|50%

a b
007
    42
3 1.234568e+04 0.0001
$ awk 'BEGIN{while((getline l < "a")>0)n++;print n;close("a");getline l<"a";print l; "echo hi; echo ho" | getline v;print v;"echo hi; echo ho" | getline v; print v; print (getline z < "nofile")}'; awk 'BEGIN{print "b\na" | "sort";close("sort");print "done"}'; awk 'BEGIN{r=system("exit 3");print r; print "x" > "o1"; print "y" >> "o1"; close("o1"); while((getline q<"o1")>0)print q}'; seq 6 | awk '{getline y; print $0, y}'
5
one two
hi
ho
-1
a
b
done
3
x
y
1 2
3 4
5 6
$ awk -v n=5 'BEGIN{print n+1}'; awk '{print v,$1}' v=1 n v=2 n; awk 'BEGIN{print ENVIRON["HOME"]!="" , ARGC, ARGV[1]}' q; awk '{print FILENAME,FNR,NR}' n n; awk 'BEGIN{exit 3} END{print "end"}'; echo $?; awk '{exit 4}' a; echo $?
6
1 b
1 a
1 c
1 a
2 b
2 a
2 c
2 a
1 2 q
n 1 1
n 2 2
n 3 3
n 4 4
n 1 5
n 2 6
n 3 7
n 4 8
end
3
4
$ printf 'a b\nc\n\nd e\nf\n' | awk 'BEGIN{RS=""}{print NR,$1,NF}'; printf 'a;b;c' | awk 'BEGIN{RS=";"}{print}'; printf 'a1b22c' | awk 'BEGIN{FS="[0-9]+"}{print $1,$2,$3,NF}'; echo aXbXc | awk 'BEGIN{FS="X";OFS="-"}{$1=$1;print}'; echo 'a	b c' | awk -F'\t' '{print $2}'; echo 'a|b' | awk -F'|' '{print $2}'; echo a.b | awk -F. '{print $2}'
1 a 3
2 d 3
a
b
c
a b c 3
a-b-c
b c
b
b
$ echo '10 9' | awk '{print ($1>$2), ("10">"9"), ($1>"9"), $1==10.0}'; awk 'BEGIN{print 1==1.0, "a"<"b", 2<10, "2"<"10", !0, !"", !"a"; print 1 " " 2, 1 -1, 1 " " -1; x = "A" "B"; print x; print -1 " " -2}'; awk 'BEGIN{a="x";a=a a;print a; b=1; b+=2; b*=3; b^=2; b%=7; print b, b++, ++b, b--, --b}'; awk 'BEGIN { if (x == 0 && x == "") print "unset both" }'
1 0 0 1
1 1 1 0 1 1 0
1 2 0 1-1
AB
-1-2
xx
4 4 6 6 4
unset both
$ awk 'length > 5' a; awk 'length($0) < 4 {print "short"}' a; awk '!seen[$0]++' u; awk '{a[$1]++} END{for(k in a)print k,a[k]}' u | sort; awk '{for(i=NF;i>0;i--)printf "%s%s",$i,(i>1?OFS:ORS)}' a; awk '$1 ~ /^t/ && $2 !~ /x/' a; awk '$0 ~ "o" "n"' a
one two
three four five
ten	11
short
short
awk: u: No such file or directory
awk: u: No such file or directory
two one
five four three
One
11 ten
three four five
ten	11
one two
$ awk 'BEGIN{a[1,2]=3; for(k in a){split(k,p,SUBSEP);print p[1],p[2]}; if((1,2) in a)print "yes"}'; awk 'BEGIN { print substr("x",1) ; print index("abc","") ; print int(-3.7), int("4x"), sqrt(16), exp(0), atan2(0,-1), log(1) }'; awk '
> # comment
> BEGIN {
>   x = 1; if (x)
>     print "yes"
>   else
>     print "no"
>   for (;;) { if (++n > 3) break }
>   print n ;
> }
> '
1 2
yes
x
0
-3 4 4 1 3.14159 0
yes
4
$ awk 'BEGIN{print length()}' </dev/null; echo abc | awk '{print length}'; echo "a b" | awk '{ $0="x y z"; print NF; print $NF; print $(NF-1) }'; echo 5 | awk '{print $1*2; print -$1; print $1^2; print 2**3; $1+=1; print}'; echo 'x=1' | awk -F= '$1=="x"{print $2}'; awk 'BEGIN{print toupper(substr("abc",1,1)) substr("abc",2)}'; awk 'BEGIN{getline; print; getline x; print x, NR}' s
0
3
3
z
y
10
-5
25
8
6
1
Abc
1
2 2
$ awk 'BEGIN{printf "a" "b" "\n"; print "a" > "/dev/stderr"; print substr("hello", 2); print 1,2 > "/dev/stdout"}'; awk 'BEGIN{print(1)(2); print (1)+(2); print (1,2)}'; awk 'BEGIN { "date +%Y" | getline y; print (y > 2000) }'; awk 'NR==1{next} {print; nextfile}' a n; awk '{ print; exit } END { print "e" NR }' a; awk 'BEGIN{print 010+0, "0x10"+0, 1e3, .5, "3abc"+1, "+5"+0}'
ab
a
ello
1 2
12
3
1 2
1
three four five
b 2
one two
e1
10 0 1000 0.5 4 5
$ awk 'BEGIN{print 1/0}'; echo $?; awk 'BEGIN{print foo(1)}'; echo $?; awk 'BEGIN{print 1' ; echo $?; awk 'BEGIN {CONVFMT="%d"; a=3.7; b=a ""; print b; OFMT="%.2f"; print 3.14159, 3.14159 ""}'; awk 'BEGIN{srand(1); a=rand(); srand(1); b=rand(); print a==b, a<1, srand(5), srand()}'
awk: division by zero
2
awk: no function `foo`
2
awk: line 1: a `{` has no `}`
2
3
3.14 3
1 1 1 5
]==], Transcript.FILES)
end

local function test_edges_of_awk()
  Transcript.holds([==[
$ echo 'a b/c d' | awk '{ gsub(/[[:space:]/]/, "_"); print }'; awk '{ FS = ":"; print $1 }' c c; awk 'BEGIN { RS = "[: \n]+" } { print NR ": " $0 }' c
a_b_c_d
x:y:z
1
x
1
1: x
2: y
3: z
4: 1
5: 2
6: 3
$ awk 'BEGIN { while (("seq 3" | getline x) > 0) print x; print close("seq 3"); "exit 3" | getline x; print close("exit 3") }'; awk 'BEGIN { "yes" | getline x; print x }'
1
2
3
0
3
y
$ awk 'function f(n) { return n <= 0 ? 0 : 1 + f(n - 1) } BEGIN { print f(3500) }'; awk 'function f(n) { return f(n + 1) } BEGIN { f(1) }'; seq 100000 | awk 'BEGIN { RS = "[0-9]5\n" } END { print NR }'; awk 'BEGIN { system("echo a; exit 2"); print system("exit 2") }'
3500
awk: f calls itself too deep
10000
a
2
]==], Transcript.FILES)
end
