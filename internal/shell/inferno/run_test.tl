--- Holds [`internal.shell.inferno.run`]: how a line is read, the prompt, how a word goes on, and that the page is true.

local Flow = require("internal.shell.flow")
local Fs = require("cosmic.fs")
local Page = require("internal.shell.inferno.page")
local Run = require("internal.shell.inferno.run")
local Session = require("internal.shell.session")
local Syntax = require("internal.shell.inferno.syntax")
local type Failure = require("cosmic.failure")
local type Shells = require("internal.shell.shell")

--- What the prompt prints for the lines of `text`, and the status it ends with. The words that `ends` go on with are in `on`.
local function typed(text: string, home: string, ends?: string, on?: mut {string}): string, integer
  local out: mut {string} = {}
  local printed <const> = Flow.output(function(more: string): (true) | (nil, Failure)
    out[#out + 1] = more
    return true
  end)
  local status = Session.run({
    name = "inferno", args = {}, interactive = true, options = {}, builtins = Run.builtins(),
    apart = { cwd = home, vars = { HOME = home, PATH = "" },
      fds = { [0] = Flow.reader(Flow.text(text)), [1] = Flow.writer(printed), [2] = Flow.writer(printed) } },
    language = function(base: Shells.Shell): Session.Language
      local language = Run.language(base, { args = { "a", "b c" }, ends = false, prints = false, prompts = true })
      if ends ~= nil and on ~= nil then
        for _, word in ipairs(language.words(ends).words) do
          on[#on + 1] = word
        end
      end
      return language
    end,
  })
  return table.concat(out), status
end

local function home_of(profile?: string): string
  local home = assert(Fs.mkdtemp("home"))
  assert(Fs.mkdirs(home .. "/lib"))
  if profile ~= nil then assert(Fs.write(home .. "/lib/profile", profile)) end
  return home
end

local function test_a_prompt_goes_on_after_a_fault()
  local out, status = typed("echo $#* $2\nraise bad\necho [$status]\na=b=\"\nx:=1\necho $x\nexit 3\necho no\n", home_of())
  assert(status == 3)
  assert(out:find("; 2 b c\n; ", 1, true) == 1, out)
  assert(out:find("nothing rescued the exception `bad`\n; [bad]\n", 1, true) ~= nil, out)
  assert(out:find("`help` describes the language\n; ; 1\n; ", 1, true) ~= nil, out)
end

local function test_help_knows_the_commands_of_the_language()
  local out, _ = typed("help raise\nhelp cd\n", home_of())
  assert(out:find("raise is a command of the shell itself: `help`", 1, true) ~= nil, out)
  assert(out:find("cd is a command of the shell itself: `help`", 1, true) ~= nil, out)
end

local function test_a_prompt_ends_at_a_fault_where_it_is_asked_to()
  local out, status = typed("status bad\necho here\nflag e +\n~ a b\necho no\n", home_of())
  assert(status == 1)
  assert(out:find("here\n", 1, true) ~= nil and out:find("no\n", 1, true) == nil, out)
end

local function test_the_profile_runs_first_and_a_block_goes_on()
  local out, status = typed("hey you\nif {~ a a} {\necho in\n}\n", home_of("prompt=('% ' '> ')\nfn hey {echo hey $1}\n"))
  assert(status == 0)
  assert(out:find("% hey you\n% > > in\n% ", 1, true) == 1, out)
  local _, ended = typed("status bad\necho here\n", home_of("flag e +\n"))
  assert(ended == 1)
end

--- What `line` goes on with.
local function goes_on(line: string): string
  local on: mut {string} = {}
  typed("", home_of(), line, on)
  return table.concat(on, "|")
end

local function test_a_word_goes_on()
  assert(goes_on("resc") == "rescue ")
  assert(goes_on("x=`{getl") == "getlines ")
  assert(goes_on("echo ${toup") == "toupper ")
  assert(goes_on("echo $statu") == "$status")
  assert(goes_on("echo li") == "lib/")
  assert(goes_on("echo (a 'li") == "lib/")
end

local function test_the_words_of_a_line()
  local line = assert(Run.line({ "-ex", "file", "-c", "a" }))
  assert(line.ends and line.prints and line.file == "file" and line.args[1] == "-c" and line.slot == 2)
  local text = assert(Run.line({ "-c", "echo", "a" }))
  assert(text.text == "echo" and text.args[1] == "a" and text.slot == 3)
  local none, why = Run.line({ "-c" })
  assert(none == nil and why == "-c takes commands")
end

--- The page is what a reader copies from.
local function test_the_page_shows_forms_that_can_be_read()
  local count = 0
  for block in Page.text:gmatch("%b{}") do
    local read = Syntax.read(block)
    assert(read.why == nil, block)
    count = count + 1
  end
  assert(count > 20)
  for line in Page.text:gmatch("[^\n]+") do
    assert(#line <= 74, line)
  end
end
