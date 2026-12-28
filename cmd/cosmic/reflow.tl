--- Reflows `cosmic help` prose to one width, so hand-edited text never prints lines that run past the width or stop
--- short of it. A verb's module overview keeps its original line breaks. This module joins each paragraph and list
--- item and wraps them again at spaces.
---
--- Three kinds of line:
---
--- - Prose, a line that starts in the first column, joins the prose lines next to it into one paragraph.
--- - A list item starts with `- `; the lines after it indented by two spaces continue it, and wrap under its first
---   word.
--- - Any other indented line, a command or an example, prints as it is.
---
--- A blank line ends a paragraph or an item. A word wider than the width keeps a line of its own: no line breaks
--- inside a word.

local record Reflow
  --- A line of a text, by what [`Reflow.lines`] makes of it.
  record Line
    --- The line as written.
    text: string
    --- "prose", "item" (an item's first line), "more" (an item's next
    --- line), "verbatim" or "blank".
    kind: string
  end
end

--- Wraps `text` into lines of at most `width` characters at spaces, with no trailing newline. A `code` span breaks
--- only when it is longer than `width`, and an unbroken span keeps its spaces. A word longer than `width` keeps its
--- own line. `text` is split at runs of white space outside a span. `indent` prefixes each line after the first and
--- counts toward `width`.
function Reflow.wrapped(text: string, width: integer, indent?: string): string
  local lines: mut {string} = {}
  local line = ""
  local lead = ""
  local words: mut {string} = {}
  local span = ""
  for gap, piece in text:gmatch("(%s*)(%S+)") do
    -- Inside a span the spaces are the code's own; a line break there is one space.
    span = if span == "" then piece else span .. (if gap:match("^ +$") ~= nil then gap else " " end) .. piece end
    local _, ticks = span:gsub("`", "")
    if ticks % 2 == 0 or #span > width then
      if #span > width then
        for each in span:gmatch("%S+") do
          words[#words + 1] = each
        end
      else
        words[#words + 1] = span
      end
      span = ""
    end
  end
  for each in span:gmatch("%S+") do
    words[#words + 1] = each
  end
  for _, word in ipairs(words) do
    if line == "" then
      line = lead .. word
    elseif #line + 1 + #word <= width then
      line = line .. " " .. word
    else
      lines[#lines + 1] = line
      lead = indent or ""
      line = lead .. word
    end
  end
  if line ~= "" then
    lines[#lines + 1] = line
  end
  return table.concat(lines, "\n")
end

--- Each line of `text` with its kind, as the overview above says.
function Reflow.lines(text: string): {Reflow.Line}
  local out: mut {Reflow.Line} = {}
  local in_item = false
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local kind: string
    if line:match("^%s*$") ~= nil then
      kind, in_item = "blank", false
    elseif line:sub(1, 2) == "- " then
      kind, in_item = "item", true
    elseif in_item and line:match("^  %S") ~= nil then
      kind = "more"
    elseif line:match("^%s") ~= nil then
      kind, in_item = "verbatim", false
    else
      kind, in_item = "prose", false
    end
    out[#out + 1] = { text = line, kind = kind }
  end
  return out
end

--- Reflows `text` to `width`, joining and wrapping each paragraph and list item while keeping every other line as
--- written. `text` is a help text, and `width` is the maximum columns for a line of prose.
function Reflow.text(text: string, width: integer): string
  local out: mut {string} = {}
  local words: mut {string} = {}
  local indent = ""
  local function flush()
    if #words > 0 then
      local wrapped = Reflow.wrapped(table.concat(words, " "), width, indent)
      out[#out + 1] = wrapped
      words = {}
    end
  end
  for _, line in ipairs(Reflow.lines(text)) do
    local kind = line.kind
    if kind == "prose" then
      if indent ~= "" then
        flush()
        indent = ""
      end
      words[#words + 1] = line.text
    elseif kind == "item" then
      flush()
      indent = "  "
      words[#words + 1] = line.text
    elseif kind == "more" then
      -- Without its indent, which a code span open across the break would keep as its own spaces.
      local continued = line.text:gsub("^  ", "")
      words[#words + 1] = continued
    else
      flush()
      indent = ""
      out[#out + 1] = line.text
    end
  end
  flush()
  return table.concat(out, "\n")
end

--- The lines of prose in `text` wider than `width` that hold more than
--- one word: none in a text [`Reflow.text`] laid out at that width.
--- Returns each such line as "line N: text".
function Reflow.too_wide(text: string, width: integer): {string}
  local found: mut {string} = {}
  for at, line in ipairs(Reflow.lines(text)) do
    local kind = line.kind
    if (kind == "prose" or kind == "item" or kind == "more") and #line.text > width and
        line.text:match("^%s*%S+$") == nil and line.text:match("^%- %S+$") == nil then
      found[#found + 1] = "line " .. tostring(at) .. ": " .. line.text
    end
  end
  return found
end

return Reflow
