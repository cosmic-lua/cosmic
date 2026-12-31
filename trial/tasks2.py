from tasks import N,out,rd
import os
T2=[
('backup','Copy each .conf file of the current folder into the folder old, which you must create, under the same name with .1 added at its end. Then print the names of the files in old.',{'a.conf':'1','my b.conf':'2','c.txt':''},[],lambda d,o:sorted(os.listdir(d+'/old'))==['a.conf.1','my b.conf.1'] and 'my b.conf.1' in o),
('until','Count down from 3 to 1 with a loop, one number on each line. Then print: go',{},[],out('3 2 1 go')),
('found','For each of the names cat, dog and eel print NAME yes if the file animals.txt has a line that is exactly this name, else NAME no.',{'animals.txt':'cat\neels\ndog\n'},[],out('cat yes dog yes eel no')),
('stopearly','Go through the arguments in order and print each. When an argument is stop, end the loop at once without printing it, and print: done',{},['a','b c','stop','d'],out('a b c done')),
('value','Define a function kind that prints big if its first argument has more than one digit, else small. Put its output for 42 into a variable a and its output for 7 into a variable b. Then print: 42 is A, 7 is B, with the values for A and B.',{},[],out('42 is big, 7 is small')),
('default','Print the first argument. If the script got no argument, print: none. An argument can contain spaces.',{},[],out('none')),
('fields','Each line of the file pairs has a name and a number, with one space between. Print for each line: NUMBER of NAME',{'pairs':'pears 4\nplums 12\n'},[],out('4 of pears 12 of plums')),
('must','Run these three commands in this order: cp a b, then cp nosuch c, then cp a d. Stop at the first command that fails, and then print: stopped. Commands after it must not run.',{'a':'1'},[],lambda d,o:'stopped' in o and os.path.exists(d+'/b') and not os.path.exists(d+'/d')),
]
SOL={'backup':"mkdir old\nfor f in *.conf { cp $f old/$f^.1 }\nls old",
'until':"load expr\nn=3\nwhile {! {~ $n 0}} { echo $n; n=${expr $n 1 -} }\necho go",
'found':"for i in cat dog eel { if {grep '^'^$i^'$' animals.txt >/dev/null} {echo $i yes} {echo $i no} }",
'stopearly':"{ for i in $* { if {~ $i stop} {raise break}; echo $i } }\necho done",
'value':"fn kind { if {~ $1 '??*'} {echo big} {echo small} }\na=`{kind 42}; b=`{kind 7}\necho 42 is $a, 7 is $b",
'default':"if {~ $#* 0} {echo none} {echo $1}",
'fields':"getlines { (n v)=${split ' ' $line}; echo $v of $n } < pairs",
'must':"if {and {cp a b} {cp nosuch c >[2]/dev/null} {cp a d}} {echo ok} {echo stopped}"}
SHORT='''sh here is the shell of Inferno, not a POSIX shell. What differs from rc of Plan 9:
- Control flow is commands that take blocks: if {c} {a} {else}, for i in $x {cmds}, while {c} {cmds}. There is no switch, "if not", else, && or ||: use if {c1} {a1} {c2} {a2} {else}, and {c1} {c2}, or {c1} {c2}, ! {c}. A block begins on the same line as its command.
- A word with = or " needs single quotes: echo 'a=1'.
- ${index 2 $x} is the second word of a list, ${hd $x} the first, ${tl $x} the rest. "{cmd} is the output as one word, `{cmd} as a list.
- load expr, then ${expr $n 1 +}: the operator is last.
'''
