--- The commands of the tab's terminal about what this browser keeps: `cosmic lock`, `unlock`, `erase`, `download`, `hosts` and `desktops`. The page
--- does each, as the lock and the files of the browser are its own; the words are here.

local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Json = require("cosmic.json")
local type Talk = require("cmd.cosmic.tabos.talk")

local HELP <const>: {string: string} = {
  ["lock"] = [[
usage: cosmic lock

Locks the files and keys that this tab keeps. They are in this browser, on this computer, encrypted by a key that lies beside them.
Your browser makes a passkey, which seals that key and is asked for each time the page loads. A copy of the key that somebody took
before the lock still opens the files.
Without the passkey, nobody can open them again: not you, either.

`cosmic unlock` takes the lock off.
]],
  ["unlock"] = [[
usage: cosmic unlock

Takes the lock of `cosmic lock` off. The files and keys stay, and the page opens them with no passkey.
]],
  ["erase"] = [[
usage: cosmic erase

Erases this desktop, its files and keys, after it has asked you. Other desktops in this browser stay.
A desktop that you stored stays in the store: `cosmic store off` deletes that.
]],
  ["download"] = [[
usage: cosmic download

Saves this cosmic as one file, with your files, your keys and your windows sealed in it,
as long as the files are no more than 200 MB.
It runs on a Mac and on Linux. There, `sh my-cosmic desktop` goes on where you are now.
The page shows the key that opens it once: keep it in your password manager.

Whoever has the file and the key has all of it, and so do they with a copy of the file.

This tab goes on as it is, and the two do not follow each other.
Your tailnet sees the other one as a new machine, once you join there.
]],
  ["hosts"] = [[
usage: cosmic hosts [forget]
       cosmic hosts auto [on|off]

Lists the hosts that you let programs reach. You are asked at the first connection to one, whoever started the program, and a yes is for all of them.
Auto mode asks you less: a small model of the company whose key you gave reads what you asked the agent for and the code that it runs.
It lets a host by for that step alone, refuses it, or leaves it to you. It is on until `cosmic hosts auto off`. It never answers for a host that you said no to, and apps always ask you.
`cosmic hosts forget` takes every yes back, and so does another network. What is connected stays so.
`plain` stands before a host whose connection may not be encrypted.
]],
  ["desktops"] = [[
usage: cosmic desktops

Lists the desktops that this browser keeps, each with its address. Each has its own files, keys and lock, and a tab of its own.
The address of one that this browser does not have asks for its passkey, and brings it from the store.
]],
}

--- What the page gives.
local record Asked
  --- The words after `cosmic`.
  words: {string}
  --- Whether the person typed them, and no script or agent.
  by_hand: boolean
  talk: Talk.Conversation
end

local record Keeping
  type Asked = Asked
end

--- Whether `verb` is one of these.
function Keeping.has(verb: string): boolean
  return HELP[verb] ~= nil
end

local function hosts(asked: Asked): (string) | (nil, Failure)
  local talk, what, word = asked.talk, asked.words[2], asked.words[3]
  if what == nil then
    local got, why = talk.page("hosts", {})
    if got == nil then return nil, why end
    local out: mut {string} = {}
    for i, name in ipairs(Json.array_of(got["hosts"]) or {}) do
      out[i] = (Json.string_of(name) or "") .. "\n"
    end
    return if #out == 0 then "You let no program reach a host yet.\n" else table.concat(out) end
  elseif what == "forget" and word == nil then
    local ok, why = talk:does("forget hosts")
    if ok == nil then return nil, why end
    return "No program has your yes for a host any more.\n"
  elseif what == "auto" and #asked.words <= 3 and (word == nil or word == "on" or word == "off") then
    if word == "on" and not asked.by_hand then
      return nil, Failure.new("no script turns auto mode on: type `cosmic hosts auto on` yourself")
    end
    local got, why = talk.page("auto", { say = word or "" })
    if got == nil then return nil, why end
    return if got["on"] == true then "Auto mode is on: it answers for an agent that wants to reach a host, and asks you where it is not sure.\n"
      else "Auto mode is off: you are asked for each host.\n" end
  end
  return nil, Failure.new("cosmic hosts takes no such words, and nothing was done; `cosmic help hosts` says what it does")
end

local function desktops(talk: Talk.Conversation): (string) | (nil, Failure)
  local got, why = talk.page("desktops", {})
  if got == nil then return nil, why end
  local site = Json.string_of(got["site"]) or ""
  local out: mut {string} = {}
  for i, one in ipairs(Json.array_of(got["desktops"]) or {}) do
    local row = Json.object_of(one) or {}
    local id = Json.string_of(row["id"]) or ""
    out[i] = (if id == "" then "(no id yet)  " else id .. "  " .. site .. "/#" .. id .. "  " end) .. (Json.string_of(row["about"]) or "") .. "\n"
  end
  return table.concat(out) .. "A new one: " .. site .. "/#new\n"
end

--- Does what `asked` says: what the terminal shows at the end.
function Keeping.run(asked: Asked): (string) | (nil, Failure)
  local verb, talk = asked.words[1] or "", asked.talk
  local help = HELP[verb]
  if help == nil then return nil, Failure.new("no such command of the tab") end
  if Flags.asks_help(asked.words, 2, {}) then return help end
  if verb == "hosts" then return hosts(asked) end
  if #asked.words > 1 then
    return nil, Failure.new("cosmic " .. verb .. " takes no such words, and nothing was done; `cosmic help " .. verb .. "` says what it does")
  end
  if verb == "desktops" then return desktops(talk) end
  if verb == "lock" then
    talk:say("Your browser asks twice: to make a passkey, then to use it. Ctrl-C goes on without.\n")
    local ok, why = talk:does("lock")
    if ok == nil then return nil, why end
    return "Locked. Your passkey opens the keys and files of this tab the next time you load the page.\n"
  elseif verb == "unlock" then
    local ok, why = talk:does("unlock")
    if ok == nil then return nil, why end
    return "The lock is off: the page opens the keys and files with no passkey.\n"
  elseif verb == "download" then
    talk:say("One moment: this puts your desktop in a file.\n")
    local got, why = talk.page("download", {})
    if got == nil then return nil, why end
    return if got["saved"] == true then "Saved. Where you want to go on: sh my-cosmic desktop\n" else "The file was not saved.\n" end
  end
  local sure, why = talk:ask("Erase the keys and files of this desktop? Type yes: ")
  if sure == nil then return nil, why end
  if sure ~= "yes" then return "Nothing was erased.\n" end
  -- The page loads anew.
  local ok, lost = talk:does("erase")
  if ok == nil then return nil, lost end
  return ""
end

return Keeping
