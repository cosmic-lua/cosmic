--- A notes database: one table of numbered texts in a SQLite file.
local Sqlite = require("cosmic.sqlite")

--- One note, as a store lists it.
local record Note
  id: integer
  text: string
end

--- An open notes database.
local class Store
  db: Sqlite.Handle

  --- Keeps `text` as a new note; its id.
  function add(self, text: string): integer
    assert(self.db:run("INSERT INTO notes (text) VALUES (?1)", { text }))
    return self.db:last_insert_rowid()
  end

  --- Every note, oldest first.
  function list(self): {Note}
    return self:search("")
  end

  --- The notes whose text holds `word`, each character of it matching itself.
  function search(self, word: string): {Note}
    local sql = "SELECT id, text FROM notes WHERE ?1 = '' OR instr(text, ?1) > 0 ORDER BY id"
    return (assert(self.db:map(sql, { word }, function(row: Sqlite.Row): Note
      return { id = row:integer(1), text = row:text(2) }
    end)))
  end

  --- Deletes the note `id`; whether there was one.
  function remove(self, id: integer): boolean
    return #assert(self.db:rows("DELETE FROM notes WHERE id = ?1 RETURNING id", { id })) > 0
  end

  function close(self)
    local _, _ = self.db:close()
  end

  function __close(self)
    self:close()
  end
end

local record notes
  type Note = Note
  type Store = Store
end

--- The notes database at `path`, made if it is not there, or nil and why.
function notes.open(path: string): notes.Store?, string
  local db, why = Sqlite.open(path, { writable = true })
  if db == nil then return nil, tostring(why) end
  local made, trouble = db:exec("CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY, text TEXT NOT NULL)")
  if made == nil then
    local _, _ = db:close()
    return nil, tostring(trouble)
  end
  local store: Store = { db = db }
  return store, ""
end

return notes
