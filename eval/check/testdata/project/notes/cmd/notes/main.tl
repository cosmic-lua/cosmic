--- `notes`: keeps short notes in a SQLite file.
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local notes = require("notes")

--- Runs `use` on the store NOTES_DB names, notes.db where it names none.
local function with_store(use: function(notes.Store): integer): integer
  local store, why = notes.open(Env.get("NOTES_DB") or "notes.db")
  if store == nil then
    Flags.std_io().err("notes: " .. why)
    return Flags.FAILED
  end
  local held <close> = store
  return use(held)
end

local function show(found: {notes.Note}): integer
  for _, note in ipairs(found) do
    print(tostring(note.id) .. "\t" .. note.text)
  end
  return 0
end

local COMMANDS <const>: {string: Flags.Command} = {
  add = { about = "keep a note, and print its id", usage = "<text...>", run = function(got: Flags.Parsed): integer
    return with_store(function(store: notes.Store): integer
      print(store:add(table.concat(got.words, " ")))
      return 0
    end)
  end },
  list = { about = "print every note, oldest first", run = function(_got: Flags.Parsed): integer
    return with_store(function(store: notes.Store): integer return show(store:list()) end)
  end },
  search = { about = "print the notes that hold a word", usage = "<word>", run = function(got: Flags.Parsed): integer
    return with_store(function(store: notes.Store): integer
      return show(store:search(got.words[1] or ""))
    end)
  end },
  rm = { about = "delete a note", usage = "<id>", run = function(got: Flags.Parsed): integer
    return with_store(function(store: notes.Store): integer
      local id = math.tointeger(tonumber(got.words[1] or ""))
      if id ~= nil and store:remove(id) then return 0 end
      Flags.std_io().err("notes: no note " .. (got.words[1] or "named"))
      return Flags.FAILED
    end)
  end },
}

return function(argv: {string}): integer
  -- A note may begin with a dash: every word after add is its text.
  if argv[1] == "add" then argv = { "add", "--", table.unpack(argv, 2) } end
  return Flags.main(argv, COMMANDS, "notes")
end
