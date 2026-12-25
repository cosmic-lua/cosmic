--- What a snippet reads of the library from the binary's docs, with no call to the agent.
local Failure = require("cosmic.failure")
local Host = require("cosmic.agent.host")
local Json = require("cosmic.json")
local Test = require("cosmic.test")

-- Host.docs reads the docs of the store, which a test holds none of.
Test.policy{ store_text = true }

local Fs = require("cosmic.fs")

--- The modules are a line each, the first clause of what each is for, but the agent's own and tooling's.
local function test_the_modules_a_snippet_may_require_are_listed_short()
  local modules = Host.modules({
    { module = "cosmic.fs", text = "Files and\n directories.", closed = "" },
    { module = "cosmic.web.route", text = "Routes.", closed = "" },
    { module = "cosmic.test", text = "Tests.", closed = "" },
    { module = "cosmic.long", text = string.rep("word ", 40), closed = "" },
    { module = "cosmic.bare", text = "", closed = "" },
    { module = "cosmic.comma", text = string.rep("a", 80) .. " b, ccccccccccc", closed = "" },
    { module = "cosmic.wide", text = string.rep("\u{e9}", 60), closed = "" },
    { module = "cosmic.csv", text = "CSV and TSV text as records and rows: an RFC 4180 reader. More.", closed = "" },
    { module = "cosmic.key", text = "Keys: keys that sign and keys that check -- and more.", closed = "" },
  })
  local lines: mut {string} = {}
  for line in modules:gmatch("[^\n]+") do
    lines[#lines + 1] = line
  end
  assert(#lines == 7 and lines[1] == "cosmic.fs: Files and directories" and lines[3] == "cosmic.bare", modules)
  assert(lines[4] == "cosmic.comma: " .. string.rep("a", 58) .. "...", modules)
  -- With no space to cut at, the cut ends at a character's end.
  assert(lines[5] == "cosmic.wide: " .. string.rep("\u{e9}", 29) .. "...", modules)
  assert(#lines[2] <= 60 + #"cosmic.long: " and lines[2]:sub(-7) == "word...", modules)
  -- The first clause past its first few words: a short head keeps what follows it.
  assert(lines[6] == "cosmic.csv: CSV and TSV text as records and rows", modules)
  assert(lines[7] == "cosmic.key: Keys: keys that sign and keys that check", modules)
end

--- Where the docs cannot be read, or nothing is asked, docs say so, as a string to print, and raise nothing.
local function test_docs_say_why_there_are_none()
  assert(Host.docs("zzqqxx"):find("host: docs: ", 1, true) == 1)
  assert(Host.docs("  ") == "host: docs: name a module, a function or words to search for")
end

--- Host.source prints each declaration it is asked for after its place; many long ones of a name are listed, and what
--- is not found is said in its place, with the rest still given.
local function test_source_prints_declarations_by_name(tmp: string)
  local a, b = tmp .. "/a.tl", tmp .. "/b.tl"
  Host.write(a, "local x = 1\n\n--- Adds.\nlocal function add(n: integer): integer\n  return n + x\nend\n")
  Host.write(b, "local function long()\n" .. ("  print(1)\n"):rep(200) .. "end\n\nlocal record R\n  record long\n" ..
      ("    a: string\n"):rep(200) .. "  end\nend\n")
  local said = Host.source("add none x", { a })
  assert(said == a .. ":3-6\n--- Adds.\nlocal function add(n: integer): integer\n  return n + x\nend\n" ..
      "host: source: nothing declares none in 1 .tl file\n" .. a .. ":1-1\nlocal x = 1", said)
  said = Host.source("long", { a, b })
  assert(said == "2 declarations of long: give a whole name or the path\n" .. b .. ":1-202 long\n" .. b ..
      ":205-406 R.long", said)
  assert(#Host.source("R.long", { tmp }) > 2000)
  assert(Host.source(" ") == "host: source: name a declaration")
  assert(Host.source("add", { tmp .. "/gone.tl" }):find("host: source: ", 1, true) == 1)
end

--- Host.write writes as `>` does: a device itself, and a program stays one that runs.
local function test_write_is_as_a_redirection(tmp: string)
  Host.write("/dev/null", "gone")
  assert(Fs.stat("/dev/null")!.kind == "char")
  Fs.write(tmp .. "/run.sh", "", 0x1ed)!
  Host.write(tmp .. "/run.sh", "echo\n")
  assert((Fs.stat(tmp .. "/run.sh")!.mode & 0x1ff) == 0x1ed)
end

--- Host.check reads a data file by its type, as its module reads it, and raises naming where it does not read; a
--- type it has no check for is refused by name. These need no checker, so they run outside a worker.
local function test_check_reads_a_data_file_by_its_type(tmp: string)
  Host.write(tmp .. "/good.json", "{\"a\": [1, 2]}\n")
  Host.check(tmp .. "/good.json")
  Host.write(tmp .. "/bad.json", "{\"a\": [1, 2,]}\n")
  Test.raises(function() Host.check(tmp .. "/bad.json") end, "host: check: " .. tmp .. "/bad.json does not pass: json: ")
  Host.write(tmp .. "/rows.jsonl", "{\"a\": 1}\n{\"b\": 2}\n")
  Host.check(tmp .. "/rows.jsonl")
  Host.write(tmp .. "/rows.ndjson", "{\"a\": 1}\n{\"b\"\n")
  Test.raises(function() Host.check(tmp .. "/rows.ndjson") end, "rows.ndjson does not pass: ")
  -- A CSV file is read as Csv.table reads it: every record as wide as the header.
  Host.write(tmp .. "/good.csv", { "name,n", "a,1", "\"b,c\",2" })
  Host.check(tmp .. "/good.csv")
  Host.write(tmp .. "/short.csv", { "name,n", "a,1", "b" })
  Test.raises(function() Host.check(tmp .. "/short.csv") end, "short.csv does not pass: ")
  Host.write(tmp .. "/open.CSV", { "name,n", "\"a,1" })
  Test.raises(function() Host.check(tmp .. "/open.CSV") end, "open.CSV does not pass: ")
  Host.write(tmp .. "/good.tsv", { "name\tn", "a,b\t1" })
  Host.check(tmp .. "/good.tsv")
  -- A type with no check is refused by name before any read; a dotted directory gives its file no type.
  Test.raises(function() Host.check(tmp .. "/notes.txt") end, "notes.txt: no check for this type; it checks .tl, .json")
  Test.raises(function() Host.check(tmp .. "/a.json/Makefile") end, "Makefile: no check for this type")
  Test.raises(function() Host.check(tmp .. "/none.json") end, "host: check: ")
end

--- Host.write and Host.edit change files, each raising where it fails, so a snippet needs no assert.
local function test_write_and_edit_change_files(tmp: string)
  assert(Fs.mkdirs(tmp .. "/d/sub"))
  Host.write(tmp .. "/d/a.tl", { "local x = 1", "-- TODO one" })
  Host.write(tmp .. "/d/sub/b.tl", "-- TODO two\nlast")
  Host.write(tmp .. "/d/c.md", {})
  assert(Fs.read(tmp .. "/d/a.tl")! == "local x = 1\n-- TODO one\n" and Fs.read(tmp .. "/d/c.md")! == "")
  assert(Fs.read(tmp .. "/d/sub/b.tl")! == "-- TODO two\nlast")
  -- Host.write writes text: raw bytes (a digest) are refused, and nothing is written.
  Test.raises(function() Host.write(tmp .. "/d/raw.txt", "ok\255") end, "byte 3 is not UTF-8 text")
  assert(not Fs.status(tmp .. "/d/raw.txt")!.exists)
  Host.write(tmp .. "/d/utf8.txt", "caf\u{E9}")
  -- edit replaces text that is in the file once, keeps CRLF, and changes nothing where any edit misses.
  Host.write(tmp .. "/d/e.txt", "one teh\r\ntwo\r\n")
  assert(Host.edit(tmp .. "/d/e.txt", { { old = "teh", new = "the" }, { old = "two", new = "2" } }) == 2)
  assert(Fs.read(tmp .. "/d/e.txt")! == "one the\r\n2\r\n", Fs.read(tmp .. "/d/e.txt")!)
  Test.raises(function()
    Host.edit(tmp .. "/d/e.txt", { { old = "one", new = "1" }, { old = "nope", new = "x" } })
  end,
    "host: edit: Could not find edits[2] in " .. tmp .. "/d/e.txt. The old must match exactly")
  Test.raises(function() Host.edit(tmp .. "/d/e.txt", { { old = "\n", new = "" } }) end, "Found more than one occurrence")
  Test.raises(function() Host.edit(tmp .. "/d/nope", { { old = "a", new = "b" } }) end, "host: edit: ")
  assert(Fs.read(tmp .. "/d/e.txt")! == "one the\r\n2\r\n")
  Test.raises(function()
    Host.edit(tmp .. "/d/e.txt", { { old = "one", new = "1" }, { old = "one the", new = "x" } })
  end,
    "Two edits overlap")
  Test.raises(function() Host.edit(tmp .. "/d/e.txt", {}) end, "at least one replacement")
  -- A list built up is typed with Host.Replacement; a link's file is edited, and the link kept.
  local edits: mut {Host.Replacement} = {}
  edits[#edits + 1] = { old = "2", new = "two" }
  assert(Fs.symlink("e.txt", tmp .. "/d/link.txt"))
  assert(Host.edit(tmp .. "/d/link.txt", edits) == 1 and Fs.read(tmp .. "/d/e.txt")! == "one the\r\ntwo\r\n")
  local target, _ = Fs.readlink(tmp .. "/d/link.txt")
  assert(target == "e.txt", target)
end

--- A snippet reads a repository through Host.git_*, with no git program: a diff is the working tree against HEAD,
--- a commit of one file leaves the other changes alone, and the files of `.git` are not written by Host.write.
local function test_git_calls_commit_one_file_and_guard_dot_git(tmp: string)
  local sys = require("cosmic.sys")
  local Git = require("cosmic.git")
  local root = tmp .. "/repo"
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n" ..
      "[user]\n\tname = Test\n\temail = test@example.com\n"))
  assert(Fs.write(root .. "/a.txt", "one\n"))
  assert(Fs.write(root .. "/b.txt", "two\n"))
  local who: Git.Person = { name = "Test", email = "test@example.com", time = 1767225900, tz = "+0000" }
  local repo = assert(Git.open(root))
  assert(repo:add({ "a.txt", "b.txt" }))
  assert(repo:commit({ message = "first", author = who, committer = who }))
  local here = assert(sys.getcwd())
  assert(sys.chdir(root))
  local ok, why = pcall(function()
    Host.write("a.txt", "one\nmore\n")
    Host.write("b.txt", "two\nmore\n")
    Host.write("c.txt", "new\n")
    local status = Host.git_status()
    assert(#status.unstaged == 2 and status.untracked[1] == "c.txt", "status")
    local diff = Host.git_diff({ "a.txt" })
    assert(diff:find("+more", 1, true) ~= nil and diff:find("a/a.txt", 1, true) ~= nil and
        diff:find("b.txt", 1, true) == nil, diff)
    -- Host.git_add and Host.git_commit are served by the agent (internal/build/agent_git_test.tl).
    assert(repo:add({ "a.txt" }))
    local oid = assert(repo:commit({ message = "a: add more", author = who, committer = who }))
    local log = Host.git_log(2)
    assert(#log == 2 and log[1]!.oid == oid and log[1]!.message == "a: add more\n", "log")
    local after = Host.git_status()
    assert(#after.staged == 0 and #after.unstaged == 1 and after.unstaged[1]!.path == "b.txt", "left alone")
    local raised, message = pcall(Host.write, ".git/config", "[alias]\n")
    assert(raised == false and tostring(message):find("inside .git", 1, true) ~= nil, tostring(message))
    raised, message = pcall(Host.edit, "sub/../.git/hooks/pre-commit", { { old = "a", new = "b" } })
    assert(raised == false and tostring(message):find("inside .git", 1, true) ~= nil, tostring(message))
  end)
  assert(sys.chdir(here))
  assert(ok, tostring(why))
end

--- What `call` raises where the agent answers each of its calls with the next of `answers`.
local function raised(answers: {Json.Value}, call: function()): string
  local asked = 0
  Host.connect(function(_: string, _: Json.Value): (Json.Value) | (nil, Failure)
    asked = asked + 1
    local answer = answers[asked]
    if answer == nil then return nil, Failure.new("a call past the last answer") end
    return answer
  end)
  local ok, why = pcall(call)
  assert(not ok, "a reply of another shape was taken")
  assert(asked == #answers, "the call asked " .. tostring(asked) .. " times")
  return tostring(why)
end

--- A reply that is not of the shape a call's answer has is refused, naming the call, and never handed to the snippet.
local function test_a_reply_of_another_shape_is_refused()
  local pushing = function() local _ = Host.git_push("agent/x") end
  local opening = function() local _ = Host.github_pr({ branch = "agent/x", title = "X" }) end
  local reading = function() local _ = Host.output(1) end
  for _, case in ipairs({
      { answers = { 7 }, call = function() local _ = Host.git_commit("x") end, says = "git_commit: the agent answered no oid" },
      { answers = { { branch = "agent/x" } }, call = pushing, says = "git_push: the agent answered no branch" },
      { answers = { { oid = "1f" } }, call = pushing, says = "git_push: the agent answered no branch" },
      { answers = { { number = "7", url = "https://x.test" } }, call = opening, says = "github_pr: " },
      { answers = { { number = 7 } }, call = opening, says = "github_pr: " },
      { answers = { Json.array({ { n = 3 } }), Json.array({ { part = 3 } }) }, call = reading,
          says = "output 1 changed as it was read" },
      { answers = { 7 }, call = function() local _ = Host.use("stamp") end, says = "use: the agent's reply is no text" },
  }) do
    local why = raised(case.answers, case.call)
    assert(why:find("host: ", 1, true) ~= nil and why:find(case.says, 1, true) ~= nil, why)
  end
end
