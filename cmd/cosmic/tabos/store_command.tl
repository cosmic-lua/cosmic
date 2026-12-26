--- `cosmic store`, which keeps the desktop, sealed, for the person's other devices ([`cmd.cosmic.tabos.store`]). It reads the words and
--- says its own. What only the page can do, to ask for a passkey or for words, it has the page do ([`cmd.cosmic.tabos.talk`]).

local Carry = require("cmd.cosmic.tabos.carry")
local Failure = require("cosmic.failure")
local Feedback = require("cmd.cosmic.tabos.feedback")
local Flags = require("cosmic.flags")
local Stored = require("cmd.cosmic.tabos.store")
local type Talk = require("cmd.cosmic.tabos.talk")

--- What the page gives.
local record Asked
  --- The words after `cosmic store`.
  words: {string}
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

local USAGE <const> = [=[usage: cosmic store [ask | on | save | open | off | invites | invite NAME [--drop]]

Keeps your desktop at cosmic's own server, sealed on this device: the server cannot open it. Your passkey opens it on your
other devices. On its own, it says how the store stands, and which passkey opens it.

  ask   asks the owner for an invite, with some words that only the owner can read. This desktop tells you once you are invited.
  on    begins. It takes an invite code, as there is little room yet. A link that you were sent does the same.
  save  saves now. While the desktop is open, it saves by itself about once a minute, where something changed.
  open  on another device: says how to open your desktop there, beside those that are there already. With --here, it takes the
        place of this one, and the files that only this one has are kept in a folder.
  off   deletes the stored desktop. What each device has stays there.

For the owner of the server:

  invite NAME         makes a link that lets one person store a desktop. It works for 7 days, and once. NAME is for you alone.
                      Again, it makes another link in the place of one that was not used.
  invite NAME --drop  ends that invite, and deletes the desktop that it stored.
  invites             says what came of each.

It takes your files, your keys and your windows. The keys of a tailnet's machine stay on their device.
Where two devices changed apart, you say which one goes on, and the files that changed on the other are kept in a folder. Where
both have a key for the same service, that of the one that goes on is used, and `cosmic key NAME --other` uses the other.
The passkey locks the desktop on this device too, as `cosmic lock` does. If you lose it, nobody can open your desktop, there
or here: not you, either.
]=]

--- How a question is asked that takes the person's own yes.
local BY_HAND <const>: Talk.Asking = { by_hand = true }

--- What came of an invite.
local function came_of(one: Stored.Invite): string
  local since, size = one.since, one.size
  if since ~= nil and size ~= nil then
    return (if size < 100000 then "under 0.1 MB" else ("%.1f MB"):format(size / 1e6) end) .. ", saved " .. Stored.long(since) .. " ago"
  end
  if one.used then return "used, and nothing is stored" end
  return if one.left < 0 then "not used in time" else "not used yet, ends in " .. Stored.long(one.left) end
end

--- `cosmic store invite` and `cosmic store invites`.
local function invites(store: Stored.Store, asked: Asked): (string) | (nil, Failure)
  local name: string? = nil
  local drop = false
  for i = 2, #asked.words do
    local word = asked.words[i]!
    if word == "--drop" and not drop then
      drop = true
    elseif name == nil then
      name = word
    else
      return nil, Failure.new("cosmic store invite takes one name")
    end
  end
  if asked.words[1] == "invites" then
    if #asked.words > 1 then return nil, Failure.new("cosmic store invites takes nothing more") end
    local all, why = Stored.invites(store)
    if all == nil then return nil, why end
    if #all == 0 then
      return "Nobody is invited. `cosmic store invite NAME` makes a link for one person.\n"
    end
    local wide, size = 0, 0
    for _, one in ipairs(all) do
      wide, size = math.max(wide, #one.name), size + (one.size or 0)
    end
    local out: mut {string} = {}
    for i, one in ipairs(all) do
      out[i] = one.name .. (" "):rep(wide - #one.name + 2) .. came_of(one) .. "\n"
    end
    return table.concat(out) .. ("%d in all, %.1f MB\n"):format(#all, size / 1e6)
  end
  if name == nil or not Stored.may_name(name) then
    return nil, Failure.new("cosmic store invite takes a name of a to z, 0 to 9 and -, 40 at most: cosmic store invite sam")
  end
  if not drop then
    local link, why = Stored.invite(store, name)
    if link == nil then return nil, why end
    return "Send this link to one person. It works for 7 days, and once:\n" .. ADDRESS .. "/#invite=" .. link.code .. "\n" ..
      (if link.replaced then "The link that you made for " .. name .. " before does not work any more.\n" else "" end)
  end
  local one, unknown = Stored.invited(store, name)
  if one == nil then return nil, unknown end
  if one.used then
    asked.talk:say(name .. ": " .. came_of(one) .. ". This deletes what is stored. The devices of that person keep what they have.\n")
    local typed, over = asked.talk:ask("Delete it? Type yes: ", BY_HAND)
    if typed == nil then return nil, over end
    if typed ~= "yes" then return "Nothing was deleted.\n" end
  end
  local ok, why = Stored.drop(store, name)
  if ok == nil then return nil, why end
  return "The invite of " .. name .. " is gone.\n"
end

--- How the desktop stands to the store. `trouble` and `split` are as in [`StoreCommand.run`].
local function stands(store: Stored.Store, talk: Talk.Conversation, trouble: string, split: boolean): (string) | (nil, Failure)
  local on = store:on()
  if not on and store.keys:kept("store.key") ~= "" then
    return "The store has a part of this desktop, which no other device can open: `cosmic store on` goes on, and `cosmic store off` deletes it.\n"
  end
  local id, unnamed = Carry.id(store.keys)
  if id == nil then return nil, unnamed end
  if not on then
    return "This desktop, " .. id .. ", is on this device alone. `cosmic store on` keeps it for your other devices too, with an invite, for which `cosmic store ask` asks; and `cosmic store open` says how to open a stored one here.\n"
  end
  local last = store:known("store.last")
  local saved = "It is still to be saved from here"
  if last.at > 0 then
    local at, why = talk:time(last.at)
    if at == nil then return nil, why end
    saved = "The last save here was at " .. at
  end
  -- The state is told without it, too.
  local mark, _ = Carry.mark(store.keys, store.files)
  local same = mark ~= nil and mark == last.mark
  local title = store.keys:kept("store.title")
  local text = "Stored as desktop " .. id .. ", sealed by your passkey" .. (if title ~= "" then " \"" .. title .. "\"" else "" end) .. ". " .. saved ..
    (if last.at > 0 and same then ", and nothing changed here since" elseif last.at > 0 and mark ~= nil then ". What changed here since is not saved yet" else "" end) .. ".\n"
  if split then
    text = text .. "Another device saved since, so nothing is saved until you choose which one goes on: load the page again.\n"
  elseif trouble ~= "" and not same then
    text = text .. "The next one did not work yet: " .. trouble .. "\n"
  end
  if store.keys:kept("store.due") ~= "" then
    text = text .. "The passkey that locks this desktop does not open the stored one yet: `cosmic store on` mends that.\n"
  elseif title == "" then
    local lock, why = talk:lock()
    if lock == nil then return nil, why end
    text = text .. "That passkey has no name of its own. " .. (if lock.locked then "`cosmic unlock`, then `cosmic lock`, makes" else "`cosmic lock` makes" end) .. " one that you can tell from others.\n"
  end
  return text
end

--- `cosmic store on`, with the invite code that a link `brought`, or "".
local function begin(store: Stored.Store, talk: Talk.Conversation, brought: string): (string) | (nil, Failure)
  if store:on() then
    if store.keys:kept("store.due") == "" then
      return nil, Failure.new("this desktop is stored already")
    end
    talk:say("Your browser asks for your passkey, which is to open the stored desktop too.\n")
    local passkey, over = talk:passkey("own")
    if passkey == nil then return nil, over end
    local ok, why = Stored.door(store, passkey.secret)
    if ok == nil then return nil, why end
    ok, why = Stored.called(store, passkey.title)
    if ok == nil then return nil, why end
    return "This passkey opens the stored desktop now.\n"
  end
  local code = brought
  if code == "" then
    local granted, unasked = Feedback.granted(store)
    if granted == nil then return nil, unasked end
    code = granted
  end
  if code == "" then
    talk:say("`cosmic store ask` asks for an invite, if you have none.\n")
    local typed, over = talk:ask("Invite code: ", { hidden = true })
    if typed == nil then return nil, over end
    if typed == "" then return "Nothing was stored.\n" end
    code = typed
  end
  local ok, why = Stored.prepare(store, code)
  if ok == nil then return nil, why end
  local lock, over = talk:lock()
  if lock == nil then return nil, over end
  talk:say("Your browser asks for your passkey. It is all that opens the stored desktop" ..
      (if lock.locked then "" else ", and from now on it locks this one too: a lost passkey means lost files" end) .. ".\n")
  local passkey, over2 = talk:passkey("own")
  if passkey == nil then return nil, over2 end
  ok, why = Stored.begin(store, code, passkey.secret)
  if ok == nil then return nil, why end
  ok, why = Stored.called(store, passkey.title)
  if ok == nil then return nil, why end
  local id, unnamed = Carry.id(store.keys)
  if id == nil then return nil, unnamed end
  return "Stored. On another device, open " .. ADDRESS .. "/#" .. id .. " with your passkey.\nWhile this desktop is open, it saves by itself about once a minute, where something changed. `cosmic store` says when it last did.\n"
end

--- `cosmic store open --here`.
local function open(store: Stored.Store, asked: Asked): (string) | (nil, Failure)
  local talk = asked.talk
  if store:on() then
    return nil, Failure.new("this desktop is stored already, and follows your other devices")
  end
  -- Another desktop comes with nothing at work beside it.
  local ok, why = talk:does("idle")
  if ok == nil then return nil, why end
  talk:say("Your browser asks for the passkey of your desktop.\n")
  local passkey, over = talk:passkey("any")
  if passkey == nil then return nil, over end
  local there, none = Stored.find(store, passkey.secret)
  if there == nil then return nil, none end
  local at, over2 = talk:time(there.at)
  if at == nil then return nil, over2 end
  talk:say("Your desktop was saved at " .. at .. ". It takes the place of this one, and the files that only this device has are kept in a folder. For a service that both have a key for, that of the stored one is used, and yours is kept beside it.\n")
  local typed, over3 = talk:ask("Open it here? Type yes: ", BY_HAND)
  if typed == nil then return nil, over3 end
  if typed ~= "yes" then return "Nothing was changed.\n" end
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
  talk:say("Your desktop is here.\n")
  ok, why = talk:does("reload")
  if ok == nil then return nil, why end
  return ""
end

local function off(store: Stored.Store, talk: Talk.Conversation): (string) | (nil, Failure)
  if not store:on() and store.keys:kept("store.key") == "" then
    return nil, Failure.new("this desktop is not stored")
  end
  talk:say("This deletes the stored desktop, for all your devices. What each of them has stays there.\n")
  local typed, over = talk:ask("Delete it? Type yes: ", BY_HAND)
  if typed == nil then return nil, over end
  if typed ~= "yes" then return "Nothing was deleted.\n" end
  local ok, why = Stored.finish(store)
  if ok == nil then return nil, why end
  return "Deleted. This desktop is on this device alone now.\n"
end

--- Does what `asked` says: what the terminal shows at the end. `trouble` is why the last save did not work, "" where it did, and `split` whether another device saved
--- apart.
function StoreCommand.run(store: Stored.Store, asked: Asked, trouble: string, split: boolean): (string) | (nil, Failure)
  local verb = asked.words[1]
  if Flags.asks_help(asked.words, 1, {}) then return USAGE end
  if verb == "invite" or verb == "invites" then return invites(store, asked) end
  local here = verb == "open" and asked.words[2] == "--here"
  if #asked.words <= (if here then 2 else 1 end) then
    if verb == nil then return stands(store, asked.talk, trouble, split) end
    if verb == "ask" then return Feedback.ask(store, asked.talk) end
    if verb == "on" then return begin(store, asked.talk, asked.written or "") end
    if here then return open(store, asked) end
    if verb == "off" then return off(store, asked.talk) end
    if verb == "open" then
      return "Open " .. ADDRESS .. "/#open in another tab, or that address with the desktop's id. Your passkey brings it there, and this one stays.\n" ..
        "`cosmic store open --here` puts it in the place of this one.\n"
    elseif verb == "save" then
      if not store:on() then
        return nil, Failure.new("this desktop is not stored: `cosmic store on` begins")
      end
      local saved, why = Stored.save(store, true)
      if saved == nil then return nil, why end
      if not saved.saved then
        return nil, Failure.new("another device saved since this one did: load the page again, and choose which one goes on")
      end
      return "Saved.\n"
    end
  end
  return nil, Failure.new("cosmic store takes ask, on, save, open, off, invites or invite NAME")
end

return StoreCommand
