--- `cosmic store`, which keeps the desktop, sealed, for the person's other devices ([`cmd.cosmic.tabos.store`]). It reads the words and
--- says its own. What only the page can do, to ask for a passkey or for words, it asks of the page, one thing at a time, and is
--- then asked again with all that it was given.

local Carry = require("cmd.cosmic.tabos.carry")
local Failure = require("cosmic.failure")
local Feedback = require("cmd.cosmic.tabos.feedback")
local Flags = require("cosmic.flags")
local Stored = require("cmd.cosmic.tabos.store")

--- What the page gives.
local record Asked
  --- The words after `cosmic store`.
  words: {string}
  --- What was typed at the question, nil where none was asked yet.
  typed?: string
  --- What the last answer had the page hold.
  held?: string
  --- What the passkey gave.
  secret?: string
  --- What that passkey is called where its keeper lists it, "" where that is not known.
  title: string
  --- Whether a passkey seals what this browser keeps.
  locked: boolean
  --- The person's time of day, as the end of a folder's name.
  stamp: string
end

--- What the page does then. With none but `text`, the command is over.
local record Answer
  text: string
  --- The time that `{at}` in the text stands for, in milliseconds since 1970.
  at?: integer
  --- What it asks for, and whether what is typed is hidden.
  question?: string
  hidden?: boolean
  --- Whether words are typed there, in sight and on several lines; and what comes with the next answer.
  words?: boolean
  held?: string
  --- Which passkey it asks for: `own`, which seals this browser's desktop and is made where there is none, or `any`.
  passkey?: string
  --- Whether the page is to seal what this browser keeps with the passkey that was given.
  seal?: boolean
  --- Whether the page loads anew, as another desktop is here now.
  reload?: boolean
end

local record StoreCommand
  type Asked = Asked
  type Answer = Answer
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
local function invites(store: Stored.Store, asked: Asked): (Answer) | (nil, Failure)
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
      return { text = "Nobody is invited. `cosmic store invite NAME` makes a link for one person.\n" }
    end
    local wide, size = 0, 0
    for _, one in ipairs(all) do
      wide, size = math.max(wide, #one.name), size + (one.size or 0)
    end
    local out: mut {string} = {}
    for i, one in ipairs(all) do
      out[i] = one.name .. (" "):rep(wide - #one.name + 2) .. came_of(one) .. "\n"
    end
    return { text = table.concat(out) .. ("%d in all, %.1f MB\n"):format(#all, size / 1e6) }
  end
  if name == nil or not Stored.may_name(name) then
    return nil, Failure.new("cosmic store invite takes a name of a to z, 0 to 9 and -, 40 at most: cosmic store invite sam")
  end
  if not drop then
    local link, why = Stored.invite(store, name)
    if link == nil then return nil, why end
    return { text = "Send this link to one person. It works for 7 days, and once:\n" .. ADDRESS .. "/#invite=" .. link.code .. "\n" ..
        (if link.replaced then "The link that you made for " .. name .. " before does not work any more.\n" else "" end) }
  end
  if asked.typed == nil then
    local one, why = Stored.invited(store, name)
    if one == nil then return nil, why end
    if one.used then
      return { text = name .. ": " .. came_of(one) .. ". This deletes what is stored. The devices of that person keep what they have.\n", question = "Delete it? Type yes: " }
    end
  elseif asked.typed ~= "yes" then
    return { text = "Nothing was deleted.\n" }
  end
  local ok, why = Stored.drop(store, name)
  if ok == nil then return nil, why end
  return { text = "The invite of " .. name .. " is gone.\n" }
end

--- Does what `asked` says. `trouble` is why the last save did not work, "" where it did, and `split` whether another device saved
--- apart.
function StoreCommand.run(store: Stored.Store, asked: Asked, trouble: string, split: boolean): (Answer) | (nil, Failure)
  local verb, typed, secret = asked.words[1], asked.typed, asked.secret
  if Flags.asks_help(asked.words, 1, {}) then return { text = USAGE } end
  if verb == "invite" or verb == "invites" then return invites(store, asked) end
  if verb == "ask" and #asked.words == 1 then
    local got, why = Feedback.ask(store, typed, asked.held)
    if got == nil then return nil, why end
    return { text = got.text, question = got.question, words = true, held = got.held }
  end
  local here = verb == "open" and asked.words[2] == "--here"
  if #asked.words > (if here then 2 else 1 end) or (verb ~= nil and verb ~= "on" and verb ~= "save" and verb ~= "open" and verb ~= "off") then
    return nil, Failure.new("cosmic store takes ask, on, save, open, off, invites or invite NAME")
  end
  local on = store:on()
  if verb == nil then
    if not on and store:kept("store.key") ~= "" then
      return { text = "The store has a part of this desktop, which no other device can open: `cosmic store on` goes on, and `cosmic store off` deletes it.\n" }
    end
    local id, unnamed = Carry.id(store.keys)
    if id == nil then return nil, unnamed end
    if not on then
      return { text = "This desktop, " .. id .. ", is on this device alone. `cosmic store on` keeps it for your other devices too, with an invite, for which `cosmic store ask` asks; and `cosmic store open` says how to open a stored one here.\n" }
    end
    local last = store:known("store.last")
    -- The state is told without it, too.
    local mark, _ = Carry.mark(store.keys, store.files)
    local same = mark ~= nil and mark == last.mark
    local title, due = store:kept("store.title"), store:kept("store.due") ~= ""
    return { at = last.at, text = "Stored as desktop " .. id .. ", sealed by your passkey" .. (if title ~= "" then " \"" .. title .. "\"" else "" end) .. ". " .. (if last.at <= 0 then "It is still to be saved from here" else "The last save here was at {at}" end) ..
        (if last.at > 0 and same then ", and nothing changed here since" elseif last.at > 0 and mark ~= nil then ". What changed here since is not saved yet" else "" end) .. ".\n" ..
        (if split then "Another device saved since, so nothing is saved until you choose which one goes on: load the page again.\n" elseif trouble ~= "" and not same then "The next one did not work yet: " .. trouble .. "\n" else "" end) ..
        (if due then
          "The passkey that locks this desktop does not open the stored one yet: `cosmic store on` mends that.\n"
          elseif title == "" then
          "That passkey has no name of its own. " .. (if asked.locked then "`cosmic unlock`, then `cosmic lock`, makes" else "`cosmic lock` makes" end) .. " one that you can tell from others.\n"
          else
          ""
          end) }
  elseif verb == "on" then
    if on and store:kept("store.due") == "" then
      return nil, Failure.new("this desktop is stored already")
    end
    if on then
      if secret == nil then
        return { text = "Your browser asks for your passkey, which is to open the stored desktop too.\n", passkey = "own" }
      end
      local ok, why = Stored.door(store, secret)
      if ok == nil then return nil, why end
      ok, why = Stored.called(store, asked.title)
      if ok == nil then return nil, why end
      return { text = "This passkey opens the stored desktop now.\n" }
    end
    if typed == nil then
      local granted, why = Feedback.granted(store)
      if granted == nil then return nil, why end
      if granted ~= "" then typed = granted end
    end
    if typed == nil then
      return { text = "`cosmic store ask` asks for an invite, if you have none.\n", question = "Invite code: ", hidden = true }
    end
    if typed == "" then return { text = "Nothing was stored.\n" } end
    if secret == nil then
      local ok, why = Stored.prepare(store, typed)
      if ok == nil then return nil, why end
      return { text = "Your browser asks for your passkey. It is all that opens the stored desktop" ..
          (if asked.locked then "" else ", and from now on it locks this one too: a lost passkey means lost files" end) .. ".\n", passkey = "own" }
    end
    local ok, why = Stored.begin(store, typed, secret)
    if ok == nil then return nil, why end
    ok, why = Stored.called(store, asked.title)
    if ok == nil then return nil, why end
    local id, unnamed = Carry.id(store.keys)
    if id == nil then return nil, unnamed end
    return { text = "Stored. On another device, open " .. ADDRESS .. "/#" .. id .. " with your passkey.\nWhile this desktop is open, it saves by itself about once a minute, where something changed. `cosmic store` says when it last did.\n" }
  elseif verb == "save" then
    if not on then
      return nil, Failure.new("this desktop is not stored: `cosmic store on` begins")
    end
    local saved, why = Stored.save(store, true)
    if saved == nil then return nil, why end
    if not saved.saved then
      return nil, Failure.new("another device saved since this one did: load the page again, and choose which one goes on")
    end
    return { text = "Saved.\n" }
  elseif verb == "open" then
    if not here then
      return { text = "Open " .. ADDRESS .. "/#open in another tab, or that address with the desktop's id. Your passkey brings it there, and this one stays.\n" ..
          "`cosmic store open --here` puts it in the place of this one.\n" }
    end
    if on then
      return nil, Failure.new("this desktop is stored already, and follows your other devices")
    end
    if secret == nil then
      return { text = "Your browser asks for the passkey of your desktop.\n", passkey = "any" }
    end
    if typed == nil then
      local there, why = Stored.find(store, secret)
      if there == nil then return nil, why end
      return { at = there.at, text = "Your desktop was saved at {at}. It takes the place of this one, and the files that only this device has are kept in a folder. For a service that both have a key for, that of the stored one is used, and yours is kept beside it.\n", question = "Open it here? Type yes: " }
    end
    if typed ~= "yes" then return { text = "Nothing was changed.\n" } end
    if not asked.locked then return { text = "", seal = true } end
    local kept, why = Stored.open(store, secret, "before-" .. asked.stamp)
    if kept == nil then return nil, why end
    -- The page loads anew whatever comes of this: the other desktop is here.
    local _, _ = Stored.called(store, asked.title)
    return { text = "Your desktop is here.\n", reload = true }
  end
  if not on and store:kept("store.key") == "" then
    return nil, Failure.new("this desktop is not stored")
  end
  if typed == nil then
    return { text = "This deletes the stored desktop, for all your devices. What each of them has stays there.\n", question = "Delete it? Type yes: " }
  end
  if typed ~= "yes" then return { text = "Nothing was deleted.\n" } end
  local ok, why = Stored.finish(store)
  if ok == nil then return nil, why end
  return { text = "Deleted. This desktop is on this device alone now.\n" }
end

return StoreCommand
