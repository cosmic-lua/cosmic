--- Finds the indented code blocks of a Teal source's doc comments, and makes of each a chunk whose places are the source's
--- own, for [`internal.build.example_checks`] to compile. It compiles nothing.
local String = require("cosmic.string")

local record comment_blocks
  --- One indented block of a doc comment.
  record Block
    --- The line of the source it starts at, counted from 1.
    line: integer
    --- Its lines, each with spaces in place of what stood before the code, so that a column is one of the source.
    source: string
  end
end

--- What stands of `line` after its `---`, spaces in place of all before, or nil where it is no line of a doc comment.
local function commented(line: string): string?
  local before, after = line:match("^(%s*%-%-%-)(.*)$")
  if before == nil or after == nil or after:sub(1, 1) == "-" then return nil end
  return (" "):rep(#before) .. after
end

--- The indented blocks of the doc comments of `text`, in order. A block starts after a blank comment line, or with its
--- comment, and is each line indented by four spaces or more past the comment's own one, with the blank lines between them.
function comment_blocks.blocks(text: string): {comment_blocks.Block}
  local out: mut {comment_blocks.Block} = {}
  local open: mut {string} = {}
  -- How many of `open` stand before its trailing blank lines.
  local full = 0
  local first = 0
  local after_blank = true
  local function close()
    if full > 0 then
      out[#out + 1] = { line = first, source = table.concat(open, "\n", 1, full) }
    end
    open = {}
    full = 0
  end
  local at = 0
  for line in String.lines(text) do
    at = at + 1
    local shown = commented(line)
    if shown == nil then
      close()
      after_blank = true
    elseif shown:find("%S") == nil then
      if full > 0 then open[#open + 1] = "" end
      after_blank = true
    else
      local dashes = assert(line:find("---", 1, true)) + 2
      local code = line:sub(dashes + 1, dashes + 5) == "     "
      if code and (full > 0 or after_blank) then
        if full == 0 then first = at end
        open[#open + 1] = shown
        full = #open
      else
        close()
      end
      after_blank = false
    end
  end
  close()
  return out
end

--- Whether a block that does not parse is still meant as Teal, and not as a table, a command or a reply: a line of it
--- starts with `local`.
function comment_blocks.meant(block: comment_blocks.Block): boolean
  return ("\n" .. block.source):find("\n%s*local%s") ~= nil
end

--- The name a module's source returns at its end, which its readers bind it to, or nil.
function comment_blocks.returned(text: string): string?
  return text:match("\nreturn ([%a_][%w_]*)%s*$")
end

--- The `cosmic` modules that the top of `text` requires, by the name each is bound to. A lowercase name is left out: a
--- block writes `node` for a value of its own.
function comment_blocks.required(text: string): {string: string}
  local out: mut {string: string} = {}
  for name, module in ("\n" .. text):gmatch("\nlocal (%u[%w_]*) = require%(\"(cosmic[%w_.]*)\"%)") do
    out[name] = module
  end
  return out
end

--- The `require` lines a block leaves out, on one line: for each name it reads and does not declare, the module that
--- `names` gives.
function comment_blocks.implied(block: comment_blocks.Block, names: {string: string}): string
  local found: mut {string} = {}
  local seen: mut {string: boolean} = {}
  -- A name after a `.` or a `:` is a member.
  for before, name in (" " .. block.source):gmatch("([^%w_])([%a_][%w_]*)") do
    local module = names[name]
    if module ~= nil and before ~= "." and before ~= ":" and seen[name] ~= true then
      seen[name] = true
      if block.source:find("local " .. name .. "%f[^%w_]") == nil and
          block.source:find("local type " .. name .. "%f[^%w_]") == nil and
          block.source:find("record " .. name .. "%f[^%w_]") == nil then
        found[#found + 1] = "local " .. name .. ' = require("' .. module .. '")'
      end
    end
  end
  table.sort(found)
  return table.concat(found, " ")
end

--- `block` as a chunk alone, with `implied` on the line before it: each line and column of the block is the source's.
function comment_blocks.chunk(block: comment_blocks.Block, implied: string): string
  return ("\n"):rep(block.line - 2) .. (if block.line > 1 then implied .. "\n" else "" end) .. block.source .. "\n"
end

return comment_blocks
