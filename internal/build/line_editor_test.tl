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
  assert(state.left == "ab\tc" and state.history.pasting == true, state.left)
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
  ends("a\n\nb", "line", "\nb")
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

--- Tab puts what may follow in place of the last word, as much as is sure, and shows the words where that is nothing.
local function test_tab_goes_on_with_a_word()
  local asked: mut {string} = {}
  local words: {string} = {}
  local function finish(left: string): integer, {string}
    asked[#asked + 1] = left
    return 3, words
  end
  local state = LineEditor.new("> ", plain, { lines = {}, ahead = "" }, finish)
  local function tab(found: {string}): string
    words = found
    assert(state:take("\t") == "more")
    return state.left .. "|" .. state.right
  end
  assert(state:take("ls a x\27[D\27[D") == "more" and state.left == "ls a")
  assert(tab({}) == "ls a| x" and state:drawn(20) == "\r\27[J> ls a x\r\27[6C")
  assert(tab({ "abé", "abè" }) == "ls ab| x", "a character is not cut")
  assert(tab({ "abé", "abè" }) == "ls ab| x")
  local shown = state:drawn(20)
  assert(shown == "\r\27[J> ls ab x\r\27[9C\r\nabé  abè\r\n\r\27[J> ls ab x\r\27[7C", ("%q"):format(shown))
  assert(state:drawn(20) == "\r\27[J> ls ab x\r\27[7C", "the words are shown once")
  assert(tab({ "'a b' " }) == "ls 'a b' | x")
  assert(asked[1] == "ls a" and #asked == 4)
  assert(state:take("\27[200~\t") == "more" and #asked == 4 and state.left == "ls 'a b' \t", "a pasted one is text")
end

--- What a file's name holds does not reach the terminal, and a long list is cut.
local function test_the_words_shown_are_safe_and_few()
  local words: mut {string} = { "\27]0;x\7" }
  for i = 1, 120 do
    words[#words + 1] = ("%03d"):format(i)
  end
  local state = LineEditor.new("> ", plain, { lines = {}, ahead = "" }, function(_: string): integer, {string}
    return 0, words
  end)
  assert(state:take("\t") == "more")
  local shown = state:drawn(80)
  assert(shown:find("\27]", 1, true) == nil and shown:find("\nand 21 more\r\n", 1, true) ~= nil, ("%q"):format(shown))
end

--- A name that Tab puts in the line is shown escaped too, and the caret stands after what is shown.
local function test_a_name_in_the_line_is_shown_escaped()
  local word = "'\27]0;x\7\nb\xff'"
  local state = LineEditor.new("\xff ", plain, { lines = {}, ahead = "" }, function(_: string): integer, {string}
    return 0, { word }
  end)
  assert(state:take("\t") == "more" and state.left == word)
  local shown = state:drawn(80)
  assert(shown == "\r\27[J\xff '\\x1B]0;x\\x07\\x0Ab\\xFF'\r\27[25C", ("%q"):format(shown))
  assert(state:take("\127\127") == "more" and state.left == word:sub(1, -3))
end

--- The colors of a prompt take no columns.
local function test_a_colored_prompt_is_as_wide_as_its_text()
  local state = LineEditor.new("\7\27]0;title\7\27[1;32m$\27(B\27[0m ", plain, { lines = {}, ahead = "" })
  assert(state:take("ab") == "more")
  local shown = state:drawn(80)
  assert(shown:sub(-5) == "\r\27[4C", ("%q"):format(shown))
end

--- A prompt of two readers: the sign says whose the line is as it stands, and Ctrl-T gives it to the other one until it is empty.
local function test_the_sign_says_whose_the_line_is()
  local other: LineEditor.Other = { sign = "* ", takes = function(text: string): boolean
    return text:find("^say ") ~= nil
  end }
  local state = LineEditor.new("~ $ ", plain, { lines = { "say it", "ls" }, ahead = "" }, nil, other)
  local function shows(keys: string, want: string)
    assert(state:take(keys) == "more")
    local shown = state:drawn(80)
    assert(shown:find("\27[J" .. want, 1, true) ~= nil and (state.words ~= nil) == (want:find("* ", 1, true) ~= nil), ("%q"):format(shown))
  end
  shows("say", "~ $ say")
  shows(" it", "~ * say it")
  shows("\20", "~ $ say it")
  shows(" | head", "~ $ say it | head")
  shows("\20", "~ * say it | head")
  shows("\21", "~ $ ")
  shows("ls", "~ $ ls")
  shows("\20", "~ * ls")
  shows("\21ls", "~ $ ls")
  shows("\20", "~ * ls")
  shows("\27[A", "~ $ ls")
  shows("\27[A", "~ * say it")
  local alone = new()
  assert(alone:take("a\20b") == "more" and alone.left == "ab")
end
