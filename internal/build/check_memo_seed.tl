--- The shared check memo ([`internal.build.check_memo`]'s `checks.db`) a fresh clone starts from: the rows main's last
--- push checked, which CI publishes as the asset `checks.db.gz` of the release tagged `check-memo` (ci.yml, "make the
--- check memo a fresh clone restores"). A run of `cosmic fix` over the whole of cosmic's tree that finds no shared file
--- downloads it there before it shares ([`internal.build.tree_checks`]'s `share_checks`), so the tree checks of a new
--- container or clone look most files up rather than check them: some 2 of a cold run's 3.5 minutes on four cores.
---
--- Main's rows are made with the core named by its declarations (`COSMIC_CORE_SALT=declarations`), as a local run
--- names it, and are held under the code that checks, as every shared row is: a clone whose checking code differs from
--- main's finds none of them, and checks as it would have. A row tells a local run alone what a file's check found:
--- CI checks every change again, its rows salted by the core's bytes, so no row of the file decides what lands.
---
--- The file is checked before it is put in place: an SQLite file of the one table the memo uses, with the columns it
--- reads, that passes SQLite's quick check, opened with its schema untrusted. Every row is stamped as used now, or the
--- first share would age out the rows main made days ago. A memo is an optimization: a seed that fails says why on one
--- line and the run checks from cold.
local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local type Failure = require("cosmic.failure")

local record Seed
  --- How the memo is downloaded: [`Http.download`], or a test's.
  type Download = function(url: string, path: string, options: Http.DownloadOptions): (true) | (nil, Failure)

  --- Where main's memo is published.
  URL: string

  --- Downloads main's memo into `path`, the shared file, where there is none: one line that says what it did, or
  --- nil where it did nothing. Nothing on CI (`GITHUB_ACTIONS` is `true`), whose runs check from the rows CI keeps,
  --- or where `COSMIC_CHECK_MEMO_URL` is set empty; that variable names another URL. `environment` is read for the
  --- variables (the process's by default); `download` is a test's.
  seed: function(path: string, environment?: {string: string}, download?: Seed.Download): string?
end

Seed.URL = "https://github.com/cosmic-lua/cosmic/releases/download/check-memo/checks.db.gz"

--- The shared rows' table and the columns a run reads, as internal/build/check_memo.tl makes them.
local TABLE <const> = "check_memo_v1"
local COLUMNS <const> = "code,kind,key,value,used_ns"

--- The most bytes the memo may unpack to: main's is some 15 MB.
local MOST_BYTES <const> = 256 * 1024 * 1024

--- How long the download may take: a run waits on it.
local TIMEOUT_NS <const> = Clock.seconds(60)

--- Why the SQLite file at `path` is no memo to share, or nil where it is one: it holds the memo's table alone, with
--- its columns, and passes the quick check. Every row is stamped used at `now_ns`.
local function refusal(path: string, now_ns: integer): string?
  local db, opened = Sqlite.open(path, { writable = true })
  if db == nil then return tostring(opened) end
  local function closing(why: string?): string?
    local _, _ = db:close()
    return why
  end
  -- A schema of the file's own is not run: no trigger, view or default of its may call a function.
  local untrusted, untrusted_trouble = db:exec("PRAGMA trusted_schema = OFF")
  if not untrusted then return closing(tostring(untrusted_trouble)) end
  local named, named_trouble = db:rows("SELECT type, name FROM sqlite_schema WHERE name NOT LIKE 'sqlite_autoindex_%'")
  if named == nil then return closing(tostring(named_trouble)) end
  if #named ~= 1 or named[1]!:text(1) ~= "table" or named[1]!:text(2) ~= TABLE then
    return closing("it holds more or other than the table " .. TABLE)
  end
  local columns, columns_trouble = db:rows("SELECT group_concat(name) FROM pragma_table_info('" .. TABLE .. "')")
  if columns == nil then return closing(tostring(columns_trouble)) end
  if #columns ~= 1 or columns[1]!:text(1) ~= COLUMNS then
    return closing("its table's columns are not " .. COLUMNS)
  end
  local checked, checked_trouble = db:rows("PRAGMA quick_check")
  if checked == nil then return closing(tostring(checked_trouble)) end
  if #checked ~= 1 or checked[1]!:text(1) ~= "ok" then
    return closing("it fails SQLite's quick check")
  end
  local stamped, stamped_trouble = db:run("UPDATE " .. TABLE .. " SET used_ns = ?1", { { integer = now_ns } })
  if not stamped then return closing(tostring(stamped_trouble)) end
  local closed, close_trouble = db:close()
  if not closed then return tostring(close_trouble) end
  return nil
end

function Seed.seed(path: string, environment?: {string: string}, download?: Seed.Download): string?
  local function get(name: string): string?
    if environment ~= nil then return environment[name] end
    return Env.get(name)
  end
  local url = get("COSMIC_CHECK_MEMO_URL")
  if url == "" or (url == nil and get("GITHUB_ACTIONS") == "true") then return nil end
  url = url or Seed.URL
  local present, _ = Fs.stat(path)
  if present ~= nil then return nil end
  local started = Clock.now_ns()
  local packed = path .. ".seed.gz"
  local unpacked = path .. ".seed"
  local function failed(why: string): string
    local _, _ = Fs.remove(packed)
    local _, _ = Fs.remove(unpacked)
    return "fix: the tree checks start from no memo: main's (" .. url .. ") " .. why ..
      " (COSMIC_CHECK_MEMO_URL= turns the download off)"
  end
  -- `classical`: GitHub's release hosts may offer no hybrid ML-KEM key exchange, and the memo is public, and decides
  -- nothing that lands (see above).
  local got, got_trouble = (download or Http.download)(url, packed, { timeout_ns = TIMEOUT_NS, classical = true })
  if not got then return failed("did not download: " .. tostring(got_trouble)) end
  local bytes, read_trouble = Fs.read(packed)
  if bytes == nil then return failed("did not read: " .. tostring(read_trouble)) end
  local text, decode_trouble = Compress.decode("gzip", bytes, { max_bytes = MOST_BYTES })
  if text == nil then return failed("did not unpack: " .. tostring(decode_trouble)) end
  local written, write_trouble = Fs.write(unpacked, text, 384)
  if not written then return failed("was not written: " .. tostring(write_trouble)) end
  local _, _ = Fs.remove(packed)
  local why = refusal(unpacked, Clock.now_ns())
  if why ~= nil then return failed("is refused: " .. why) end
  local moved, move_trouble = Fs.rename(unpacked, path)
  if not moved then return failed("was not put in place: " .. tostring(move_trouble)) end
  return ("fix: the tree checks start from main's memo (%s), downloaded in %.1f s"):format(String.counted(#text, "byte"),
    (Clock.now_ns() - started) / 1e9)
end

return Seed
