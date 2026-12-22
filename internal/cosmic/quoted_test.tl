--- [`internal.cosmic.quoted`]: a peer's text on one line of a message.

local quoted = require("internal.cosmic.quoted")

local function test_plain_text_is_only_quoted()
  assert(quoted.line("badNonce") == '"badNonce"')
  assert(quoted.line("caf\u{e9} \u{65e5}") == '"caf\u{e9} \u{65e5}"')
  assert(quoted.line("") == '""')
end

local function test_no_control_character_is_left()
  assert(quoted.line("x\nJan 1 sshd: ok") == '"x\\nJan 1 sshd: ok"', quoted.line("x\nJan 1 sshd: ok"))
  assert(quoted.line("\r\27[2J\127") == '"\\13\\27[2J\\127"', quoted.line("\r\27[2J\127"))
  assert(quoted.line("\u{9b}2J\u{2028}") == '"\\194\\1552J\\226\\128\\168"', quoted.line("\u{9b}2J\u{2028}"))
  assert(quoted.line("a\u{202e}b\u{2066}") == '"a\\226\\128\\174b\\226\\129\\166"', quoted.line("a\u{202e}b\u{2066}"))
  -- Not UTF-8: a lone C1 byte is one a Latin-1 terminal acts on.
  assert(quoted.line("\1552J") == '"\\1552J"', quoted.line("\1552J"))
end

local function test_a_long_text_is_cut_between_characters()
  local long = quoted.line(string.rep("a", 500))
  assert(long == '"' .. string.rep("a", 400) .. '..."', long)
  for lead = 397, 400 do
    local text = quoted.line(string.rep("a", lead) .. string.rep("\u{1f600}", 10))
    assert(utf8.len(text) ~= nil and text:find("\\", 1, true) == nil, text)
    assert(#text <= 405, text)
  end
end
