--- Holds [`cmd.cosmic.tabos.meant`]: what a text names, whole and around a place.

local Meant = require("cmd.cosmic.tabos.meant")
local Open = require("cosmic.open")

local PATHS <const> = { "main.tl", "notes.md", "my notes.md", "my notes.md.old", "Makefile", "sub/a.md", "sub/notes.md", "apps/clock.tl", "apps/sky.tl", "a:1", "[id].html", "clock/x.md" }

local function told(got: Meant.Target?): string
  if got == nil then return "none" end
  local kind = got.kind .. " " .. got.to
  if got.line ~= nil then kind = kind .. " line " .. tostring(got.line) end
  if got.column ~= nil then kind = kind .. " column " .. tostring(got.column) end
  return kind
end

--- What is found in `text`, clicked where it has a `^`.
local function found(text: string, at?: string): string
  local before, after = text:match("^(.-)%^(.*)$")
  assert(before ~= nil and after ~= nil, text)
  return told(Meant.find({ before = before, after = after, at = at or "~" }, PATHS))
end

local function test_a_name_is_a_file_only_where_one_is_there()
  assert(found("see no^tes.md.") == "file notes.md")
  assert(found("run Make^file") == "file Makefile", "a name needs no dot")
  assert(found("see no^te.md") == "none")
  assert(found("two ^ spaces") == "none")
  assert(found("(\"no^tes.md\"),") == "file notes.md")
end

local function test_the_directory_of_the_line_comes_first_and_then_the_home()
  assert(found("no^tes.md", "~/sub") == "file sub/notes.md")
  assert(found("no^tes.md", "/home/tab/sub") == "file sub/notes.md")
  assert(found("ma^in.tl", "~/sub") == "file main.tl")
  assert(found("../ma^in.tl", "~/sub") == "file main.tl")
  assert(found("/home/tab/ma^in.tl") == "file main.tl")
  assert(found("../ma^in.tl") == "none")
  assert(found("/etc/ma^in.tl") == "none")
  assert(found("in su^b/") == "folder sub")
end

local function test_a_line_of_a_file()
  assert(found("main.t^l:42") == "file main.tl line 42")
  assert(found("main.tl:4^2:7: bad") == "file main.tl line 42 column 7")
  assert(found("main.tl:4^2:local x = 1") == "file main.tl line 42", "as grep -n prints it")
  assert(found("ma^in.tl:local x") == "file main.tl")
  assert(found("a:^1") == "file a:1", "a file of that name comes first")
end

local function test_a_name_with_spaces_is_the_longest_that_is_there()
  assert(found("open my no^tes.md now") == "file my notes.md")
  assert(found("open m^y notes.md now") == "file my notes.md")
  assert(found("see 'my not^es.md', and") == "file my notes.md")
  assert(found("your no^tes.md") == "file notes.md")
  assert(found("my notes.m^d:3: x") == "file my notes.md line 3")
  assert(found("my notes.m^d:3:local x") == "file my notes.md line 3")
  assert(found("notes.md:3:see ma^in.tl for more") == "file main.tl", "what grep found names another file")
  assert(found("open [i^d].html") == "file [id].html")
end

local function test_what_lies_between_the_signs_of_a_word()
  assert(found("[the notes](no^tes.md)") == "file notes.md")
  assert(found("file=no^tes.md,main.tl") == "file notes.md")
  assert(found("file=notes.md,ma^in.tl") == "file main.tl")
end

local function test_a_site_has_printable_signs_alone()
  assert(found("at https://a.ex^ample/?b=1.") == "site https://a.example/?b=1")
  assert(found("<https://a.ex^ample/>") == "site https://a.example/")
  assert(found("https://a.ex^ample/\u{202e}x") == "none")
  assert(found("[x](https://a.ex^ample/?q=1&r=2)") == "site https://a.example/?q=1&r=2")
  assert(found("[\"https://a.example/a\",\"https://b.ex^ample/b\"]") == "site https://b.example/b")
  assert(found("https://a.ex^ample/Foo_(bar)") == "site https://a.example/Foo_(bar)")
  assert(found("(https://a.ex^ample/Foo_(bar)).") == "site https://a.example/Foo_(bar)")
  assert(found("main^.tl=https://a.example/") == "file main.tl")
  assert(found("[x](https://a.ex^ample/)[y](https://b.example/)") == "site https://a.example/")
  assert(found("[x](https://a.example/),[y](https://b.ex^ample/)") == "site https://b.example/")
  assert(found("[https://a.ex^ample/](https://b.example/)") == "site https://a.example/")
  assert(found("[main.tl](https://a.example/):no^tes.md") == "file notes.md")
  assert(found("['https://a.example/','https://b.ex^ample/']") == "site https://b.example/")
  assert(found("|https://a.ex^ample/|x|") == "site https://a.example/")
  assert(found("**https://a.ex^ample/**") == "site https://a.example/")
end

local function test_the_part_of_the_text_that_was_meant()
  local got = assert(Meant.find({ before = "open m", after = "y notes.md now", at = "~" }, PATHS))
  assert(got.left == "m" and got.right == "y notes.md", got.left .. "|" .. got.right)
end

local function named(text: string, at: string, home: boolean): string
  return told(Meant.named(text, at, PATHS, home))
end

local function test_a_whole_text_is_one_name()
  assert(named("my notes.md", "~", true) == "file my notes.md")
  assert(named("main.tl:3", "~/sub", true) == "file main.tl line 3")
  assert(named("main.tl:3", "~/sub", false) == "none")
  assert(named("clock", "~", true) == "app apps/clock.tl")
  assert(named("sky", "~", true) == "app apps/sky.tl")
  assert(named("clock", "~", false) == "folder clock", "an app comes before a folder of its name, which is there all the same")
  assert(named("sky", "~", false) == "none")
  assert(named("/main.tl", "~/sub", true) == "file main.tl")
  assert(named("sub", "~", true) == "folder sub")
  assert(named("https://a.example/", "~", true) == "site https://a.example/")
  assert(named("", "~", true) == "none")
  assert(named("/dev/windows/k7f2/settings", "~/sub", false) == "file /dev/windows/k7f2/settings")
  assert(named("/dev/windows/k7f2/ctl", "~", true) == "none")
end

local function test_the_persons_rules()
  local Tap = require("cmd.cosmic.tabos.tap")
  local rules: {Open.Rule} = {
    { match = [[lost:(\w+)]], file = "$1.md" },
    { match = [[(?:lost|note):(\w+)]], file = "sub/$1.md" },
    { match = [[old:(\S+)]], site = "javascript:$1" },
    { match = [[#(\d+)]], site = "https://a.example/$1" },
    { match = [[^error: (.+)$]], command = "grep -rn $1 ." },
    { match = [[ask (.+)]], comment = "Why $1" },
  }
  local function ruled(text: string, whole?: boolean): string
    local before, after = text:match("^(.-)%^(.*)$")
    return told(Meant.ruled(rules, before!, after!, whole == true, PATHS))
  end
  assert(ruled("lost:n^otes") == "file notes.md")
  assert(ruled("lost:^a") == "file sub/a.md", "the file of the first rule is not there")
  assert(ruled("lost:^b") == "none")
  assert(ruled("old:^x") == "none", "an address is one of the web")
  assert(ruled("see #^12") == "site https://a.example/12")
  assert(ruled("^#12", true) == "site https://a.example/12")
  assert(ruled("^see #12", true) == "none")
  assert(ruled("error: ^it's") == "command grep -rn 'it'\\''s' .")
  local function offered(before: string): string
    local got = Tap.offer({ spot = { before = before, after = "", at = "~" }, line = "", at = "~" }, PATHS, Meant.ruled(rules, before, "", false, PATHS))
    return if got == nil then "none" else got.word .. "|" .. got.lines[1]! end
  end
  assert(offered("error: x") == "|grep -rn x .")
  assert(offered("see #12") == "'#12'|open '#12'", offered("see #12"))
  assert(offered("ask me") == "|✦ Why me")
  assert(offered("note:a") == "~/sub/a.md|open ~/sub/a.md", offered("note:a"))
end
