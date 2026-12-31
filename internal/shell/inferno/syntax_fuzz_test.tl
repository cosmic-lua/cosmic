--- Fuzz properties for the reader of Inferno's shell: any bytes give a tree or a reason, and the text of a tree gives the
--- same tree. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Inferno = require("internal.shell.inferno.syntax")

local PARTS <const> = {
  "a", "b1", "echo", "x:", " ", "\n", ";", "&", "&&", "|", "||", "|[2]", "|[2=0]", "(", ")", "{", "}", "{a b}", "(a b)", "'", "'a b'",
  "''", "\"", "`", "$", "$#", "$\"", "$x", "$*", "${hd $x}", "^", "=", ":=", "x=", "<", ">", ">>", "<>", ">[2]", ">[2=1]", "[", "]",
  "*", "?", "[~a]", "~", "#", "\\", "\0", "\t", "-", ".md", "/",
}

local function text(src: Fuzz.Source): string
  local out: mut {string} = {}
  while Fuzz.more(src, #out, 30) do
    local part = if src:int(0, 15) == 0 then Fuzz.bytes(src, 3) else Fuzz.pick(src, PARTS) end
    out[#out + 1] = part
    if src:int(0, 2) == 0 then out[#out + 1] = " " end
  end
  return table.concat(out)
end

--- `node` with all that is in it, to compare two.
local function whole(node?: Inferno.Node): string
  if node == nil then return "nil" end
  if node.kind == "word" then
    return string.format("%q", node.text)
  elseif node.kind == "joined" then
    return "(^ " .. whole(node.left) .. " " .. whole(node.right) .. ")"
  elseif node.kind == "block" then
    return "(block " .. whole(node.body) .. ")"
  elseif node.kind == "given" then
    return "(" .. node.op .. " " .. whole(node.of) .. ")"
  elseif node.kind == "redirect" then
    return "(" .. node.op .. tostring(node.fd) .. " " .. whole(node.target) .. ")"
  elseif node.kind == "copy" then
    return "(" .. node.op .. tostring(node.fd) .. "=" .. tostring(node.from) .. ")"
  elseif node.kind == "assign" then
    return "(= " .. tostring(node.own) .. whole(node.name) .. " " .. whole(node.value) .. ")"
  elseif node.kind == "pipe" then
    return "(| " .. tostring(node.writes) .. " " .. tostring(node.reads) .. whole(node.left) .. " " .. whole(node.right) .. ")"
  elseif node.kind == "beside" then
    return "(& " .. whole(node.body) .. ")"
  end
  local parts: mut {string} = {}
  for i, part in ipairs(node.parts) do
    parts[i] = whole(part)
  end
  return "(" .. node.kind .. " " .. table.concat(parts, " ") .. ")"
end

local function fuzz_the_text_of_a_tree_of_inferno_gives_the_tree(): Fuzz.Target
  return Fuzz.target({
    name = "inferno",
    gen = text,
    requires = { "read", "refused" },
    check = function(input: string): boolean, string
      local read = Inferno.read(input)
      Fuzz.label(if read.why == nil then "read" else "refused" end)
      if read.why ~= nil then return true, "" end
      if read.next > #input + 1 then return false, "the next line begins after the end" end
      local again_text = Inferno.text(read.tree)
      local again = Inferno.read(again_text)
      if again.why ~= nil then
        return false, "its text `" .. again_text .. "` is refused: " .. again.why
      end
      if whole(again.tree) ~= whole(read.tree) then
        return false, "its text `" .. again_text .. "` gives another tree: " .. whole(again.tree) .. ", not " .. whole(read.tree)
      end
      return true, ""
    end,
  })
end
