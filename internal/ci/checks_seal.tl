--- Seals the tree checks memo produced by a push to main before saving it (ci.yml's "save the tree checks' memo") for
--- later pull requests and trains to restore. The memo holds the shared rows of internal/build/check_memo.tl (table
--- `check_memo_v1`) in `checks.db` inside the cache directory. The format check writes those rows in write-ahead mode
--- and exits with them still in the adjacent `-wal` file, which the cache does not include.
---
--- Sealing drops rows the run did not write or use (those stamped before SINCE, in Unix seconds; every row a
--- fresh-tree run used was written or used at or after SINCE). It then folds the remaining rows into the database
--- file and switches to a single-file journal (`journal_mode = DELETE`), keeping it small enough to store per commit.
--- A file with no rows or without `check_memo_v1` is refused: saving it would make it the newest cache, and later
--- runs would check from cold.
local Descriptor = require("internal.ci.descriptor")
local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local Sqlite = require("cosmic.sqlite")

local record ChecksSeal
  --- The result of sealing: exit code, standard output, and diagnostics.
  record Said
    code: integer
    out: string
    err: string
  end
end

--- The shared rows' table, as internal/build/check_memo.tl names it.
local TABLE <const> = "check_memo_v1"

--- Seals the memo at `path`, keeping rows used at or after `since_s` (or all rows if `since_s` is nil). Returns exit
--- code 0 on success, 1 if the file is not a usable memo, or 2 if `path` is not absolute.
function ChecksSeal.seal(path: string, since_s?: integer): ChecksSeal.Said
  if path:sub(1, 1) ~= "/" or path:find("\0", 1, true) ~= nil then
    return { code = 2, out = "", err = "checks-seal: PATH must be an absolute path\n" }
  end
  local present, _ = Fs.stat(path)
  if present == nil then
    return { code = 1, out = "", err = "checks-seal: " .. path .. ": no memo to seal\n" }
  end
  local db, opened = Sqlite.open(path, { writable = true })
  if db == nil then
    return { code = 1, out = "", err = "checks-seal: " .. path .. ": " .. opened.message .. "\n" }
  end
  local function refused(why: string): ChecksSeal.Said
    local _, _ = db:close()
    return { code = 1, out = "", err = "checks-seal: " .. path .. ": " .. why .. "\n" }
  end
  local named, named_trouble = db:rows("SELECT name FROM sqlite_schema WHERE type = 'table' AND name = ?1",
    { { text = TABLE } })
  if named == nil then return refused(tostring(named_trouble)) end
  if #named == 0 then return refused("no table " .. TABLE) end
  if since_s ~= nil then
    local dropped, dropped_trouble = db:run("DELETE FROM " .. TABLE .. " WHERE used_ns < ?1",
      { { integer = since_s * 1000000000 } })
    if not dropped then return refused(tostring(dropped_trouble)) end
  end
  local counted, counted_trouble = db:rows("SELECT count(*) FROM " .. TABLE)
  if counted == nil then return refused(tostring(counted_trouble)) end
  local first = counted[1]
  local rows = if first ~= nil then first:integer(1) else 0 end
  if rows == 0 then return refused("no rows used by the run") end
  for _, sql in ipairs({ "VACUUM", "PRAGMA wal_checkpoint(TRUNCATE)", "PRAGMA journal_mode = DELETE" }) do
    local ok, why = db:exec(sql)
    if not ok then return refused(sql .. ": " .. tostring(why)) end
  end
  local closed, close_trouble = db:close()
  if not closed then
    return { code = 1, out = "", err = "checks-seal: " .. path .. ": " .. tostring(close_trouble) .. "\n" }
  end
  local stat, _ = Fs.stat(path)
  local bytes = if stat ~= nil then stat.size else 0 end
  return { code = 0, out = "checks-seal: " .. path .. ": " .. String.counted(rows, "row") .. ", " ..
      String.counted(bytes, "byte") .. "\n", err = "" }
end

--- Runs `cosmic-ci checks-seal PATH [SINCE]`.
function ChecksSeal.command(argv: {string}): integer
  local since: integer? = nil
  local given = argv[2]
  if given ~= nil then
    since = math.tointeger(tonumber(given))
    if since == nil or since < 0 then
      local _, _ = Descriptor.put(Descriptor.stderr, "checks-seal: SINCE must be Unix seconds\n")
      return 2
    end
  end
  local said = ChecksSeal.seal(argv[1] or "", since)
  if said.out ~= "" then local _, _ = Descriptor.put(Descriptor.stdout, said.out) end
  if said.err ~= "" then local _, _ = Descriptor.put(Descriptor.stderr, said.err) end
  return said.code
end

return ChecksSeal
