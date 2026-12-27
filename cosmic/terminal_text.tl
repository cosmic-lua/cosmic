--- @public
--- Text another party chose, made safe to print: a file name, a source line, a server's words. What a terminal would act
--- on in it is escaped.
---
---     assert(TerminalText.escape("a\27[2Jb") == "a\\x1B[2Jb")

-- It requires nothing, since every start of the tool loads it.

local record TerminalText
  --- How `escape` writes what it finds.
  record Options
    --- Write a backslash as `\\`, and tab, newline and return as `\t`,
    --- `\n` and `\r`, so the escaped text can be read back; any other
    --- control byte is `\xHH` either way. Overrides `keep_tab_newline`.
    named?: boolean
    --- Leave a tab and a newline as they are, escaping every other
    --- control byte (a header line, whose lines the caller joins with
    --- newlines, keeps its tabs). `fetch` uses it, so a carriage return
    --- is what it escapes.
    keep_tab_newline?: boolean
    --- Escape too each byte that is not part of valid UTF-8, and the
    --- bytes of each C1 control (U+0080 to U+009F, which a UTF-8
    --- terminal obeys) and of each invisible format character that
    --- reorders or hides text ([`TerminalText.spoofing`]): text another party
    --- chose, as a tailnet peer's name, then passes only as characters
    --- a terminal prints in the order they are written.
    strict_utf8?: boolean
  end
end

--- Whether code point `c` is a C1 control or a format character that
--- reorders or hides the text around it, or carries text of its own that
--- nobody sees: a soft hyphen (U+00AD), the Arabic letter mark (U+061C),
--- the Mongolian vowel separator (U+180E), a zero-width space, joiner or
--- mark (U+200B to U+200F), a line or paragraph separator or a bidi
--- embedding or override (U+2028 to U+202E), a word joiner, an invisible
--- operator, a bidi isolate or a deprecated format character (U+2060 to
--- U+206F), the byte order mark (U+FEFF), an interlinear annotation mark
--- (U+FFF9 to U+FFFB) or a tag (U+E0000 to U+E007F). A peer could otherwise
--- show a name that reads as another's. A variation selector passes, though a
--- row of them can hide bytes: emoji and Chinese and Japanese names hold
--- them.
function TerminalText.spoofing(c: integer): boolean
  return (c >= 0x80 and c <= 0x9F) or (c >= 0x200B and c <= 0x200F) or (c >= 0x2028 and c <= 0x202E) or
    (c >= 0x2060 and c <= 0x206F) or (c >= 0xFFF9 and c <= 0xFFFB) or (c >= 0xE0000 and c <= 0xE007F) or
    c == 0xAD or c == 0x061C or c == 0x180E or c == 0xFEFF
end

--- `text` with each byte from 0x80 on as `\xHH`, unless it starts a
--- valid UTF-8 character that is not [`TerminalText.spoofing`], which passes
--- whole. An escaped character comes out as one escape per byte.
local function strict_utf8(text: string): string
  local out: mut {string} = {}
  local i = 1
  while true do
    local at = text:find("[\128-\255]", i)
    if at == nil then
      out[#out + 1] = text:sub(i)
      return table.concat(out)
    end
    out[#out + 1] = text:sub(i, at - 1)
    local lead = assert(text:byte(at), "find answers a byte's index")
    -- The lead byte gives the length, never utf8.offset, which steps past
    -- any continuation bytes that follow the character as well.
    local width = if utf8.len(text, at, at) ~= 1 then 1 elseif lead < 0xE0 then 2 elseif lead < 0xF0 then 3 else 4 end
    if width > 1 and not TerminalText.spoofing((assert(utf8.codepoint(text, at), "a valid character has one"))) then
      out[#out + 1] = text:sub(at, at + width - 1)
    else
      for k = at, at + width - 1 do
        out[#out + 1] = string.format("\\x%02X", (assert(text:byte(k), "the character's bytes are there")))
      end
    end
    i = at + width
  end
end

--- `text` with each byte a terminal would act on -- 0x00 through 0x1f
--- and 0x7f -- as `\xHH`, so a name, a cell or a header never moves the
--- terminal or starts a line of its own. Bytes from 0x80 on, valid UTF-8
--- or not, pass through as they are unless `options.strict_utf8`.
--- `options` chooses the spellings of backslash, tab, newline and return. `text`
--- is the text to make safe to print. `options`: `named`, `keep_tab_newline` and
--- `strict_utf8`; all off when nil.
function TerminalText.escape(text: string, options?: TerminalText.Options): string
  local named = options ~= nil and options.named == true
  local keep_tab_newline = options ~= nil and options.keep_tab_newline == true
  local pattern = "[\0-\31\127]"
  if named then
    pattern = "[\0-\31\127\\]"
  elseif keep_tab_newline then
    pattern = "[\0-\8\11-\31\127]"
  end
  local safe = text:gsub(pattern, function(byte: string): string
    if named then
      if byte == "\\" then return "\\\\" end
      if byte == "\t" then return "\\t" end
      if byte == "\n" then return "\\n" end
      if byte == "\r" then return "\\r" end
    end
    return string.format("\\x%02X", (assert(byte:byte(), "gsub hands over one byte")))
  end)
  if options == nil or options.strict_utf8 ~= true then return safe end
  return strict_utf8(safe)
end

--- `text`, lines a person reads, with what a terminal would act on escaped: every control byte but tab and newline, and
--- what [`TerminalText.escape`] finds with `strict_utf8`. Text already escaped comes out as it is.
function TerminalText.lines(text: string): string
  -- Most lines hold none of it, and are not copied.
  if text:find("[\0-\8\11-\31\127-\255]") == nil then return text end
  return TerminalText.escape(text, { keep_tab_newline = true, strict_utf8 = true })
end

return TerminalText
