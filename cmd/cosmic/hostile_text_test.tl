--- What the tool prints of a hostile file: no byte of its text reaches the terminal as a control.

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local TerminalText = require("internal.build.terminal_text")
local invoke = require("cmd.cosmic.invoke")

--- Sets a terminal's title, turns the text around, and starts a control sequence in one character.
local HOSTILE <const> = "\27]0;PWNED\7\u{202E}\u{9B}2J"

--- Fails where `text`, which holds the hostile text, holds a byte of it that a terminal would act on.
local function harmless(text: string)
  assert(text:find("PWNED", 1, true) ~= nil, "the text is not shown at all: " .. text)
  assert(text:find("[\0-\8\11-\31\127]") == nil and text:find("\u{202E}", 1, true) == nil and
      text:find("\u{9B}", 1, true) == nil, ("%q"):format(text))
end

local function test_lines_keep_tabs_newlines_and_wide_letters()
  local plain = "a\tb\nc\u{E9}\n"
  assert(TerminalText.lines(plain) == plain)
  assert(TerminalText.lines("a\u{2060}b\u{E0041}") == "a\\xE2\\x81\\xA0b\\xF3\\xA0\\x81\\x81")
  assert(TerminalText.lines("a\27[31m\r\n\xFF") == "a\\x1B[31m\\x0D\n\\xFF")
  local once = TerminalText.lines(HOSTILE)
  harmless(once)
  assert(TerminalText.lines(once) == once)
end

local function test_a_refused_file_is_shown_escaped(tmp: string)
  assert(Fs.write(tmp .. "/bad.tl", "local b: integer = \"" .. HOSTILE .. "\"\nprint(b)\n"))
  for _, words in ipairs({ { "check", "--standalone", "bad.tl" }, { "-e", "local b: integer = \"" .. HOSTILE .. "\"" } }) do
    local ran = invoke.run(words, { cwd = tmp })
    assert(ran.code ~= 0)
    harmless(ran.stdout .. ran.stderr)
  end
end

local function test_a_complaint_that_repeats_a_word_is_escaped(tmp: string)
  for _, words in ipairs({ { "help", HOSTILE }, { HOSTILE }, { "sql", "select * from \"" .. HOSTILE .. "\"", "a.csv" } }) do
    assert(Fs.write(tmp .. "/a.csv", "a\n1\n"))
    local ran = invoke.run(words, { cwd = tmp })
    assert(ran.code ~= 0 and ran.stdout == "", ran.stdout)
    harmless(ran.stderr)
  end
end

local function test_todos_shows_a_hostile_comment_escaped(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root))
  assert(Fs.mkdirs(tmp .. "/log"))
  assert(Fs.write(root .. "/a.tl", "-- TO" .. "DO: tidy " .. HOSTILE .. "\nlocal x = 1\nreturn x\n"))
  local env = { COSMIC_BUILD_CACHE = "0", TODO_DIR = tmp .. "/log", COSMIC_BUILD_HOME = assert(Env.get("COSMIC_BUILD_HOME")) }
  for _, words in ipairs({ { "todos", "list" }, { "todos", "code" } }) do
    local ran = invoke.run(words, { cwd = root, env = env })
    assert(ran.code == 0, ran.stderr)
    harmless(ran.stdout)
  end
end
