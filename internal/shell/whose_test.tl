--- Holds which lines of a prompt that takes both go to the shell, and which to the agent.

local Whose = require("internal.shell.whose")

local NAMES <const> = "ls cat cd find sort git grep echo open who which kill time test type help sh tar source deploy yes make_dir mkdir touch rm head date for if while case export cosmic files edit uniq diff watch sleep vi cp mv read let set tell send"

local function agents(line: string, replies?: boolean): boolean
  local names: mut {string: boolean} = {}
  for name in NAMES:gmatch("%S+") do
    names[name] = true
  end
  local function file(name: string): boolean
    return name == "stars.csv" or name == "notes" or name == "all"
  end
  return Whose.agents(line, { names = names, own = { deploy = true }, file = file, replies = replies == true })
end

local function test_a_command_is_the_shells()
  for _, line in ipairs({
      "", "ls", "ls -la", "cat stars.csv", "cat notes all", "find . -name '*.tl'", "git status", "echo this is for you", "grep the notes", "mkdir my stuff", "sort stars.csv",
      "for x in a b c", "case this in", "while read line", "if test this = that", "export all the things", "open files", "yes", "which git", "kill 12 13", "X=1 foo the bar", "./run all of it",
      "find the files | sort", "cat 'all of it'", "cosmic sql is fun", "(cd to the moon)", "cat all", "date", "head notes stars.csv",
      "sh build.sh all", "sh build.sh test all", "time sh build.sh all", "time ls to the moon", "cat a.txt all", "tar x all", "source env for prod", "deploy to prod", "deploy it all now", "tell k7f2 please look at the plan", "send k7f2", "send", "tell", "send; ls", "send k7f2; ls", "send k7f2;", "send >x", "send && ls", "send | cat", "send --help", "tell $WINDOWID look at this", "tell \"$W\" hi to them", "tell k7f3 delete the build folder", "go test all", "flutter pub get now", "helm install my chart",
  }) do
    assert(not agents(line), line)
  end
end

local function test_a_slip_of_a_key_is_the_shells()
  for _, line in ipairs({ "gti status", "sl", "sl notes", "gitt commit it now", "ecoh this is it", "fidn the files", "npm install left pad", "docker ps", "python run.py", "foo", "foo bar", "foo --all of it", "foo > the file", "Makefile", "co stars.csv b.csv", "vp a.txt b.txt", "pyhton main.py data.csv", "dokcer run ubuntu", "kubctl get pods", "make test", "make clean", "convert a.png b.jpg", "nano a.txt b.txt", "cp this that", "diff in out", "go build", "make -j4 all", "Ls", "is -la", "it status", "it commit -m 'fix it'", "get status", "get commit -m fix", "at notes.txt", "move a.txt b.txt", "gi commit it now", "Echo this is for you", "For x in a b c", "Export all the things", "find `cat the`", "cat <the >of; ls to", "cd /tmp && echo this is a test > a.txt", "sleep 5; echo time to go to the gym", "while read a; do echo $a is it; done", "read i j k", "it add the file", "it commit all", "find the a in $all of it" }) do
    assert(not agents(line), line)
  end
end

local function test_words_are_the_agents()
  for _, line in ipairs({
      "what is in this folder?", "What's here", "draw a chart of stars.csv", "find all files bigger than 1 MB", "find what's new in the notes", "sort stars.csv by magnitude", "kill the server", "open the chart that you made",
      "who are you", "which file is the newest", "help me with this", "time to go to the moon", "if I change a star, what happens to the sky?", "test the page in my window", "hello", "thanks!", "can you see my windows",
      "summarize https://example.com/a?b=c&d=e for me", "zeig mir alle dateien", "rename it to \"Sky\"", "delete all *.txt files", "I don\u{2019}t like the color", "it costs $5, why?", "really?", "explain what `rm stars.csv` does", "what is 3 > 2?", "fix the bug in main.js; then run it", "Open the newest file", "Find the largest file", "Sort my files by size", "make a list of my files", "run the tests that failed", "explain ls -la", "tell me more & more", "make a note of what `rm a.txt` does", "check what `rm a.txt` does", "run `rm x` for me", "compare a and b > c", "find out what `rm x` does", "thanks; now remove it", "explain main.js", "list files", "let me see the notes", "read the notes for me", "how are you", "can you help", "run `rm x` now", "find files where `rm x` ran", "just show me the stars", "just do it please", "tell me", "tell them that it works", "send it", "send the notes to Sam", "send 2 files to me",
  }) do
    assert(agents(line), line)
  end
end

local function test_a_word_alone_answers()
  for _, line in ipairs({ "yes", "no", "blue", "deep blue", "go ahead", "yes please", "2", "ok" }) do
    assert(agents(line, true), line)
  end
  for _, line in ipairs({ "ls", "gti", "date", "cat notes", "yes | head", "ks", "ll", "cls", "dir", "pwf", "cst a.txt", "xd src", "make test" }) do
    assert(not agents(line, true), line)
  end
end
