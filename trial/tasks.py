import os
N=lambda s:' '.join(s.split())
def out(x): return lambda d,o:N(o)==N(x)
def rd(d,f):
    try: return open(os.path.join(d,f)).read()
    except Exception: return None
T=[
('rename','Rename each file in the current folder whose name ends in .txt so that it ends in .bak instead. File names can contain spaces.',{'a.txt':'1','my notes.txt':'2','c.md':'3'},[],lambda d,o:sorted(os.listdir(d))==['a.bak','c.md','my notes.bak'] ),
('args','Print the number of arguments of the script on the first line. Then print each argument on its own line between [ and ], such as [red]. Arguments can contain spaces.',{},['red','light blue','x'],out('3 [red] [light blue] [x]')),
('ifelse','If the file config exists in the current folder, print its content. If not, print: no config',{},[],out('no config')),
('switch','Look at the first argument. For start or run, print: starting. For stop, print: stopping. For anything else, print: usage: start or stop',{},['run'],out('starting')),
('func','Define a function greet that prints: Hello, NAME! for the name it gets as its argument. Call it for Ann, and then for the name Bo Lee, which is one argument.',{},[],out('Hello, Ann! Hello, Bo Lee!')),
('stderr','Run: ls nosuch   Show none of its output and none of its error messages. If it fails, print: failed. If it succeeds, print: ok',{},[],out('failed')),
('both','Print the word one to standard output and the word two to standard error from one group of commands, and redirect both outputs of the group into the file all.log. Then print the content of all.log.',{},[],lambda d,o:sorted(o.split())==['one','two'] and sorted((rd(d,'all.log') or '').split())==['one','two']),
('count','Put the number of lines of names.txt that contain the letter a into a variable n. Then print: n is N, with the number for N.',{'names.txt':'Dan\nBob\nJan\nCy\nMax\n'},[],out('n is 3')),
('lines','For each line of the file list.txt print the line between < and >, such as <red wine>. Lines contain spaces, and a line must stay whole.',{'list.txt':'red wine\nmilk\n2 big eggs\n'},[],out('<red wine> <milk> <2 big eggs>')),
('quote','Print exactly this line: It\'s 5 o\'clock; "Tom" paid $3 & left = ok',{},[],out('It\'s 5 o\'clock; "Tom" paid $3 & left = ok')),
('sum','Print the sum of the numbers in the file nums, which has one number on each line.',{'nums':'4\n15\n23\n'},[],out('42')),
('mkindex','The file name.txt contains a name. Make a folder with that name. In it, write a file index with the names of all .md files of the current folder, sorted, one on each line.',{'name.txt':'site\n','b.md':'','a.md':'','x.txt':''},[],lambda d,o:N(rd(d,'site/index') or '')=='a.md b.md'),
('andor','If both files a and b exist in the current folder, print: both. Otherwise print: missing',{'a':''},[],out('missing')),
('config','Set a variable port to 8080. Then write the file app.conf with exactly these three lines, with the value of the variable in place of PORT:\nhost=localhost\nport=PORT\nurl=http://localhost:PORT/',{},[],lambda d,o:(rd(d,'app.conf') or '').strip()=='host=localhost\nport=8080\nurl=http://localhost:8080/'),
('json','The first argument is an id. Write the file ctl with one line of JSON that has the field id with this id as a string and the field columns with the number 2. Example for the id k3: {"id": "k3", "columns": 2}',{},['m7'],lambda d,o:__import__('json').loads(rd(d,'ctl') or '{}')=={'id':'m7','columns':2}),
('ext','For each argument print its kind: text for a name that ends in .md or .txt, image for a name that ends in .png, other for the rest. Print lines such as: a.md text',{},['a.md','b c.txt','d.png','e'],out('a.md text b c.txt text d.png image e other')),
('retry','Define a function twice that gets a command with its arguments and runs that command two times. Use it to run: echo hi there',{},[],out('hi there hi there')),
('newest','Make a list variable with the words red, dark green and blue, where dark green is one word. Add the word white at its end. Print the number of words, and then the second word.',{},[],out('4 dark green')),
]
SOL_RC={'rename':"for(f in *.txt) { b=`{echo $f | sed 's/ /%/g; s/\\.txt$//'}; n=`{echo $f}; mv $f $\"n.x }",}
