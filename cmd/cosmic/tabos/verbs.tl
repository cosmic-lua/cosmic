--- The commands of a terminal that the program behind the page does itself ([`cmd.cosmic.page_only`], and `cosmic agent key`): it reads the
--- line as every cosmic does, by the help of the verb ([`cmd.cosmic.verb_spec`]), and gives the output, the complaint and the exit status that
--- a program would.

local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local String = require("cosmic.string")
local Talk = require("cmd.cosmic.tabos.talk")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")

--- What came of a command.
local record Said
  out: string
  --- The complaint on standard error, "" for none, and the same with no name of the program and the verb before it.
  err: string
  why: string
  status: integer
end

local record Verbs
  type Said = Said
end

--- How many words the commands take that take any.
local MOST <const>: {string: integer} = { ["agent key"] = 1, ["tailscale serve"] = 1, ["wireguard up"] = 1, ["desktop hosts auto"] = 1,
  ["desktop store key"] = 1, ["desktop store invite"] = 1, ["desktop feedback"] = math.maxinteger }

--- The options and commands of `verb`, or nil where none of its commands are done here.
local function described(verb: string): Flags.Command?
  if verb == "desktop" then return require("cmd.cosmic.help.desktop") end
  if verb == "tailscale" then return require("cmd.cosmic.help.tailscale") end
  if verb == "wireguard" then return require("cmd.cosmic.help.wireguard") end
  if verb == "agent" then return require("cmd.cosmic.help.agent") end
  return nil
end

--- `text` with "..." for each `part`.
local function without(text: string, part: string): string
  local from, to = text:find(part, 1, true)
  while from ~= nil and to ~= nil do
    text = text:sub(1, from - 1) .. "..." .. text:sub(to + 1)
    from, to = text:find(part, from + 3, true)
  end
  return text
end

--- `refusal` of the line `words` with nothing that may be a secret that was typed there: `-auth-key=KEY` holds a key, and what a terminal
--- shows is read by agents. The usage that ends a refusal has nothing of the line.
local function masked(told: string, words: {string}): string
  local refusal, usage = told:match("^(.*)(; usage: .-)$")
  if refusal == nil or usage == nil then refusal, usage = told, "" end
  for i = 2, #words do
    local word = words[i]!
    if String.starts_with(word, "-") then
      -- All that follows the option's name, whatever stands between.
      local name = word:match("^%-+[%w-]*") or ""
      local value = word:sub(#name + 1):gsub("^%p", "")
      if value ~= "" then
        refusal = without(refusal, word:sub(#name + 1))
        if #value >= 6 then refusal = without(refusal, value) end
      end
    end
    if #word >= 16 and not String.starts_with(word, "--") then
      refusal = without(refusal, word)
    end
    if #word >= 6 and word:find("%d") ~= nil then refusal = without(refusal, word) end
  end
  return refusal .. usage
end

--- Why a line with more than `most` words after `path` is refused.
local function superfluous(read: verb_spec.Read, path: {string}, most: integer): (string) | (nil, Failure)
  if #path < #read.path then
    return Talk.refused("no such command: " .. bare.shown(read.line.words[1]!))
  end
  if most == 0 then return Talk.refused(path[#path]! .. " takes no words") end
  return Talk.refused(path[#path]! .. " takes one word")
end

--- Runs the line `words`, the verb first, by `does`, which gives the output or why there is none.
function Verbs.run(words: {string}, does: function(read: verb_spec.Read): (string) | (nil, Failure)): Said
  local verb = words[1] or ""
  local command = described(verb)
  local err = ""
  local function keeps(line: string) err = line .. "\n" end
  local says = bare.complainer(verb, keeps)
  local function complain(text: string)
    -- A library named as the verb begins its own words with that name.
    local named = verb .. ": "
    says(if String.starts_with(text, named) then text:sub(#named + 1) else text end)
  end
  if command == nil then
    keeps("cosmic: no such verb: " .. bare.shown(verb))
    return { out = "", err = err, why = "no such verb", status = bare.refused }
  end
  local refusal, read, help = verb_spec.read(verb, command, words)
  if refusal ~= "" then
    refusal = masked(refusal, words)
    keeps("cosmic: " .. bare.escape(refusal, { strict_utf8 = true, keep_tab_newline = true }))
    return { out = "", err = err, why = refusal, status = bare.refused }
  end
  if read == nil then return { out = help .. "\n", err = "", why = "", status = bare.ok } end
  -- The commands that the line names: one typed by no word is not named.
  local path: mut {string} = {}
  local at: Flags.Command? = command
  for _, word in ipairs(read.path) do
    if at ~= nil then at = (at.subcommands or {})[word] end
    if at == nil or at.typed ~= "" then path[#path + 1] = word end
  end
  local refuse = Flags.refuser(command, "cosmic " .. verb, complain)
  local most = MOST[verb .. " " .. table.concat(path, " ")] or 0
  local got, why: string?, Failure? = nil, nil
  if #read.line.words > most then
    got, why = superfluous(read, path, most)
  else
    got, why = does(read)
  end
  if got ~= nil then return { out = got, err = "", why = "", status = bare.ok } end
  local failure = why!
  local why_not = failure.message
  local status = if failure.kind == "other" and failure.code ~= nil then failure.code else bare.undone end
  if status == bare.refused then
    why_not = masked(why_not, words)
    refuse(why_not, table.unpack(path))
  else
    complain(why_not)
  end
  return { out = "", err = err, why = why_not, status = status }
end

return Verbs
