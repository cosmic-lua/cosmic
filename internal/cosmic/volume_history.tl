--- Internal: the snapshots of a [`cosmic.volume`], over the tables that [`./internal/cosmic/volume_files.tl`] keeps for them.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local volume_files = require("internal.cosmic.volume_files")
local Waits = require("internal.cosmic.waits")

local type Files = volume_files.Files
local type VolumeFiles = volume_files.VolumeFiles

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
  --- A file that a return gave its bytes of then is another one, so its later move is a removal and an addition.
  what: string
  --- Its path in the volume now, or its last one where it is removed.
  path: string
  --- Its path at the snapshot, where it was moved.
  from?: string
end

--- An errno that [`cosmic.sys`] does not name. Linux, macOS and WASI's libc agree on it.
local EROFS <const> = 30

local record History
  type Snapshot = Snapshot
  type Change = Change
end

--- The row of `file_was` that tells what a file was at the snapshot ?1: the first kept from there on.
local KEPT <const> = "snapshot >= ?1 AND NOT EXISTS (SELECT 1 FROM file_was e WHERE e.id = w.id AND e.snapshot >= ?1 AND e.snapshot < w.snapshot)"

--- The bytes of a kept piece `w`, in a block or not; NULL where there was none.
local BYTES <const> = "coalesce(w.bytes, inflate((SELECT b.bytes FROM block b WHERE b.id = w.block)))"

--- Kept pieces of fewer bytes stay as they are: the row of a block and its hash take about 80 bytes.
local SMALL <const> = 256

--- How many pieces one transaction packs. Other programs wait meanwhile.
local PACKED_AT_ONCE <const> = 16

--- Whether there is a snapshot `id`.
local function known(db: Files, id: integer): (true) | (nil, Failure)
  local row, why = db:one("SELECT 1 FROM snapshot WHERE id = ?1", { id })
  if row ~= nil then return true end
  return nil, why or Failure.new("the volume has no snapshot " .. tostring(id))
end

--- Leaves the file or directory at `path`, with all beneath it, out of the snapshot `id`, which was just taken. The triggers of
--- [`./internal/cosmic/volume_files.tl`] then keep none of its bytes for that snapshot, as for a file that had no name.
local function leave_out(db: Files, id: integer, path: string): (true) | (nil, Failure)
  for _, statement in ipairs({
      -- An earlier snapshot finds a file by the first row kept from there on, and the row below says that there is none.
      "INSERT OR IGNORE INTO file_was SELECT f.id, s.id, f.path, f.kind, f.mode, f.size, f.modified, f.changed, f.target, f.directory " ..
        "FROM file f, snapshot s WHERE s.id = (SELECT max(id) FROM snapshot WHERE id < ?1) AND f.id <= s.last_file AND @within",
      "INSERT OR IGNORE INTO file_was SELECT f.id, ?1, NULL, f.kind, 0, 0, 0, 0, NULL, NULL FROM file f WHERE @within",
  }) do
    local done, why = db:run(statement:gsub("@within", "(f.path = ?2 OR (f.path > ?2 || '/' AND f.path < ?2 || '0'))"), { id, path })
    if not done then return nil, why end
  end
  return true
end

function History.take(db: Files, name: string, without?: {string}): (Snapshot) | (nil, Failure)
  for _, path in ipairs(without or {}) do
    -- Any other form names no file, and the snapshot would have what it must not.
    if path:find("^/.*[^/]$") == nil then
      return nil, Failure.new("write a path to leave out as /cache, with no / at its end", path)
    end
  end
  local at = assert(sys.clock_gettime(sys.CLOCK_REALTIME))
  local id = 0
  local done, why = db:transact(function(): (true) | (nil, Failure)
    -- The highest id a file ever had: a return may bring back one that is gone today.
    local put, unput = db:run("INSERT INTO snapshot (name, taken, last_file) SELECT ?1, ?2, seq FROM sqlite_sequence WHERE name = 'file'", { name, at })
    if not put then return nil, unput end
    id = db:last_insert_rowid()
    for _, path in ipairs(without or {}) do
      local left, unleft = leave_out(db, id, path)
      if not left then return nil, unleft end
    end
    return true
  end)
  if not done then return nil, why end
  return { id = id, name = name, taken = at }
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
        -- A later snapshot can have left out a file of this one, and no other one has it: its bytes were kept for this one alone.
        -- The + makes SQLite look up the pieces of each file, and not all those of the snapshot.
        "DELETE FROM piece_was WHERE (id, snapshot) IN (SELECT p.id, p.snapshot FROM file_was w " ..
          "JOIN piece_was p ON p.id BETWEEN w.id << 24 AND (w.id << 24) + 16777215 AND +p.snapshot = w.snapshot WHERE w.path IS NULL " ..
          "AND w.snapshot >= coalesce((SELECT max(id) FROM snapshot WHERE id < ?1), 0) " ..
          "AND NOT EXISTS (SELECT 1 FROM file_was h WHERE h.id = w.id AND h.snapshot <= w.snapshot AND h.path IS NOT NULL))",
        "DELETE FROM snapshot WHERE id = ?1",
    }) do
      local done, why = db:run(statement, { id })
      if not done then return nil, why end
    end
    return true
  end)
end

--- Packs at most [`PACKED_AT_ONCE`] kept pieces after the row `last` of `piece_was`, in one transaction. Returns the row to go on
--- after, or false if there are no more.
local function pack_some(db: Files, last: integer): (integer | false) | (nil, Failure)
  local at: integer | false = false
  local done, why = db:transact(function(): (true) | (nil, Failure)
    local rows, unread = db:rows("SELECT rowid, sha256(bytes) FROM piece_was WHERE rowid > ?1 AND bytes IS NOT NULL AND length(bytes) >= ?2 ORDER BY rowid LIMIT ?3",
      { last, SMALL, PACKED_AT_ONCE })
    if rows == nil then return nil, unread end
    for _, row in ipairs(rows) do
      local id = row:integer(1)
      local values: {Sqlite.Param} = { id, Sqlite.blob(row:bytes(2)) }
      for _, statement in ipairs({
          "INSERT INTO block (hash, bytes) SELECT ?2, deflate(bytes) FROM piece_was WHERE rowid = ?1 AND NOT EXISTS (SELECT 1 FROM block WHERE hash = ?2)",
          "UPDATE piece_was SET bytes = NULL, block = (SELECT id FROM block WHERE hash = ?2) WHERE rowid = ?1",
      }) do
        local put, unput = db:run(statement, values)
        if not put then return nil, unput end
      end
      at = id
    end
    return true
  end)
  if not done then return nil, why end
  return at
end

--- Moves what the snapshots keep into blocks, in short transactions, and lets other tasks run between them. It stops where `closed`
--- returns true.
function History.pack(files: VolumeFiles, closed: function(): boolean): (true) | (nil, Failure)
  local last = 0
  while not closed() do
    local began = Clock.monotonic_ns()
    local at, why = pack_some(files.db, last)
    if at == nil then return nil, why end
    if at == false then return true end
    last = at
    if files.locks ~= nil then
      -- Other programs look for the lock only now and then, so it must be free for as long as it was held.
      local slept, unslept = Clock.sleep(Clock.monotonic_ns() - began)
      if slept == nil then return nil, unslept end
    else
      local give_way = Waits.give_way
      if give_way ~= nil then give_way() end
    end
  end
  return true
end

--- What differs between the snapshot `id` and now, by path.
function History.changes(db: Files, id: integer): ({Change}) | (nil, Failure)
  local there, absent = known(db, id)
  if not there then return nil, absent end
  -- What a file at a path is, but for its bytes: the times tell whether those are the same.
  local function shown(row: string): string
    return (("CASE %s.kind WHEN 'dir' THEN 'dir ' || %s.mode ELSE %s.kind || ' ' || %s.changed || ' ' || %s.modified || ' ' || %s.size END")
      :gsub("%%s", row))
  end
  local rows, why = db:rows("SELECT f.path, w.path, " .. shown("f") .. ", " .. shown("w") ..
      " FROM file_was w LEFT JOIN file f ON f.id = w.id WHERE w." .. KEPT .. [[
       AND w.id <= (SELECT last_file FROM snapshot WHERE id = ?1) AND (f.path IS NOT NULL OR w.path IS NOT NULL)
     UNION ALL SELECT path, NULL, ]] .. shown("f") .. ", NULL FROM file f" ..
      " WHERE path IS NOT NULL AND id > (SELECT last_file FROM snapshot WHERE id = ?1)", { id })
  if rows == nil then return nil, why end
  local now: mut {string: string} = {}
  local before: mut {string: string} = {}
  for _, row in ipairs(rows) do
    local is, was = row:as_text(1), row:as_text(2)
    if is ~= nil then now[is] = row:text(3) end
    if was ~= nil then before[was] = row:text(4) end
  end
  local all: mut {Change} = {}
  local moved: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    local is, was = row:as_text(1), row:as_text(2)
    if is == nil then continue end
    if before[is] ~= nil then
      -- A program that writes a file whole makes another one and gives it the name: that is one file, changed.
      if before[is] ~= now[is] then all[#all + 1] = { what = "changed", path = is } end
    elseif was ~= nil and now[was] == nil then
      all[#all + 1] = { what = "moved", path = is, from = was }
      moved[was] = true
    else
      all[#all + 1] = { what = "added", path = is }
    end
  end
  for path in pairs(before) do
    if now[path] == nil and moved[path] ~= true then
      all[#all + 1] = { what = "removed", path = path }
    end
  end
  table.sort(all, function(a: Change, b: Change): boolean return a.path < b.path end)
  return all
end

--- The files that a return gives new numbers, as `fresh`: those whose bytes differ, so that a program that has one open keeps
--- the bytes that it knows. SQLite has a database, its journal and its log open as one, so the three go together.
local FRESH <const> = [[
  CREATE TEMP TABLE together AS SELECT DISTINCT CASE WHEN substr(p, -4) = '-wal' THEN substr(p, 1, length(p) - 4)
      WHEN substr(p, -8) = '-journal' THEN substr(p, 1, length(p) - 8) ELSE p END AS path
    FROM (SELECT path AS p, id FROM file_then WHERE path IS NOT NULL
      UNION ALL SELECT path, id FROM file WHERE path IS NOT NULL AND id IN (SELECT id FROM file_then)) t
    WHERE substr(p, -4) = '-wal' OR substr(p, -8) = '-journal' OR id IN (SELECT id >> 24 FROM piece_then)
      OR (SELECT size FROM file f WHERE f.id = t.id) IS NOT (SELECT size FROM file_then f WHERE f.id = t.id);
  INSERT INTO together SELECT path || '-wal' FROM together UNION ALL SELECT path || '-journal' FROM together;
  CREATE TEMP TABLE fresh AS SELECT id AS was, (SELECT seq FROM sqlite_sequence WHERE name = 'file') + row_number() OVER () AS id
    FROM (SELECT id, path, kind FROM file_then WHERE path IN (SELECT path FROM together)
      UNION ALL SELECT id, path, kind FROM file WHERE path IN (SELECT path FROM together) AND id NOT IN (SELECT id FROM file_then))
    WHERE kind = 'file' AND id IN (SELECT id FROM file);
  INSERT INTO file_then SELECT * FROM file WHERE id IN (SELECT was FROM fresh) AND id NOT IN (SELECT id FROM file_then);
]]

--- Makes every file what it was at the snapshot `id`, after a snapshot called `name` of what is there now, which it returns.
function History.restore(files: VolumeFiles, id: integer, name: string): (Snapshot) | (nil, Failure)
  if files.snapshot ~= nil then return nil, Failure.system(EROFS) end
  local db = files.db
  local before: Snapshot? = nil
  local done, failed = db:transact(function(): (true) | (nil, Failure)
    local there, absent = known(db, id)
    if not there then return nil, absent end
    -- What each file was, read before the changes below keep rows of their own.
    for _, statement in ipairs({
        "CREATE TEMP TABLE file_then AS SELECT id, path, kind, mode, size, modified, changed, target, directory FROM file_was w WHERE w." .. KEPT ..
          " AND w.id <= (SELECT last_file FROM snapshot WHERE id = ?1)",
        "CREATE TEMP TABLE piece_then AS SELECT id, " .. BYTES .. " AS bytes FROM piece_was w WHERE w." .. KEPT:gsub("file_was", "piece_was") ..
          " AND w.id >> 24 <= (SELECT last_file FROM snapshot WHERE id = ?1)",
        "INSERT INTO file_then (id) SELECT id FROM file WHERE path IS NOT NULL AND id > (SELECT last_file FROM snapshot WHERE id = ?1)",
    }) do
      local ran, why = db:run(statement, { id })
      if not ran then return nil, why end
    end
    local taken, take_why = History.take(db, name)
    if taken == nil then return nil, take_why end
    before = taken
    local put, put_why = db:exec(FRESH .. [[
      UPDATE file SET path = NULL, directory = NULL, changed = CASE changed WHEN -1 THEN -1 ELSE (SELECT max(taken) FROM snapshot) END
        WHERE id IN (SELECT id FROM file_then);
      INSERT INTO piece (id, bytes) SELECT r.id << 24 | (p.id & 0xffffff), p.bytes
        FROM fresh r CROSS JOIN piece p ON p.id >= r.was << 24 AND p.id < (r.was + 1) << 24 WHERE p.id NOT IN (SELECT id FROM piece_then);
      INSERT INTO piece (id, bytes) SELECT r.id << 24 | (p.id & 0xffffff), p.bytes
        FROM piece_then p JOIN fresh r ON r.was = p.id >> 24 WHERE p.bytes IS NOT NULL;
      DELETE FROM piece_then WHERE id >> 24 IN (SELECT was FROM fresh);
      UPDATE file_then SET id = (SELECT id FROM fresh WHERE was = file_then.id) WHERE id IN (SELECT was FROM fresh);
      INSERT INTO file (id, kind, mode, modified, changed) SELECT id, kind, mode, modified, changed FROM file_then
        WHERE path IS NOT NULL AND id NOT IN (SELECT id FROM file);
      DELETE FROM piece WHERE id IN (SELECT id FROM piece_then WHERE bytes IS NULL);
      INSERT INTO piece (id, bytes) SELECT id, bytes FROM piece_then
        WHERE bytes IS NOT NULL AND id >> 24 IN (SELECT id FROM file_then WHERE path IS NOT NULL)
        ON CONFLICT (id) DO UPDATE SET bytes = excluded.bytes;
      UPDATE file SET (path, kind, mode, size, modified, changed, target, directory) =
        (SELECT path, kind, mode, size, modified, changed, target, directory FROM file_then t WHERE t.id = file.id)
        WHERE id IN (SELECT id FROM file_then WHERE path IS NOT NULL);
      DROP TABLE file_then;
      DROP TABLE piece_then;
      DROP TABLE together;
      DROP TABLE fresh;
    ]])
    if not put then return nil, put_why end
    local lost, errno = files:claim_all()
    if lost ~= nil then return nil, Failure.of_errno(errno, lost) end
    return true
  end)
  if not done then return nil, failed end
  files:tell({ "/" }, nil)
  return before!
end

--- Makes views of `db` that show the tables `file` and `piece` as they were at the snapshot `id`, with `ending` at the end of
--- their names. Returns nil and a Failure if there is no such snapshot, or if the database refuses them.
local function views_of(db: Files, id: integer, ending: string): (true) | (nil, Failure)
  local there, absent = known(db, id)
  if not there then return nil, absent end
  local columns = "id, path, kind, mode, size, modified, changed, target, directory"
  local views = ([[
    CREATE TEMP VIEW file@ending AS
      SELECT @columns FROM main.file f WHERE f.id <= (SELECT last_file FROM snapshot WHERE id = ?1)
        AND NOT EXISTS (SELECT 1 FROM file_was w WHERE w.id = f.id AND w.snapshot >= ?1)
      UNION ALL SELECT @columns FROM file_was w WHERE w.@kept AND path IS NOT NULL
        AND w.id <= (SELECT last_file FROM snapshot WHERE id = ?1);
    CREATE TEMP VIEW piece@ending AS
      SELECT id, bytes FROM main.piece p WHERE NOT EXISTS (SELECT 1 FROM piece_was w WHERE w.id = p.id AND w.snapshot >= ?1)
      UNION ALL SELECT id, @bytes FROM piece_was w WHERE w.@pieces AND (bytes IS NOT NULL OR block IS NOT NULL);
  ]]):gsub("@(%l+)", { columns = columns, kept = KEPT, pieces = (KEPT:gsub("file_was", "piece_was")), bytes = BYTES, ending = ending }):gsub("%?1", tostring(id))
  return db:exec(views)
end

--- Has the connection `db` show the volume as it was at the snapshot `id`, by the names of the tables of today.
function History.go_back(db: Files, id: integer): (true) | (nil, Failure)
  return views_of(db, id, "")
end

--- How many snapshots were opened by [`History.beside`].
local besides = 0

--- Returns the files of the snapshot `id` of `files`, which the connection of `files` reads: no other connection can open that
--- volume. End with [`History.leave`]. Returns nil and a Failure if there is no such snapshot, or if the database refuses the views.
function History.beside(files: VolumeFiles, id: integer): (VolumeFiles) | (nil, Failure)
  besides = besides + 1
  local ending = "_" .. tostring(besides)
  local made, why = views_of(files.db, id, ending)
  if not made then return nil, why end
  return volume_files.new(files.db, files.device ~ (id << 40), nil, nil, id, nil, ending)
end

--- Removes the views of `files`, which [`History.beside`] returned. Returns nil and a Failure if the database refuses that.
function History.leave(files: VolumeFiles): (true) | (nil, Failure)
  return files.db:exec(("DROP VIEW file%s; DROP VIEW piece%s"):format(files.views, files.views))
end

return History
