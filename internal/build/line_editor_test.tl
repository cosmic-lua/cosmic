--- Holds [`internal.build.line_editor`]: what the keys do to a line, and what is drawn.

local LineEditor = require("internal.build.line_editor")
local Test = require("cosmic.test")

Test.policy{}

local function plain(text: string): string return text end

local function new(lines?: mut {string}): LineEditor.State
  return LineEditor.new("> ", plain, { lines = lines or {}, ahead = "" })
end

--- Holds the line after `keys` to `want`, where `|` is the caret.
local function check(keys: string, want: string, lines?: mut {string})
  local state = new(lines)
  local outcome = state:take(keys)
  local got = state.left .. "|" .. state.right
  assert(outcome == "more" and state.rest == "" and got == want, ("%q gave %s, %q and %q"):format(keys, outcome, state.rest, got))
end

local function test_keys_change_the_line()
  check("abc\27[D\27[Dx", "ax|bc")
  check("abc\1x\5y", "xabcy|")
  check("aé日\127\127b", "ab|")
  check("é日\1\27[3~", "|日")
  check("one two  \23", "one |")
  check("abc\27[D\11", "ab|")
  check("abc\27[D\21", "|c")
  check("a\tb\0\7", "a  b|")
  check("a\27xb\27[200~c", "abc|")
  -- What a terminal answers of itself, and Escape before an arrow and before a key of control.
  check("a\27[?1;2cb", "ab|")
  check("ab\27\27[Dc", "ac|b")
  check("ab\27\1c", "c|ab")
  -- A control character of eight bits and one that turns the text around.
  check("a\xc2\x9b31m\xe2\x80\xaeb", "a31mb|")
end

--- What is pasted is text: only its ends of line act, which say that they were pasted.
local function test_a_paste_is_text()
  local state = new()
  assert(state:take("a\27[200~b\3\4\127\tc\n\nd\27[201~\n") == "line")
  assert(state.left == "ab  c" and state.history.pasting == true, state.left)
  state.left = ""
  assert(state:take(state.rest) == "line" and state.left == "" and state.history.pasting == true)
  assert(state:take(state.rest) == "line" and state.left == "d" and state.history.pasting == false, state.left)
  -- One whose end never came: a key that comes alone is one that was pressed.
  assert(state:take("\27[200~x") == "more" and state:take("\3") == "interrupted" and state.history.pasting == false)
end

local function test_lines_before_come_back()
  check("new\27[A", "two|", { "one", "two" })
  check("new\27[A\27[A\27[A", "one|", { "one", "two" })
  check("new\27[A\27[B\27[B", "new|", { "one", "two" })
end

local function test_a_line_ends()
  local function ends(keys: string, want: LineEditor.Outcome, rest: string)
    local state = new()
    local outcome = state:take(keys)
    assert(outcome == want and state.rest == rest, ("%q gave %s and %q"):format(keys, outcome, state.rest))
  end
  ends("a\rb\r", "line", "b\r")
  ends("a\r\nb", "line", "b")
  ends("a\3b", "interrupted", "b")
  ends("a\27\3b", "interrupted", "b")
  ends("a\27\rb", "line", "b")
  local cut = new()
  assert(cut:take("a\27[1;\rb") == "line" and cut.left == "a", cut.left)
  ends("\4", "end", "")
  ends("a\4", "more", "")
end

--- A key whose bytes come in two reads waits for the rest.
local function test_a_key_in_two_parts_waits()
  for _, part in ipairs({ "\27", "\27[", "\27[3", "\xe6\x97" }) do
    local state = new()
    local outcome = state:take("a" .. part)
    assert(outcome == "more" and state.rest == part and state.left == "a")
  end
end

--- The caret stands where the text says, over the rows that a long line takes.
local function test_a_long_line_is_drawn_over_rows()
  local state = new()
  local _ = state:take("abcdef\27[D\27[D\27[D")
  local _ = state:drawn(5)
  assert(state.row == 1)
  local again = state:drawn(5)
  assert(again == "\27[1A\r\27[J> abcdef\r", ("%q"):format(again))
  -- Two columns for each of these, so the second does not fit in the first row.
  local wide = new()
  local _ = wide:take("日本")
  local shown = wide:drawn(5)
  assert(shown == "\r\27[J> 日本\r\27[2C", ("%q"):format(shown))
  local emoji = new()
  local _ = emoji:take("✅👍🏽e\u{301}")
  shown = emoji:drawn(80)
  assert(shown:find("\r\27[7C", 1, true) ~= nil, ("%q"):format(shown))
end
