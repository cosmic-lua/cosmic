--- `cosmic store`, which keeps the desktop, sealed, for the person's other devices ([`cmd.cosmic.tabos.store`]). It reads the words and
--- says its own. What only the page can do, to ask for a passkey or for words, it asks of the page, one thing at a time, and is
--- then asked again with all that it was given.

local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Stored = require("cmd.cosmic.tabos.store")

--- What the page gives.
local record Asked
  --- The words after `cosmic store`.
  words: {string}
  --- What was typed at the question, nil where none was asked yet.
  typed?: string
  --- What the passkey gave.
  secret?: string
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

local USAGE <const> = [[usage: cosmic store [on | save | open | off]

Keeps your desktop at cosmic's own server, sealed on this device: the server cannot open it. Your passkey opens it on your
other devices. On its own, it says how the store stands.

  on    begins. It takes an invite code, as there is little room yet.
  save  saves now. While the desktop is open, it saves by itself about once a minute, where something changed.
  open  on another device: brings your desktop there.
  off   deletes the stored desktop. What each device has stays there.

It takes your files, your keys and your windows. The keys of a tailnet's machine stay on their device.
Where two devices changed apart, you say which one goes on, and the files that changed on the other are kept in a folder. Where
both have a key for the same service, that of the one that goes on is used.
The passkey locks the desktop on this device too, as `cosmic lock` does. If you lose it, nobody can open your desktop, there
or here: not you, either.
]]

--- `count` files, and the folder that has them.
local function aside(count: integer, folder: string): string
  if count == 0 then return "" end
  return " " .. (if count == 1 then "1 file" else tostring(count) .. " files" end) .. " that only this device had: " .. folder
end

--- Does what `asked` says. `trouble` is why the last save did not work, "" where it did, and `split` whether another device saved
--- apart.
function StoreCommand.run(store: Stored.Store, asked: Asked, trouble: string, split: boolean): (Answer) | (nil, Failure)
  local verb, typed, secret = asked.words[1], asked.typed, asked.secret
  if Flags.asks_help(asked.words, 1, {}) then return { text = USAGE } end
  if #asked.words > 1 or (verb ~= nil and verb ~= "on" and verb ~= "save" and verb ~= "open" and verb ~= "off") then
    return nil, Failure.new("cosmic store takes one word at most: on, save, open or off")
  end
  local on = store:on()
  if verb == nil then
    if not on and store:kept("store.key") ~= "" then
      return { text = "The store has a part of this desktop, which no other device can open: `cosmic store on` goes on, and `cosmic store off` deletes it.\n" }
    end
    if not on then
      return { text = "This desktop is on this device alone. `cosmic store on` keeps it for your other devices too, and `cosmic store open` brings one here.\n" }
    end
    local _, at = store:last()
    return { at = at, text = "Stored, sealed by your passkey. The last save here was at {at}.\n" ..
        (if split then "Another device saved since, so nothing is saved until you choose which one goes on: load the page again.\n" elseif trouble ~= "" then "The next one did not work yet: " .. trouble .. "\n" else "" end) ..
        (if store:kept("store.due") ~= "" then "The passkey that locks this desktop does not open the stored one yet: `cosmic store on` mends that.\n" else "" end) }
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
      return { text = "This passkey opens the stored desktop now.\n" }
    end
    if typed == nil then return { text = "", question = "Invite code: ", hidden = true } end
    if typed == "" then return { text = "Nothing was stored.\n" } end
    if secret == nil then
      local ok, why = Stored.prepare(store, typed)
      if ok == nil then return nil, why end
      return { text = "Your browser asks for your passkey. It is all that opens the stored desktop" ..
          (if asked.locked then "" else ", and from now on it locks this one too: a lost passkey means lost files" end) .. ".\n", passkey = "own" }
    end
    local ok, why = Stored.begin(store, typed, secret)
    if ok == nil then return nil, why end
    return { text = "Stored. On another device, open this address and type: cosmic store open\n" }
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
    if on then
      return nil, Failure.new("this desktop is stored already, and follows your other devices")
    end
    if secret == nil then
      return { text = "Your browser asks for the passkey of your desktop.\n", passkey = "any" }
    end
    if typed == nil then
      local there, why = Stored.find(store, secret)
      if there == nil then return nil, why end
      return { at = there.at, text = "Your desktop was saved at {at}. It takes the place of this one, and the files that only this device has are kept in a folder. Keys of services that both have are those of the stored one.\n", question = "Open it here? Type yes: " }
    end
    if typed ~= "yes" then return { text = "Nothing was changed.\n" } end
    if not asked.locked then return { text = "", seal = true } end
    local kept, why = Stored.open(store, secret, "before-" .. asked.stamp)
    if kept == nil then return nil, why end
    return { text = "Your desktop is here." .. aside(#kept.paths, kept.folder) .. "\n", reload = true }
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
