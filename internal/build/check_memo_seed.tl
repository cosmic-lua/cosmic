--- The shared check memo ([`internal.build.check_memo`]'s `checks.db`) a fresh clone starts from: the rows main's last
--- push checked, which CI publishes as the file `checks.db.gz` of the one commit at the ref `refs/check-memo/main`
--- (ci.yml, "make the check memo a fresh clone restores"; .github/scripts/check-memo-publish.sh). Not a release asset:
--- the repository's releases are immutable. A clone reads the ref's commit from GitHub's API and downloads the file from
--- raw.githubusercontent.com; no clone or fetch of branches and tags brings the ref. The API answers some 60 asks an
--- hour from one address without a token: hosts behind one address past that start with no memo, and say so. A run of `cosmic fix` over the whole of cosmic's tree that finds no shared file
--- downloads it there before it shares ([`internal.build.tree_checks`]'s `share_checks`), so the tree checks of a new
--- container or clone look most files up rather than check them: some 2 of a cold run's 3.5 minutes on four cores.
---
--- Main's rows are made with the core named by its declarations (`COSMIC_CORE_SALT=declarations`), as a local run
--- names it, and are held under the code that checks, as every shared row is: a clone whose checking code differs from
--- main's finds none of them, and checks as it would have. A row tells a local run alone what a file's check found:
--- CI checks every change again, its rows salted by the core's bytes, so no row of the file decides what lands.
---
--- The download is checked before its rows are put in place: an SQLite file of the one table the memo uses, with the
--- columns it reads, that passes SQLite's quick check, attached for reading alone (every connection's schema is untrusted,
--- cosmic.sqlite). Its rows are copied into a file made with the memo's own CREATE, each stamped as used now, or the first
--- share would age out the rows main made days ago; that file is linked into place only where none is, so a run that
--- seeded or shared first keeps its own. A memo is an optimization: a seed that fails says why on one
--- line and the run checks from cold.
local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local type Failure = require("cosmic.failure")

local record Seed
  --- How the memo is downloaded: [`Http.download`], or a test's.
  type Download = function(url: string, path: string, options: Http.DownloadOptions): (true) | (nil, Failure)

  --- The API URL of the ref whose commit holds main's memo, and the host and file name the memo is downloaded from:
  --- `RAW .. <commit> .. "/" .. FILE`.
  REF: string
  RAW: string
  FILE: string

  --- Downloads main's memo into `path`, the shared file, where there is none: one line that says what it did, or
  --- nil where it did nothing. Nothing on CI (`GITHUB_ACTIONS` is `true`), whose runs check from the rows CI keeps,
  --- or where `COSMIC_CHECK_MEMO_URL` is set empty; that variable names another URL. `environment` is read for the
  --- variables (the process's by default); `download` is a test's.
  seed: function(path: string, environment?: {string: string}, download?: Seed.Download): string?
end

Seed.REF = "https://api.github.com/repos/cosmic-lua/cosmic/git/ref/check-memo/main"
Seed.RAW = "https://raw.githubusercontent.com/cosmic-lua/cosmic/"
Seed.FILE = "checks.db.gz"

--- The most bytes the ref's answer may be: some 400.
local MOST_REF <const> = 64 * 1024

--- The shared rows' table and the columns a run reads, as internal/build/check_memo.tl makes them.
local TABLE <const> = "check_memo_v1"
local COLUMNS <const> = "code,kind,key,value,used_ns"

--- The most bytes the memo may unpack to, and be downloaded as: main's is some 10 MB, 2 MB packed.
local MOST_BYTES <const> = 256 * 1024 * 1024
local MOST_PACKED <const> = 64 * 1024 * 1024

--- How long the download may take: a run waits on it.
local TIMEOUT_NS <const> = Clock.seconds(60)

--- The CREATE of the memo's table, as internal/build/check_memo.tl makes it: the file put in place is made with it, and
--- the downloaded rows are copied in, so no schema of the download's own (a trigger, a constraint, another key) reaches it.
local CREATE <const> = "CREATE TABLE " .. TABLE .. " (code TEXT NOT NULL, kind TEXT NOT NULL, key TEXT NOT NULL, " ..
  "value TEXT NOT NULL, used_ns INTEGER NOT NULL, PRIMARY KEY (code, kind, key)) WITHOUT ROWID"

--- Copies the memo's rows from the SQLite file at `from` into a new file at `to`, made with [`CREATE`], each row stamped
--- used at `now_ns`: nil, or why `from` is no memo. `from` holds the memo's table alone, with its columns, and passes
--- the quick check; only rows whose fields are text are copied.
local function copied(from: string, to: string, now_ns: integer): string?
  -- Made first, empty, readable by its owner alone: SQLite keeps the mode of a file it opens.
  local empty, empty_trouble = Fs.write(to, "", 384)
  if not empty then return tostring(empty_trouble) end
  local db, opened = Sqlite.open(to, { writable = true })
  if db == nil then return tostring(opened) end
  local function closing(why: string?): string?
    local _, _ = db:close()
    return why
  end
  local made, made_trouble = db:exec(CREATE)
  if not made then return closing(tostring(made_trouble)) end
  local attached, attach_trouble = db:run("ATTACH DATABASE ?1 AS seed", { { text = from } })
  if not attached then return closing(tostring(attach_trouble)) end
  local named, named_trouble = db:rows("SELECT type, name FROM seed.sqlite_schema WHERE name NOT LIKE 'sqlite_autoindex_%'")
  if named == nil then return closing(tostring(named_trouble)) end
  if #named ~= 1 or named[1]!:text(1) ~= "table" or named[1]!:text(2) ~= TABLE then
    return closing("it holds more or other than the table " .. TABLE)
  end
  local columns, columns_trouble = db:rows("SELECT group_concat(name) FROM pragma_table_xinfo('" .. TABLE .. "', 'seed')")
  if columns == nil then return closing(tostring(columns_trouble)) end
  if #columns ~= 1 or columns[1]!:text(1) ~= COLUMNS then
    return closing("its table's columns are not " .. COLUMNS)
  end
  local checked, checked_trouble = db:rows("PRAGMA seed.quick_check")
  if checked == nil then return closing(tostring(checked_trouble)) end
  if #checked ~= 1 or checked[1]!:text(1) ~= "ok" then
    return closing("it fails SQLite's quick check")
  end
  local copy, copy_trouble = db:run("INSERT OR IGNORE INTO main." .. TABLE .. " SELECT code, kind, key, value, ?1 FROM seed." ..
      TABLE .. " WHERE typeof(code) = 'text' AND typeof(kind) = 'text' AND typeof(key) = 'text' AND typeof(value) = 'text'",
    { { integer = now_ns } })
  if not copy then return closing(tostring(copy_trouble)) end
  local detached, detach_trouble = db:exec("DETACH DATABASE seed")
  if not detached then return closing(tostring(detach_trouble)) end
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
  local present, _ = Fs.stat(path)
  if present ~= nil then return nil end
  local started = Clock.now_ns()
  -- Names of this process's own: two runs that seed at once share no file before one is put in place.
  local own = path .. ".seed-" .. tostring(Proc.pid())
  local packed = own .. ".gz"
  local unpacked = own .. ".download"
  local made = own .. ".db"
  local ref = own .. ".ref"
  local function cleaned()
    for _, file in ipairs({ ref, packed, unpacked, made, made .. "-journal" }) do
      local _, _ = Fs.remove(file)
    end
  end
  local function failed(why: string): string
    cleaned()
    return "fix: the tree checks start from no memo: main's (" .. (url or Seed.REF) .. ") " .. why ..
      " (COSMIC_CHECK_MEMO_URL= turns the download off)"
  end
  -- `classical`: GitHub's hosts may offer no hybrid ML-KEM key exchange, and the memo is public, and decides
  -- nothing that lands (see above).
  local options: Http.DownloadOptions = { timeout_ns = TIMEOUT_NS, classical = true }
  if url == nil then
    local found, found_trouble = (download or Http.download)(Seed.REF, ref, options)
    if not found then return failed("has no commit: " .. tostring(found_trouble)) end
    local answer, _ = Fs.read(ref)
    -- The ref's one object: {"ref": ..., "object": {"sha": <hex>, "type": "commit", ...}}.
    local commit = if answer ~= nil and #answer <= MOST_REF then answer:match('"sha"%s*:%s*"(%x+)"') else nil end
    if commit == nil or (#commit ~= 40 and #commit ~= 64) then
      return failed("has no commit: the ref's answer names none")
    end
    url = Seed.RAW .. commit .. "/" .. Seed.FILE
  end
  local from = assert(url)
  local got, got_trouble = (download or Http.download)(from, packed, options)
  if not got then return failed("did not download: " .. tostring(got_trouble)) end
  local size, _ = Fs.stat(packed)
  if size == nil or size.size > MOST_PACKED then
    return failed("is over " .. String.counted(MOST_PACKED, "byte"))
  end
  local bytes, read_trouble = Fs.read(packed)
  if bytes == nil then return failed("did not read: " .. tostring(read_trouble)) end
  local text, decode_trouble = Compress.decode("gzip", bytes, { max_bytes = MOST_BYTES })
  if text == nil then return failed("did not unpack: " .. tostring(decode_trouble)) end
  local written, write_trouble = Fs.write(unpacked, text, 384)
  if not written then return failed("was not written: " .. tostring(write_trouble)) end
  local why = copied(unpacked, made, Clock.now_ns())
  if why ~= nil then return failed("is refused: " .. why) end
  -- Put in place only where no file is: a run that seeded first, or shared, may hold it open already.
  local linked, link_trouble, link_errno = sys.link(made, path)
  if not linked then
    if link_errno == sys.EEXIST then
      cleaned()
      return nil
    end
    return failed("was not put in place: " .. tostring(link_trouble))
  end
  cleaned()
  return ("fix: the tree checks start from main's memo (%s), downloaded in %.1f s"):format(String.counted(#text, "byte"),
    (Clock.now_ns() - started) / 1e9)
end

return Seed
