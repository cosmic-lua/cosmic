--- Finds indented code blocks in a Teal source's doc comments and turns each into a chunk with the same line and
--- column positions as the source, for [`internal.build.example_checks`] to compile. It compiles nothing.
local String = require("cosmic.string")

local record comment_blocks
  --- One indented block of a doc comment.
  record Block
    --- The line of the source it starts at, counted from 1.
    line: integer
    --- Its lines, with spaces replacing everything before the code so each column matches the source.
    source: string
  end
end

--- Returns `line` with its leading whitespace and `---` replaced by spaces, or nil if `line` is not a doc comment
--- line.
local function commented(line: string): string?
  local before, after = line:match("^(%s*%-%-%-)(.*)$")
  if before == nil or after == nil or after:sub(1, 1) == "-" then return nil end
  return (" "):rep(#before) .. after
end

--- Returns the indented blocks of the doc comments in `text`, in order. A block starts at the beginning of a comment
--- or after a blank comment line. It includes consecutive lines indented by four or more spaces past the comment's
--- own space, along with any blank lines between them.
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

--- Returns true if `block` has a line starting with `local`, which marks an unparseable block as meant to be Teal
--- rather than a table, a command or a reply.
function comment_blocks.meant(block: comment_blocks.Block): boolean
  return ("\n" .. block.source):find("\n%s*local%s") ~= nil
end

--- Returns the name returned at the end of `text` (which readers bind the module to), or nil.
function comment_blocks.returned(text: string): string?
  return text:match("\nreturn ([%a_][%w_]*)%s*$")
end

--- Returns the `cosmic` modules required at the top of `text`, keyed by the name each is bound to. Lowercase names
--- are left out, because a block writes `node` for a value of its own.
function comment_blocks.required(text: string): {string: string}
  local out: mut {string: string} = {}
  for name, module in ("\n" .. text):gmatch("\nlocal (%u[%w_]*) = require%(\"(cosmic[%w_.]*)\"%)") do
    out[name] = module
  end
  return out
end

--- Returns, on one line, the `require` statements that `block` omits: for each name `block` reads without declaring,
--- the module given in `names`.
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

--- Returns `block` as a standalone chunk with `implied` on the line before it, preserving each line and column of the
--- source.
function comment_blocks.chunk(block: comment_blocks.Block, implied: string): string
  return ("\n"):rep(block.line - 2) .. (if block.line > 1 then implied .. "\n" else "" end) .. block.source .. "\n"
end

return comment_blocks
