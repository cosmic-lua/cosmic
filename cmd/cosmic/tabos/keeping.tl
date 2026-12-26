--- The commands of `cosmic desktop` about what this browser keeps: `lock`, `unlock`, `list`, `erase`, `download` and `hosts`. The page does each,
--- as the lock and the files of the browser are its own; the words are here.

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Talk = require("cmd.cosmic.tabos.talk")
local type verb_spec = require("cmd.cosmic.verb_spec")

--- What the page gives.
local record Asked
  read: verb_spec.Read
  --- Whether the person typed the line, and no script or agent.
  by_hand: boolean
  talk: Talk.Conversation
end

local record Keeping
  type Asked = Asked
end

local function hosts(asked: Asked): (string) | (nil, Failure)
  local talk, what, word = asked.talk, asked.read.path[2], asked.read.line.words[1]
  if what == "forget" then
    local ok, why = talk:does("forget hosts")
    if ok == nil then return nil, why end
    return "Forgotten.\n"
  elseif what == "auto" then
    if word ~= nil and word ~= "on" and word ~= "off" then
      return Talk.refused("auto takes on or off")
    end
    if word == "on" and not asked.by_hand then
      return nil, Failure.new("hosts auto: only a person turns this on, at the prompt")
    end
    local got, why = talk.page("auto", { say = word or "" })
    if got == nil then return nil, why end
    return if got["on"] == true then "on\n" else "off\n" end
  end
  local got, why = talk.page("hosts", {})
  if got == nil then return nil, why end
  local out: mut {string} = {}
  for i, name in ipairs(Json.array_of(got["hosts"]) or {}) do
    out[i] = (Json.string_of(name) or "") .. "\n"
  end
  return table.concat(out)
end

--- The desktops of the browser: the name of each, its address and how it is, with `-` for none.
local function desktops(talk: Talk.Conversation): (string) | (nil, Failure)
  local got, why = talk.page("desktops", {})
  if got == nil then return nil, why end
  local site = Json.string_of(got["site"]) or ""
  local out: mut {string} = {}
  for i, one in ipairs(Json.array_of(got["desktops"]) or {}) do
    local row = Json.object_of(one) or {}
    local id = Json.string_of(row["id"]) or ""
    out[i] = (if id == "" then "-  -" else id .. "  " .. site .. "/#" .. id end) .. "  " .. (Json.string_of(row["about"]) or "") .. "\n"
  end
  return table.concat(out)
end

--- Does what `asked` says: its output.
function Keeping.run(asked: Asked): (string) | (nil, Failure)
  local command, talk = asked.read.path[1] or "", asked.talk
  if command == "hosts" then return hosts(asked) end
  if command == "list" then return desktops(talk) end
  if command == "lock" then
    talk:say(Talk.TWICE)
    local ok, why = talk:does("lock")
    if ok == nil then return nil, why end
    return Talk.LOCKED
  elseif command == "unlock" then
    local ok, why = talk:does("unlock")
    if ok == nil then return nil, why end
    return "Unlocked.\n"
  elseif command == "download" then
    local got, why = talk.page("download", {})
    if got == nil then return nil, why end
    if got["saved"] ~= true then return Talk.declined("the file was not saved") end
    return "Saved my-cosmic. `sh my-cosmic desktop` serves it.\n"
  end
  local sure, why = talk:sure("Erase the files and keys of this desktop?", "nothing was erased")
  if sure == nil then return nil, why end
  -- The page loads anew.
  local ok, lost = talk:does("erase")
  if ok == nil then return nil, lost end
  return ""
end

return Keeping
