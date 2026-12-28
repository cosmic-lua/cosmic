--- @public
--- Text another party chose, made safe to print: a file name, a source line, a server's words. What a terminal would act
--- on in it is escaped.
---
---     assert(TerminalText.escape("a\27[2Jb") == "a\\x1B[2Jb")

-- It requires nothing, since every start of the tool loads it.

local record TerminalText
  --- How `escape` writes what it finds.
  record Options
    --- Writes a backslash as `\\`, and tab, newline and return as `\t`, `\n` and `\r`, so the escaped text can be
    --- read back. Any other control byte is `\xHH` either way. Overrides `keep_tab_newline`.
    named?: boolean
    --- Leaves tabs and newlines as they are and escapes every other control byte. Use it for header lines that the
    --- caller joins with newlines, so they keep their tabs. `fetch` uses this option, so it escapes carriage returns.
    keep_tab_newline?: boolean
    --- Also escapes each byte outside valid UTF-8, each C1 control (U+0080 to U+009F, which a UTF-8 terminal obeys)
    --- and each invisible format character that reorders or hides text ([`TerminalText.spoofing`]). Text another
    --- party chose, such as a tailnet peer's name, then passes only as characters a terminal prints in the order they
    --- are written.
    strict_utf8?: boolean
  end
end

--- Returns true if code point `c` is a C1 control or one of these format characters that reorder, hide or carry
--- invisible text:
---
--- - a soft hyphen (U+00AD)
--- - the Arabic letter mark (U+061C)
--- - the Mongolian vowel separator (U+180E)
--- - a zero-width space, joiner or mark (U+200B to U+200F)
--- - a line or paragraph separator, or a bidi embedding or override (U+2028 to U+202E)
--- - a word joiner, invisible operator, bidi isolate or deprecated format character (U+2060 to U+206F)
--- - the byte order mark (U+FEFF)
--- - an interlinear annotation mark (U+FFF9 to U+FFFB)
--- - a tag (U+E0000 to U+E007F)
---
--- Without this check, a peer could show a name that reads as another's. Variation selectors pass even though a run
--- of them can hide bytes, because emoji and Chinese and Japanese names use them.
function TerminalText.spoofing(c: integer): boolean
  return (c >= 0x80 and c <= 0x9F) or (c >= 0x200B and c <= 0x200F) or (c >= 0x2028 and c <= 0x202E) or
    (c >= 0x2060 and c <= 0x206F) or (c >= 0xFFF9 and c <= 0xFFFB) or (c >= 0xE0000 and c <= 0xE007F) or
    c == 0xAD or c == 0x061C or c == 0x180E or c == 0xFEFF
end

--- Returns `text` with each byte from 0x80 on written as `\xHH`, unless it starts a valid UTF-8 character that is not
--- [`TerminalText.spoofing`]. Such characters pass whole. An escaped character becomes one escape per byte.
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
    local lead = assert(text:byte(at), "find returns a byte's index")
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

--- Returns `text` with each byte a terminal would act on (0x00 through 0x1f and 0x7f) escaped as `\xHH`, so a name,
--- cell or header never moves the terminal or starts a line of its own. Bytes from 0x80 on, valid UTF-8 or not, pass
--- through unchanged unless `options.strict_utf8` is set. `options.named` and `options.keep_tab_newline` choose how
--- backslash, tab, newline and return are written. Every option is off when `options` is nil.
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

--- Returns `text` with everything a terminal would act on escaped, keeping tabs and newlines for lines a person
--- reads. Escapes every other control byte and everything [`TerminalText.escape`] escapes with `strict_utf8`.
--- Already-escaped text passes through unchanged.
function TerminalText.lines(text: string): string
  -- Most lines hold none of it, and are not copied.
  if text:find("[\0-\8\11-\31\127-\255]") == nil then return text end
  return TerminalText.escape(text, { keep_tab_newline = true, strict_utf8 = true })
end

return TerminalText
