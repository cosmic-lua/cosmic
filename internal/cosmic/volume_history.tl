--- Internal: the snapshots of a [`cosmic.volume`], over the tables that [`./internal/cosmic/volume_files.tl`] keeps for them.

local Failure = require("cosmic.failure")
local sys = require("cosmic.sys")
local volume_files = require("internal.cosmic.volume_files")

local type Files = volume_files.Files

--- A moment of a volume that can be read, compared and gone back to.
local record Snapshot
  --- Its number, which no later one has.
  id: integer
  --- What it was called when it was taken; "" for nothing.
  name: string
  --- When it was taken, in nanoseconds since the epoch.
  taken: integer
end

--- One file that differs between a snapshot and now.
local record Change
  --- "added" since the snapshot, "removed", "moved" to another path, whether or not it changed too, or "changed".
  what: string
  --- Its path in the volume now, or its last one where it is removed.
  path: string
  --- Its path at the snapshot, where it was moved.
  from?: string
end

local record History
  type Snapshot = Snapshot
  type Change = Change
end

--- The row of `file_was` that tells what a file was at the snapshot ?1: the first kept from there on.
local KEPT <const> = "snapshot >= ?1 AND NOT EXISTS (SELECT 1 FROM file_was e WHERE e.id = w.id AND e.snapshot >= ?1 AND e.snapshot < w.snapshot)"

--- Whether there is a snapshot `id`.
local function known(db: Files, id: integer): (true) | (nil, Failure)
  local row, why = db:one("SELECT 1 FROM snapshot WHERE id = ?1", { id })
  if row ~= nil then return true end
  return nil, why or Failure.new("the volume has no snapshot " .. tostring(id))
end

function History.take(db: Files, name: string): (Snapshot) | (nil, Failure)
  local at = assert(sys.clock_gettime(sys.CLOCK_REALTIME))
  -- The highest id a file ever had: a return may bring back one that is gone today.
  local done, why = db:run("INSERT INTO snapshot (name, taken, last_file) SELECT ?1, ?2, seq FROM sqlite_sequence WHERE name = 'file'", { name, at })
  if not done then return nil, why end
  return { id = db:last_insert_rowid(), name = name, taken = at }
end

--- Every snapshot, the oldest first.
function History.list(db: Files): ({Snapshot}) | (nil, Failure)
  local rows, why = db:rows("SELECT id, name, taken FROM snapshot ORDER BY id")
  if rows == nil then return nil, why end
  local all: mut {Snapshot} = {}
  for _, row in ipairs(rows) do
    all[#all + 1] = { id = row:integer(1), name = row:text(2), taken = row:integer(3) }
  end
  return all
end

--- Forgets the snapshot `id`. What was kept for it, an older one may stand on.
function History.drop(db: Files, id: integer): (true) | (nil, Failure)
  return db:transact(function(): (true) | (nil, Failure)
    local there, absent = known(db, id)
    if not there then return nil, absent end
    for _, statement in ipairs({
        "UPDATE OR IGNORE file_was SET snapshot = (SELECT max(id) FROM snapshot WHERE id < ?1) " ..
          "WHERE snapshot = ?1 AND id <= (SELECT last_file FROM snapshot WHERE id < ?1 ORDER BY id DESC LIMIT 1)",
        "UPDATE OR IGNORE piece_was SET snapshot = (SELECT max(id) FROM snapshot WHERE id < ?1) " ..
          "WHERE snapshot = ?1 AND id >> 24 <= (SELECT last_file FROM snapshot WHERE id < ?1 ORDER BY id DESC LIMIT 1)",
        "DELETE FROM file_was WHERE snapshot = ?1",
        "DELETE FROM piece_was WHERE snapshot = ?1",
        "DELETE FROM snapshot WHERE id = ?1",
    }) do
      local done, why = db:run(statement, { id })
      if not done then return nil, why end
    end
    return true
  end)
end

--- What differs between the snapshot `id` and now, by path.
function History.changes(db: Files, id: integer): ({Change}) | (nil, Failure)
  local there, absent = known(db, id)
  if not there then return nil, absent end
  local rows, why = db:rows(
    "SELECT f.path, w.path FROM file_was w LEFT JOIN file f ON f.id = w.id WHERE w." .. KEPT .. [[
       AND w.id <= (SELECT last_file FROM snapshot WHERE id = ?1) AND (f.path IS NOT NULL OR w.path IS NOT NULL)
       AND NOT (f.path IS w.path AND CASE f.kind WHEN 'dir' THEN f.mode = w.mode
         ELSE f.changed = w.changed AND f.modified = w.modified AND f.size = w.size END)
     UNION ALL SELECT path, NULL FROM file WHERE path IS NOT NULL AND id > (SELECT last_file FROM snapshot WHERE id = ?1)]], { id })
  if rows == nil then return nil, why end
  -- A program that writes a file whole makes another one and gives it the name: that is one file, changed.
  local now: mut {string: boolean} = {}
  local before: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    local is, was = row:as_text(1), row:as_text(2)
    if is ~= nil then now[is] = true end
    if was ~= nil then before[was] = true end
  end
  local all: mut {Change} = {}
  for _, row in ipairs(rows) do
    local is, was = row:as_text(1), row:as_text(2)
    if is ~= nil and (is == was or before[is] == true) then
      all[#all + 1] = { what = "changed", path = is }
    elseif is ~= nil and was ~= nil and now[was] ~= true then
      all[#all + 1] = { what = "moved", path = is, from = was }
    elseif is ~= nil then
      all[#all + 1] = { what = "added", path = is }
    end
    if was ~= nil and is == nil and now[was] ~= true then
      all[#all + 1] = { what = "removed", path = was }
    end
  end
  table.sort(all, function(a: Change, b: Change): boolean return a.path < b.path end)
  return all
end

--- Makes every file what it was at the snapshot `id`, after a snapshot called `name` of what is there now, which it returns.
function History.restore(db: Files, id: integer, name: string): (Snapshot) | (nil, Failure)
  local before: Snapshot? = nil
  local done, failed = db:transact(function(): (true) | (nil, Failure)
    local there, absent = known(db, id)
    if not there then return nil, absent end
    -- What each file was, read before the changes below keep rows of their own.
    for _, statement in ipairs({
        "CREATE TEMP TABLE file_then AS SELECT * FROM file_was w WHERE w." .. KEPT ..
          " AND w.id <= (SELECT last_file FROM snapshot WHERE id = ?1)",
        "CREATE TEMP TABLE piece_then AS SELECT id, bytes FROM piece_was w WHERE w." .. KEPT:gsub("file_was", "piece_was") ..
          " AND w.id >> 24 <= (SELECT last_file FROM snapshot WHERE id = ?1)",
        "INSERT INTO file_then (id) SELECT id FROM file WHERE path IS NOT NULL AND id > (SELECT last_file FROM snapshot WHERE id = ?1)",
    }) do
      local ran, why = db:run(statement, { id })
      if not ran then return nil, why end
    end
    local taken, take_why = History.take(db, name)
    if taken == nil then return nil, take_why end
    before = taken
    return db:exec([[
      UPDATE file SET path = NULL, changed = (SELECT max(taken) FROM snapshot) WHERE id IN (SELECT id FROM file_then);
      INSERT INTO file (id, kind, mode, modified, changed) SELECT id, kind, mode, modified, changed FROM file_then
        WHERE path IS NOT NULL AND id NOT IN (SELECT id FROM file);
      DELETE FROM piece WHERE id IN (SELECT id FROM piece_then WHERE bytes IS NULL);
      INSERT INTO piece (id, bytes) SELECT id, bytes FROM piece_then
        WHERE bytes IS NOT NULL AND id >> 24 IN (SELECT id FROM file_then WHERE path IS NOT NULL)
        ON CONFLICT (id) DO UPDATE SET bytes = excluded.bytes;
      UPDATE file SET (path, kind, mode, size, modified, changed, target) =
        (SELECT path, kind, mode, size, modified, changed, target FROM file_then t WHERE t.id = file.id)
        WHERE id IN (SELECT id FROM file_then WHERE path IS NOT NULL);
      DROP TABLE file_then;
      DROP TABLE piece_then;
    ]])
  end)
  if not done then return nil, failed end
  return before!
end

--- Has the connection `db` show the volume as it was at the snapshot `id`, by the names of the tables of today.
function History.go_back(db: Files, id: integer): (true) | (nil, Failure)
  local there, absent = known(db, id)
  if not there then return nil, absent end
  local columns = "id, path, kind, mode, size, modified, changed, target, directory"
  local views = ([[
    CREATE TEMP VIEW file AS
      SELECT @columns FROM main.file f WHERE f.id <= (SELECT last_file FROM snapshot WHERE id = ?1)
        AND NOT EXISTS (SELECT 1 FROM file_was w WHERE w.id = f.id AND w.snapshot >= ?1)
      UNION ALL SELECT @columns FROM file_was w WHERE w.@kept AND path IS NOT NULL
        AND w.id <= (SELECT last_file FROM snapshot WHERE id = ?1);
    CREATE TEMP VIEW piece AS
      SELECT id, bytes FROM main.piece p WHERE NOT EXISTS (SELECT 1 FROM piece_was w WHERE w.id = p.id AND w.snapshot >= ?1)
      UNION ALL SELECT id, bytes FROM piece_was w WHERE w.@pieces AND bytes IS NOT NULL;
  ]]):gsub("@(%l+)", { columns = columns, kept = KEPT, pieces = (KEPT:gsub("file_was", "piece_was")) }):gsub("%?1", tostring(id))
  return db:exec(views)
end

return History
