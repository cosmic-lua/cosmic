--- Small text operations a program otherwise writes by hand: splitting
--- on a separator, iterating over lines, trimming, testing a prefix, a
--- suffix or a part, reading a byte that must be there, cutting UTF-8
--- text to a length in bytes, making any bytes UTF-8, counting a noun, and
--- listing words in a sentence. Every separator, prefix and suffix is plain
--- text, never a Lua pattern, so a `.` or `%` in one means itself.
---
---     for line in String.lines("a\n\nb") do print(line) end -- a, "", b
--- @computes

local record String
end

--- Every piece of `text` between occurrences of `separator`, in order,
--- empty pieces included: n separators make n + 1 pieces, so
--- `split("a,", ",")` is `{ "a", "" }` and `split("", ",")` is `{ "" }`.
--- An empty separator raises.
function String.split(text: string, separator: string): {string}
  if separator == "" then
    error("string: split's separator is empty", 2)
  end
  local pieces: mut {string} = {}
  local from = 1
  while true do
    local at, stop = text:find(separator, from, true)
    if at == nil or stop == nil then break end
    pieces[#pieces + 1] = text:sub(from, at - 1)
    from = stop + 1
  end
  pieces[#pieces + 1] = text:sub(from)
  return pieces
end

--- Returns an iterator over the lines of `text`, yielding the same pieces as `split(text, "\n")`. Text ending in "\n"
--- has an empty last line ("a\n" gives "a" and ""), and "" has one empty line. A "\r" before the "\n" stays on its
--- line, so joining the lines with "\n" gives `text` back. [`Stream.lines`] drops it.
function String.lines(text: string): function(): string?
  return (text .. "\n"):gmatch("([^\n]*)\n")
end

--- `text` without the whitespace at either end: the ASCII bytes `%s`
--- matches (space, "\t", "\n", "\v", "\f", "\r"), never a multibyte
--- space such as U+00A0.
function String.trim(text: string): string
  local from = text:find("%S")
  if from == nil then return "" end
  -- Scanned back from the end: a pattern anchored at `$` would retry at
  -- every position of an inner run of whitespace.
  local to = #text
  while text:find("^%s", to) do to = to - 1 end
  return text:sub(from, to)
end

--- Whether `text` begins with `prefix`; every text begins with "".
--- Returns true when it does.
function String.starts_with(text: string, prefix: string): boolean
  return text:sub(1, #prefix) == prefix
end

--- Whether `text` ends with `suffix`; every text ends with "". Returns
--- true when it does.
function String.ends_with(text: string, suffix: string): boolean
  return suffix == "" or text:sub(-#suffix) == suffix
end

--- Whether `part` occurs in `text`; every text contains "". `part` is
--- plain text, as `text:find(part, 1, true) ~= nil` reads it, and this
--- returns a boolean that a condition and `assert` take as it is.
function String.contains(text: string, part: string): boolean
  return text:find(part, 1, true) ~= nil
end

--- Returns the byte of `text` at `index` (1-based), for code that has already checked `index` against `#text` (such
--- as a wire parser or a loop over `1, #text`). Unlike `text:byte(index)`, which returns nil past either end, this
--- raises at the caller so a missed length check fails at the read. Negative indices and 0 raise instead of counting
--- from the end.
function String.byte_at(text: string, index: integer): integer
  local byte = if index >= 1 then text:byte(index) else nil end
  if byte == nil then
    if #text == 0 then
      error(("string: byte_at(%d) reads an empty text"):format(index), 2)
    end
    error(("string: byte_at(%d) is outside the text of %s (1 to %d)"):format(
      index, String.counted(#text, "byte"), #text), 2)
  end
  return byte
end

--- Returns at most `most` bytes of UTF-8 `text`, cut without splitting a character, so a label, subject or preview
--- kept to a limit stays valid UTF-8. The cut backs up past any continuation bytes (0x80 to 0xBF) after it, so it may
--- keep fewer than `most` bytes. In text that is not UTF-8, it may drop the byte before a stray continuation byte. A
--- negative `most` raises.
function String.cut(text: string, most: integer): string
  if most < 0 then error(("string: cut(%d) keeps a negative count of bytes"):format(most), 2) end
  if #text <= most then return text end
  local at = most
  while at > 0 and (String.byte_at(text, at + 1) & 0xC0) == 0x80 do at = at - 1 end
  return text:sub(1, at)
end

--- Returns `text` as valid UTF-8. If `text` is already UTF-8, returns it unchanged. Otherwise, replaces each byte
--- that does not begin a whole character (a stray continuation byte, a cut sequence, an overlong form, a surrogate,
--- or a value past U+10FFFF) with U+FFFD. Use this before sending program output or database values to places that
--- require UTF-8, such as JSON, a terminal or an API.
function String.as_utf8(text: string): string
  -- `utf8.len` names the first byte that begins no whole character, so each valid run is one `sub`.
  local whole, first = utf8.len(text)
  if whole ~= nil then return text end
  local out: mut {string} = {}
  local at = 1
  local bad: integer? = first
  while at <= #text do
    if at > 1 then
      local _, next_bad = utf8.len(text, at)
      bad = next_bad
    end
    if bad == nil then
      out[#out + 1] = text:sub(at)
      break
    end
    if bad > at then out[#out + 1] = text:sub(at, bad - 1) end
    out[#out + 1] = "\u{FFFD}"
    at = bad + 1
  end
  return table.concat(out)
end

--- Formats `n` and `singular` as a count, such as "1 entry" or "2 entries". Uses `several` unless `n` is 1. When
--- `several` is omitted, uses `singular` with an `s`. Only 1 takes the singular, so "0 entries" and "-1 entries" are
--- plural.
function String.counted(n: integer, singular: string, several?: string): string
  return tostring(n) .. " " .. (if n == 1 then singular else several or (singular .. "s") end)
end

--- `words` as a list in a sentence, the last after `conjunction`: "a", "a
--- and b", "a, b and c". "" for no words.
---
---     String.listed({ "tar", "zip", "xz" }, "or")  -- => "tar, zip or xz"
---
--- `words` are the words, in the order to write them. `conjunction` is what
--- stands before the last; "and" when nil.
function String.listed(words: {string}, conjunction?: string): string
  local last = words[#words]
  if last == nil or #words == 1 then return last or "" end
  return table.concat(words, ", ", 1, #words - 1) .. " " .. (conjunction or "and") .. " " .. last
end

return String
