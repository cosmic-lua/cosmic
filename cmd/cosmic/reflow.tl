--- Lays the prose of `cosmic help` out again at one width, so a text
--- edited by hand never prints with a line that runs past the width or
--- stops short of it. A verb's text (its module's overview) keeps the
--- line breaks it was written with; this joins each paragraph and each
--- list item and breaks them again at their spaces.
---
--- Three kinds of line:
---
--- - Prose, a line that starts in the first column, joins the prose
---   lines next to it into one paragraph.
--- - A list item starts with `- `; the lines after it indented by two
---   spaces continue it, and wrap under its first word.
--- - Any other indented line, a command or an example, prints as it is.
---
--- A blank line ends a paragraph or an item. A word wider than the width
--- keeps a line of its own: no line breaks inside a word.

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

--- `text`'s words broken into lines of at most `width` characters at
--- its spaces, inside a `code` span only where the span is longer than
--- that (a longer word keeps its own line), with no line ending. A span
--- that is not broken keeps its spaces.
--- @param text the words, split at any run of white space outside a span
--- @param width the columns a line may reach
--- @param indent what starts each line after the first, counted in its width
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

--- `text` laid out again at `width`: each paragraph and list item
--- joined and wrapped, every other line as it was.
--- @param text a help text, its lines broken where its author chose
--- @param width the columns a line of prose may reach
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
--- @return each such line as "line N: text"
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
