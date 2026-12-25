--- Holds which lines of a prompt that takes both go to the shell, and which to the agent.

local Whose = require("internal.shell.whose")

local NAMES <const> = "ls cat cd find sort git grep echo open who which kill time test type help yes make_dir mkdir touch rm head date for if while case export cosmic files edit uniq diff watch sleep vi cp mv"

local function agents(line: string, replies?: boolean): boolean
  local names: mut {string: boolean} = {}
  for name in NAMES:gmatch("%S+") do
    names[name] = true
  end
  local function file(name: string): boolean
    return name == "stars.csv" or name == "notes" or name == "all"
  end
  return Whose.agents(line, { names = names, file = file, replies = replies == true })
end

local function test_a_command_is_the_shells()
  for _, line in ipairs({
      "", "ls", "ls -la", "cat stars.csv", "cat notes all", "find . -name '*.tl'", "git status", "echo this is for you", "grep the notes", "mkdir my stuff", "sort stars.csv",
      "for x in a b c", "case this in", "while read line", "if test this = that", "export all the things", "open files", "yes", "which git", "kill 12 13", "X=1 foo the bar", "./run all of it",
      "find the files | sort", "cat 'all of it'", "cosmic sql is fun", "(cd to the moon)", "cat all", "date", "head notes stars.csv",
  }) do
    assert(not agents(line), line)
  end
end

local function test_a_slip_of_a_key_is_the_shells()
  for _, line in ipairs({ "gti status", "sl", "sl notes", "gitt commit it now", "ecoh this is it", "fidn the files", "npm install left pad", "docker ps", "python run.py", "foo", "foo bar", "foo --all of it", "foo > the file", "Makefile", "co stars.csv b.csv", "vp a.txt b.txt", "pyhton main.py data.csv", "dokcer run ubuntu", "kubctl get pods", "make test", "make clean", "convert a.png b.jpg", "nano a.txt b.txt", "cp this that", "diff in out", "go build", "make -j4 all", "Ls" }) do
    assert(not agents(line), line)
  end
end

local function test_words_are_the_agents()
  for _, line in ipairs({
      "what is in this folder?", "What's here", "draw a chart of stars.csv", "find all files bigger than 1 MB", "find what's new in the notes", "sort stars.csv by magnitude", "kill the server", "open the chart that you made",
      "who are you", "which file is the newest", "help me with this", "time to go to the moon", "if I change a star, what happens to the sky?", "test the page in my window", "hello", "thanks!", "can you see my windows",
      "summarize https://example.com/a?b=c&d=e for me", "zeig mir alle dateien", "rename it to \"Sky\"", "delete all *.txt files", "I don\u{2019}t like the color", "it costs $5, why?", "really?", "explain what `rm stars.csv` does", "what is 3 > 2?", "fix the bug in main.js; then run it", "Open the newest file", "Find the largest file", "Sort my files by size", "make a list of my files", "run the tests that failed", "explain ls -la", "tell me more & more",
  }) do
    assert(agents(line), line)
  end
end

local function test_a_word_alone_answers()
  for _, line in ipairs({ "yes", "no", "blue", "deep blue", "go ahead", "yes please", "ok" }) do
    assert(agents(line, true), line)
  end
  for _, line in ipairs({ "ls", "gti", "date", "cat notes", "yes | head", "ks", "ll", "cls", "dir", "pwf", "cst a.txt", "xd src", "make test" }) do
    assert(not agents(line, true), line)
  end
end
