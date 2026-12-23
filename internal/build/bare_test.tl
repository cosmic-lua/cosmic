--- What the bare verbs share (internal/build/bare.tl): the complaint prefix, the
--- exit codes, a lost write, the escape of a control byte, the redaction
--- of a URL.
-- A verb refusing a terminal on standard input is tested through a pty in
-- test/terminal/pty.tl.

local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local bare = require("internal.build.bare")

local function test_a_complaint_carries_the_verb_name()
  local lines: mut {string} = {}
  local complain = bare.complainer("json", function(line: string) lines[#lines + 1] = line end)
  complain("no such thing")
  complain("")
  assert(lines[1] == "cosmic: json: no such thing", lines[1])
  assert(lines[2] == "cosmic: json: ", lines[2])
end

local function test_a_complaint_holds_nothing_a_terminal_acts_on()
  local lines: mut {string} = {}
  local complain = bare.complainer("agent", function(line: string) lines[#lines + 1] = line end)
  complain("made x\27]52;c;Y3Vy\7\27[2K\rfine\xC2\x9B2J\xE2\x80\xAE, é\n\tand more")
  assert(lines[1] == "cosmic: agent: made x\\x1B]52;c;Y3Vy\\x07\\x1B[2K\\x0Dfine\\xC2\\x9B2J\\xE2\\x80\\xAE, é\n\tand more", lines[1])
end

--- A line no complainer made (`tailscale`'s) is escaped as it is written.
local function test_a_line_written_to_standard_error_holds_nothing_a_terminal_acts_on(tmp: string)
  local file = assert(sys.open(tmp .. "/err", sys.O_RDWR | sys.O_CREAT, 0x180))
  local kept = assert(sys.dup(2))
  assert(sys.dup2(file, 2))
  bare.err("cosmic: tailscale: a\27[2Kb")
  assert(sys.dup2(kept, 2))
  assert(sys.close(kept))
  assert(sys.close(file))
  local text = assert(Fs.read(tmp .. "/err"))
  assert(text == "cosmic: tailscale: a\\x1B[2Kb\n", text)
end

local function test_standard_output_takes_nothing_without_failing()
  local ok, _ = bare.out("")
  assert(ok)
end

local function test_a_lost_write_complains_once_and_answers_false()
  local lines: mut {string} = {}
  local complain = bare.complainer("hash", function(line: string) lines[#lines + 1] = line end)
  assert(bare.delivered(complain, true, "") == true)
  assert(#lines == 0)
  assert(bare.delivered(complain, false, "Broken pipe") == false)
  assert(#lines == 1 and lines[1] == "cosmic: hash: standard output: Broken pipe", lines[1])
end

local function test_written_is_zero_or_five()
  local lines: mut {string} = {}
  local complain = bare.complainer("rand", function(line: string) lines[#lines + 1] = line end)
  assert(bare.written(complain, true, "") == 0 and #lines == 0)
  assert(bare.written(complain, false, "No space left on device") == 5)
  assert(lines[1] == "cosmic: rand: standard output: No space left on device", lines[1])
end

local function test_print_json_writes_a_line_in_the_layout_asked_for()
  local out: mut {string} = {}
  local function write(text: string): boolean, string
    out[#out + 1] = text
    return true, ""
  end
  local function complain(line: string) error(line) end
  assert(bare.print_json(write, complain, { a = 1 }) == 0)
  assert(bare.print_json(write, complain, { a = 1 }, "expanded") == 0)
  assert(out[1] == '{"a":1}\n', out[1])
  assert(out[2] == '{\n  "a": 1\n}\n', out[2])
end

local function test_print_json_is_five_on_what_json_cannot_hold_and_on_a_lost_write()
  local out: mut {string} = {}
  local lines: mut {string} = {}
  local function write(text: string): boolean, string
    out[#out + 1] = text
    return false, "Broken pipe"
  end
  local function complain(line: string) lines[#lines + 1] = line end
  assert(bare.print_json(write, complain, "bad\255") == 5)
  assert(#out == 0 and #lines == 1 and lines[1]!:find("UTF-8", 1, true) ~= nil, lines[1])
  assert(bare.print_json(write, complain, 1) == 5)
  assert(lines[2] == "standard output: Broken pipe", lines[2])
end

local function test_standard_input_is_read_unless_it_is_a_terminal()
  if Proc.is_tty(Fs.stdin) then
    local reader, why = bare.stdin()
    assert(reader == nil and why:find("is a terminal", 1, true) ~= nil, why)
    local text, text_why = bare.read_all(bare.stdin)
    assert(text == nil and text_why == why, text_why)
    return
  end
  local reader, why = bare.stdin()
  assert(reader ~= nil and why == "", why)
  local _, _ = reader:close()
end

local function test_a_stood_in_stdin_is_read_whole_or_refused()
  local text, why = bare.read_all(bare.stdin_of("a\nb\n"))
  assert(text == "a\nb\n" and why == "", why)
  local none, none_why = bare.read_all(bare.stdin_of(nil))
  assert(none == nil and none_why == "standard input: none in this test", none_why)
end

local function test_every_control_byte_becomes_hex()
  for code = 0, 31 do
    local byte = string.char(code)
    assert(bare.escape(byte) == string.format("\\x%02X", code), "byte " .. tostring(code))
  end
  assert(bare.escape("\127") == "\\x7F")
end

local function test_plain_text_and_high_bytes_pass_through()
  assert(bare.escape("") == "")
  assert(bare.escape("plain text: ~ {}") == "plain text: ~ {}")
  assert(bare.escape("caf\xC3\xA9") == "caf\xC3\xA9")
  -- Bytes from 0x80 on pass through, invalid UTF-8 and the C1 range included.
  assert(bare.escape("\xFF\xFE\x80\x9B") == "\xFF\xFE\x80\x9B")
  assert(bare.escape("a\0b") == "a\\x00b")
end

local function test_strict_utf8_escapes_c1_and_bytes_that_are_not_utf8()
  local strict: bare.EscapeOptions = { strict_utf8 = true }
  assert(bare.escape("caf\xC3\xA9 \xE2\x82\xAC \xF0\x9F\x98\x80", strict) == "caf\xC3\xA9 \xE2\x82\xAC \xF0\x9F\x98\x80")
  -- U+00A0, the first character past the C1 range, passes; U+009F does not.
  assert(bare.escape("\xC2\xA0", strict) == "\xC2\xA0")
  assert(bare.escape("\xC2\x9F", strict) == "\\xC2\\x9F")
  assert(bare.escape("a\xC2\x9B2Jb", strict) == "a\\xC2\\x9B2Jb")
  -- A lone 8-bit CSI, a stray continuation, an overlong NUL, a surrogate
  -- and a sequence cut short at the end.
  assert(bare.escape("\x9B\x80\xC0\x80\xED\xA0\x80\xE2\x82", strict) ==
      "\\x9B\\x80\\xC0\\x80\\xED\\xA0\\x80\\xE2\\x82")
  assert(bare.escape("\27[31m\xFF", strict) == "\\x1B[31m\\xFF")
  -- A stray continuation byte right after a whole character.
  assert(bare.escape("\xC3\xA9\x9B31m \xC3\xA9\x80\x80", strict) == "\xC3\xA9\\x9B31m \xC3\xA9\\x80\\x80")
  assert(bare.escape("\xF0\xFF\xF4\xDF\x9B\x9B", strict) == "\\xF0\\xFF\\xF4\xDF\x9B\\x9B")
  -- Bidi overrides and isolates, zero-width characters and the byte
  -- order mark; U+200A and U+202F, either side of them, pass.
  assert(bare.escape("a\xE2\x80\xAEb\xE2\x81\xA6c\xE2\x80\x8Bd\xEF\xBB\xBF", strict) ==
      "a\\xE2\\x80\\xAEb\\xE2\\x81\\xA6c\\xE2\\x80\\x8Bd\\xEF\\xBB\\xBF")
  assert(bare.escape("\xE2\x80\x8A\xE2\x80\xAF", strict) == "\xE2\x80\x8A\xE2\x80\xAF")
  -- What takes no room and hides text: the ends of each range, and what stands next to them.
  for _, c in ipairs({ 0xAD, 0x61C, 0x180E, 0x2060, 0x206F, 0xFFF9, 0xFFFB, 0xE0000, 0xE0041, 0xE007F }) do
    local shown = bare.escape(utf8.char(c), strict)
    assert(shown:find("^[\\xA-F0-9]+$") ~= nil, ("U+%04X: %q"):format(c, shown))
  end
  for _, c in ipairs({ 0xAC, 0xAE, 0x180D, 0x180F, 0x205F, 0x2070, 0xFE0F, 0xFFF8, 0xFFFC, 0xE0080, 0xE0100 }) do
    assert(bare.escape(utf8.char(c), strict) == utf8.char(c), ("U+%04X"):format(c))
  end
end

local function test_backslash_is_left_alone_unless_named()
  assert(bare.escape("a\\b") == "a\\b")
  assert(bare.escape("a\\b", { keep_tab_newline = true }) == "a\\b")
  assert(bare.escape("a\\b", { named = true }) == "a\\\\b")
end

local function test_named_escapes_spell_the_common_four()
  local named: bare.EscapeOptions = { named = true }
  assert(bare.escape("\t\n\r\\", named) == "\\t\\n\\r\\\\")
  assert(bare.escape("\1\27\127\0", named) == "\\x01\\x1B\\x7F\\x00")
  for code = 0, 31 do
    local byte = string.char(code)
    local want = ({ [9] = "\\t", [10] = "\\n", [13] = "\\r" })[code] or string.format("\\x%02X", code)
    assert(bare.escape(byte, named) == want, "byte " .. tostring(code))
  end
end

local function test_keep_tab_newline_leaves_the_tab_and_newline()
  local keep: bare.EscapeOptions = { keep_tab_newline = true }
  assert(bare.escape("a\tb", keep) == "a\tb")
  assert(bare.escape("a\nb\rc\27[31m\127\11\0", keep) == "a\nb\\x0Dc\\x1B[31m\\x7F\\x0B\\x00")
  assert(bare.escape("a\tb") == "a\\x09b")
  assert(bare.escape("a\nb") == "a\\x0Ab")
end

-- An oracle written out apart from `escape`'s patterns: each of the 256
-- bytes, alone, in each spelling.
local function test_each_single_byte_escapes_as_the_oracle_says()
  local common: {integer:string} = { [9] = "\\t", [10] = "\\n", [13] = "\\r" }
  for code = 0, 255 do
    local byte = string.char(code)
    local control = code < 32 or code == 127
    local hex = string.format("\\x%02X", code)
    local plain = if control then hex else byte end
    local named = if code == 92 then "\\\\" else (if control then common[code] or hex else byte end) end
    local kept = if code == 9 or code == 10 then byte else plain end
    assert(bare.escape(byte) == plain, "plain " .. tostring(code))
    assert(bare.escape(byte, { named = true }) == named, "named " .. tostring(code))
    assert(bare.escape(byte, { keep_tab_newline = true }) == kept, "keep " .. tostring(code))
  end
end

local function test_escaped_text_holds_no_control_byte()
  local all: mut {string} = {}
  for code = 0, 255 do
    all[#all + 1] = string.char(code)
  end
  local text = table.concat(all)
  local options: {bare.EscapeOptions} = { {}, { named = true }, { keep_tab_newline = true } }
  for _, each in ipairs(options) do
    local safe = bare.escape(text, each)
    local kept = if each.keep_tab_newline == true then "[\0-\8\11-\31\127]" else "[\0-\31\127]" end
    assert(not safe:find(kept), "a control byte survived")
  end
end

local function test_a_url_loses_its_userinfo()
  assert(bare.redact_url("https://user:pw@example.com/a?b#c") == "https://***@example.com/a?b#c")
  assert(bare.redact_url("http://token@host:8080") == "http://***@host:8080")
  assert(bare.redact_url("https://a:b@c@host/p") == "https://***@host/p")
  assert(bare.redact_url("https://@host/") == "https://***@host/")
end

local function test_a_url_without_userinfo_is_unchanged()
  assert(bare.redact_url("https://example.com/a@b") == "https://example.com/a@b")
  assert(bare.redact_url("https://example.com?x=a@b") == "https://example.com?x=a@b")
  assert(bare.redact_url("example.com") == "example.com")
  assert(bare.redact_url("") == "")
  assert(bare.redact_url("not a url@x") == "not a url@x")
  assert(bare.redact_url("mailto:me@example.com") == "mailto:me@example.com")
end
