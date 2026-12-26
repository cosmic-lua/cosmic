--- `cosmic desktop store`, which keeps the desktop, sealed, for the person's other devices ([`cmd.cosmic.tabos.store`]). It does the line and
--- says its words. What only the page can do, to ask for a passkey or for words, it has the page do ([`cmd.cosmic.tabos.talk`]).

local Carry = require("cmd.cosmic.tabos.carry")
local Failure = require("cosmic.failure")
local Feedback = require("cmd.cosmic.tabos.feedback")
local Stored = require("cmd.cosmic.tabos.store")
local Talk = require("cmd.cosmic.tabos.talk")
local type verb_spec = require("cmd.cosmic.verb_spec")

--- What the page gives.
local record Asked
  read: verb_spec.Read
  talk: Talk.Conversation
  --- The person's time of day, as the end of a folder's name.
  stamp: string
  --- The invite code that a link brought, where one did.
  written?: string
end

local record StoreCommand
  type Asked = Asked
end

--- Where the page is that a link opens.
local ADDRESS <const> = "https://use.cosmic.as"

--- How a question is asked that takes the person's own yes.
local BY_HAND <const>: Talk.Asking = { by_hand = true }
local UNDELETED <const> = "store: nothing was deleted"

--- What came of an invite.
local function came_of(one: Stored.Invite): string
  local since, size = one.since, one.size
  if since ~= nil and size ~= nil then
    return (if size < 100000 then "under 0.1 MB" else ("%.1f MB"):format(size / 1e6) end) .. ", saved " .. Stored.long(since) .. " ago"
  end
  if one.used then return "used, and nothing is stored" end
  return if one.left < 0 then "not used in time" else "not used yet, ends in " .. Stored.long(one.left) end
end

--- `cosmic desktop store invites`: a line for each.
local function invites(store: Stored.Store): (string) | (nil, Failure)
  local all, why = Stored.invites(store)
  if all == nil then return nil, why end
  local wide = 0
  for _, one in ipairs(all) do
    wide = math.max(wide, #one.name)
  end
  local out: mut {string} = {}
  for i, one in ipairs(all) do
    out[i] = one.name .. (" "):rep(wide - #one.name + 2) .. came_of(one) .. "\n"
  end
  return table.concat(out)
end

--- `cosmic desktop store invite`: the link on a line of its own.
local function invite(store: Stored.Store, asked: Asked): (string) | (nil, Failure)
  local name, talk = asked.read.line.words[1], asked.talk
  if name == nil or not Stored.may_name(name) then
    return Talk.refused("invite takes a name of a to z, 0 to 9 and -, 40 at most")
  end
  if asked.read.line.set["--drop"] ~= true then
    local link, why = Stored.invite(store, name)
    if link == nil then return nil, why end
    if link.replaced then
      talk:warn("desktop", "store: the last link for " .. name .. " no longer works")
    end
    return ADDRESS .. "/#invite=" .. link.code .. "\n"
  end
  local one, unknown = Stored.invited(store, name)
  if one == nil then return nil, unknown end
  if one.used then
    local sure, over = talk:sure("Delete the desktop that " .. name .. " stored (" .. came_of(one) .. ")?", UNDELETED, BY_HAND)
    if sure == nil then return nil, over end
  end
  local ok, why = Stored.drop(store, name)
  if ok == nil then return nil, why end
  return "Removed " .. name .. ".\n"
end

--- How the desktop stands to the store, in rows. `trouble` and `split` are as in [`StoreCommand.run`].
local function stands(store: Stored.Store, talk: Talk.Conversation, trouble: string, split: boolean): (string) | (nil, Failure)
  local id, unnamed = Carry.id(store.keys)
  if id == nil then return nil, unnamed end
  local rows: mut {{string}} = { { "desktop", id } }
  local function row(name: string, value: string) rows[#rows + 1] = { name, value } end
  if not store:on() then
    row("store", if store.keys:kept("store.key") ~= "" then "incomplete: `cosmic desktop store on` goes on, `cosmic desktop store off` deletes it" else "off" end)
  else
    row("store", "on")
    local last = store:known("store.last")
    if last.at > 0 then
      local at, why = talk:time(last.at)
      if at == nil then return nil, why end
      row("saved", at)
    else
      row("saved", "never")
    end
    -- The state is told without it, too.
    local mark, _ = Carry.mark(store.keys, store.files)
    local same = mark ~= nil and mark == last.mark
    row("changes", if split then "not saved: another device saved since; load the page again to choose which one goes on"
      elseif same then "none"
      elseif trouble ~= "" then "not saved: " .. trouble
      else "not saved yet" end)
    local title = store.keys:kept("store.title")
    if store.keys:kept("store.due") ~= "" then
      row("passkey", (if title ~= "" then title .. "; " else "" end) .. "the one that locks this desktop does not open the stored one yet: `cosmic desktop store on`")
    elseif title ~= "" then
      row("passkey", title)
    else
      row("passkey", "one with no name: `cosmic desktop unlock`, then `cosmic desktop lock`, makes one with a name")
    end
  end
  local out: mut {string} = {}
  for i, one in ipairs(rows) do
    out[i] = ("%-10s %s\n"):format(one[1]!, one[2]!)
  end
  return table.concat(out)
end

--- `cosmic desktop store on`, with the invite code that a link `brought`, or "".
local function begin(store: Stored.Store, talk: Talk.Conversation, brought: string): (string) | (nil, Failure)
  if store:on() then
    if store.keys:kept("store.due") == "" then
      return nil, Failure.new("store: this desktop is stored already")
    end
    local passkey, over = talk:passkey("own")
    if passkey == nil then return nil, over end
    local ok, why = Stored.door(store, passkey.secret)
    if ok == nil then return nil, why end
    ok, why = Stored.called(store, passkey.title)
    if ok == nil then return nil, why end
    return "The passkey opens the stored desktop.\n"
  end
  local code = brought
  if code == "" then
    local granted, unasked = Feedback.granted(store)
    if granted == nil then return nil, unasked end
    code = granted
  end
  if code == "" then
    local typed, over = talk:ask("Invite code: ", { hidden = true })
    if typed == nil then return nil, over end
    if typed == "" then
      return Talk.declined("store: nothing was stored; `cosmic desktop store ask` asks for an invite")
    end
    code = typed
  end
  local ok, why = Stored.prepare(store, code)
  if ok == nil then return nil, why end
  local lock, over = talk:lock()
  if lock == nil then return nil, over end
  if not lock.locked then
    talk:say("This makes a passkey, which locks this desktop too. A lost passkey means lost files.\n")
  end
  local passkey, over2 = talk:passkey("own")
  if passkey == nil then return nil, over2 end
  ok, why = Stored.begin(store, code, passkey.secret)
  if ok == nil then return nil, why end
  ok, why = Stored.called(store, passkey.title)
  if ok == nil then return nil, why end
  local id, unnamed = Carry.id(store.keys)
  if id == nil then return nil, unnamed end
  return "Stored. The passkey opens it on another device at " .. ADDRESS .. "/#" .. id .. "\n"
end

--- `cosmic desktop store open --here`.
local function open(store: Stored.Store, asked: Asked): (string) | (nil, Failure)
  local talk = asked.talk
  if store:on() then
    return nil, Failure.new("store: this desktop is stored already, and follows the other devices")
  end
  -- Another desktop comes with nothing at work beside it.
  local ok, why = talk:does("idle")
  if ok == nil then return nil, why end
  local passkey, over = talk:passkey("any")
  if passkey == nil then return nil, over end
  local there, none = Stored.find(store, passkey.secret)
  if there == nil then return nil, none end
  local at, over2 = talk:time(there.at)
  if at == nil then return nil, over2 end
  local sure, over3 = talk:sure("Open the desktop saved at " .. at .. " in the place of this one? Files that only this one has are kept in a folder.",
    "store: nothing was changed", BY_HAND)
  if sure == nil then return nil, over3 end
  -- From here it is not cut off half way.
  ok, why = talk:does("replace")
  if ok == nil then return nil, why end
  local lock, over4 = talk:lock()
  if lock == nil then return nil, over4 end
  if not lock.locked then
    ok, why = talk:does("seal")
    if ok == nil then return nil, why end
  end
  local kept, why2 = Stored.open(store, passkey.secret, "before-" .. asked.stamp)
  if kept == nil then return nil, why2 end
  -- The page loads anew whatever comes of this: the other desktop is here.
  local _, _ = Stored.called(store, passkey.title)
  ok, why = talk:does("reload")
  if ok == nil then return nil, why end
  return ""
end

local function off(store: Stored.Store, talk: Talk.Conversation): (string) | (nil, Failure)
  if not store:on() and store.keys:kept("store.key") == "" then
    return nil, Failure.new("store: this desktop is not stored")
  end
  local sure, over = talk:sure("Delete the stored desktop, for every device?", UNDELETED, BY_HAND)
  if sure == nil then return nil, over end
  local ok, why = Stored.finish(store)
  if ok == nil then return nil, why end
  return "Deleted.\n"
end

--- Does what `asked` says: its output. `trouble` is why the last save did not work, "" where it did, and `split` whether another device saved
--- apart.
function StoreCommand.run(store: Stored.Store, asked: Asked, trouble: string, split: boolean): (string) | (nil, Failure)
  local command = asked.read.path[2]
  if command == "ask" then return Feedback.ask(store, asked.talk) end
  if command == "on" then return begin(store, asked.talk, asked.written or "") end
  if command == "off" then return off(store, asked.talk) end
  if command == "invite" then return invite(store, asked) end
  if command == "invites" then return invites(store) end
  if command == "open" then
    if asked.read.line.set["--here"] == true then return open(store, asked) end
    return "Open " .. ADDRESS .. "/#open in another tab. The passkey opens the desktop there, and this one stays.\n"
  elseif command == "save" then
    if not store:on() then return nil, Failure.new("store: this desktop is not stored") end
    local saved, why = Stored.save(store, true)
    if saved == nil then return nil, why end
    if not saved.saved then
      return nil, Failure.new("store: another device saved since; load the page again to choose which one goes on")
    end
    return "Saved.\n"
  end
  return stands(store, asked.talk, trouble, split)
end

return StoreCommand
