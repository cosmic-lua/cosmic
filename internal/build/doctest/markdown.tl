--- Fenced code blocks out of a markdown doc, in document order. This
--- is the whole of what [`internal.build.doctest`] reads from the markdown itself;
--- everything the grammar in doc/writing.md means by a block's tag
--- (`teal`, `lua`, `sh`, `output`, `text`, and the `continue`/`file=`/
--- `skip=` modifiers on `teal`/`lua`) is decided here, once, so
--- [`internal.build.doctest.generate`] never re-parses a tag string.
---
--- Prose outside a fence is not read at all: a line only matters here
--- once it opens or closes a fence, or is a whole line
--- `<!-- policy: <fields> -->`, what the doc's examples are held to and
--- read beyond their default inputs ([`cosmic.test`]'s `policy`), which
--- renders as nothing and comes back as a block of its own, `policy`,
--- holding `<fields>`. A `<!-- needs: ... -->` or `<!-- inputs: ... -->`
--- line is refused.
---
--- A fence opens with a backtick or tilde run of at least three. It
--- closes with the same marker in a run at least as long as the opener.

local String = require("cosmic.string")

local record Modifiers
  mut continue: boolean
  mut file: string?
  mut skip: string?
end

local record Block
  --- `"text"`, `"output"`, `"teal"`, `"lua"`, `"sh"`, or `"policy"`.
  lang: string
  modifiers: Modifiers
  --- The block's body, its lines joined by `"\n"`, with neither fence
  --- line included and no trailing newline of its own.
  content: string
  --- The 1-based source line of the opening fence, for error messages.
  mut line: integer
end

local record markdown
  type Modifiers = Modifiers
  type Block = Block
end

local valid_langs: {string:boolean} = {
  text = true,
  output = true,
  teal = true,
  lua = true,
  sh = true,
}

local record Tag
  lang: string
  modifiers: Modifiers
end

--- The trimmed info string after an opening fence (e.g. `teal
--- file=main.tl`) into its language and modifiers, or a reason it is
--- not a tag this grammar knows.
--- @return Tag | nil the language and its modifiers, bundled: a
---   fallible return admits at most two slots, and there is no single
---   value here to carry the other in
--- @return string why `info` was refused
local function parse_tag(info: string): Tag?, string
  local words: mut {string} = {}
  for word in info:gmatch("%S+") do
    words[#words + 1] = word
  end
  local lang = words[1] or ""
  if valid_langs[lang] ~= true then
    return nil, "unknown fenced block tag '" .. lang .. "'"
  end
  if (lang == "text" or lang == "output" or lang == "sh") and #words > 1 then
    return nil, "a " .. lang .. " block takes no modifiers"
  end
  local modifiers: Modifiers = { continue = false, file = nil, skip = nil }
  for i = 2, #words do
    local word = assert(words[i], "i is within the words")
    if word == "continue" then
      modifiers.continue = true
    elseif word:sub(1, 5) == "file=" then
      modifiers.file = word:sub(6)
    elseif word:sub(1, 5) == "skip=" then
      modifiers.skip = word:sub(6)
    else
      return nil, "unknown modifier '" .. word .. "' on a " .. lang .. " block"
    end
  end
  local combos = 0
  if modifiers.continue then combos = combos + 1 end
  if modifiers.file ~= nil then combos = combos + 1 end
  if modifiers.skip ~= nil then combos = combos + 1 end
  if combos > 1 then
    return nil, "'continue', 'file=', and 'skip=' cannot combine on one block"
  end
  return { lang = lang, modifiers = modifiers }, ""
end

local record Fence
  marker: string
  length: integer
  info: string
end

--- The column-0 fence opening `line`, including its marker, run length,
--- and info string, or nil when the line is not an opener.
local function open_fence(line: string): Fence?
  local run, info = line:match("^(```+)(.*)$")
  if run == nil then
    run, info = line:match("^(~~~+)(.*)$")
  end
  if run == nil or info == nil then
    return nil
  end
  return { marker = run:sub(1, 1), length = #run, info = info }
end

--- Whether `line` closes `fence`: only whitespace may surround a same-marker
--- run at least as long as the opening run.
local function closes_fence(line: string, fence: Fence): boolean
  local run: string?
  if fence.marker == "`" then
    run = line:match("^%s*(```+)%s*$")
  else
    run = line:match("^%s*(~~~+)%s*$")
  end
  return run ~= nil and #run >= fence.length
end

--- Whether `line`, already ruled out as a column-0 fence opener, still
--- looks like one that was meant to be: an indented run of three or
--- more backticks or tildes. CommonMark allows a fence indented up to
--- three spaces; this grammar does not. Treating such a line as prose
--- would leave the author's example silently never compiled or run, so
--- it is refused loudly instead.
local function looks_like_an_indented_fence(line: string): boolean
  local indented = line:match("^%s+(.*)$")
  if indented == nil then
    return false
  end
  return indented:match("^```") ~= nil or indented:match("^~~~") ~= nil
end

--- Every fenced code block in `source`, in document order.
--- @return {Block} | nil nil when a fence never closes, a tag is not
---   one this grammar knows, or a line looks like an indented fence
---   this grammar does not support
--- @return string why, naming the source line
function markdown.parse_blocks(source: string): {Block}?, string
  local lines: mut {string} = {}
  for line in String.lines(source) do
    lines[#lines + 1] = line
  end
  local blocks: mut {Block} = {}
  local i = 1
  while i <= #lines do
    local line = assert(lines[i], "i is within the lines")
    local fence = open_fence(line)
    local declared = if fence == nil then
      line:match("^<!%-%-%s*policy:%s*(.-)%s*%-%->%s*$") else nil end
    if fence == nil and (line:match("^<!%-%-%s*inputs:") ~= nil or
        line:match("^<!%-%-%s*needs:") ~= nil) then
      return nil, "line " .. tostring(i) .. ": a doc declares what its examples read with " ..
        "<!-- policy: ... --> now"
    elseif declared ~= nil then
      blocks[#blocks + 1] = {
        lang = "policy",
        modifiers = { continue = false, file = nil, skip = nil },
        content = declared,
        line = i,
      }
      i = i + 1
    elseif fence == nil then
      if looks_like_an_indented_fence(line) then
        return nil, "line " .. tostring(i) .. ": this line looks like a fenced code " ..
          "block opener but is indented; indented fences are not " ..
          "supported here -- start it at column 1"
      end
      i = i + 1
    else
      local open_line = i
      local content_lines: mut {string} = {}
      local j = i + 1
      local closed = false
      while j <= #lines do
        local inner = assert(lines[j], "j is within the lines")
        if closes_fence(inner, fence) then
          closed = true
          break
        end
        content_lines[#content_lines + 1] = inner
        j = j + 1
      end
      if not closed then
        return nil, "line " .. tostring(open_line) .. ": a fenced code block never closes"
      end
      local trimmed = String.trim(fence.info)
      local tag, tag_trouble = parse_tag(trimmed)
      if tag == nil then
        return nil, "line " .. tostring(open_line) .. ": " .. tag_trouble
      end
      blocks[#blocks + 1] = {
        lang = tag.lang,
        modifiers = tag.modifiers,
        content = table.concat(content_lines, "\n"),
        line = open_line,
      }
      i = j + 1
    end
  end
  return blocks, ""
end

return markdown
