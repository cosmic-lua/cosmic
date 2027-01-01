--- Entries that a service keeps ([`cosmic.service.collection`]).

local Clock = require("cosmic.clock")
local Collection = require("cosmic.service.collection")
local Directory = require("cosmic.directory")
local Entries = require("cosmic.service.entries")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- Runs `body` with a collection at the path that it is given. In an entry, `ctl` has the id and takes `add TEXT`,
--- `state TEXT`, `use`, `archive` and `delete`, and `log` is the log. `made` has the ids whose files were asked for.
local function served(tmp: string, body: function(string, {string: boolean}))
  Poll.run(function()
    local made: mut {string: boolean} = {}
    local kept = assert(Collection.open(tmp .. "/deep/kept.db", function(entry: Collection.Entry): {string: Service.At}
      made[entry.id] = true
      return {
        log = Service.file(entry:file()),
        event = Service.file(entry:event("log")),
        files = entry:files(),
        ctl = Service.control(function(): string return entry.id .. "\n" .. entry.state .. "\n" end,
          {
            add = function(value: string): (true) | (nil, Failure) return entry:append(value) end,
            state = function(value: string): (true) | (nil, Failure) return entry:save(value) end,
            use = function(_: string): (true) | (nil, Failure) return entry:use() end,
            delete = function(_: string): (true) | (nil, Failure) return entry:delete() end,
            archive = function(_: string): (true) | (nil, Failure) return entry:archive() end,
          }),
      }
    end))
    local files <close> = assert(Directory.serve(tmp .. "/c", kept.at))
    body(tmp .. "/c", made)
    files:close()
    assert(kept.close())
  end)
end

local function begun(at: string): string
  return assert(Fs.read(at .. "/clone")):match("^%w+")!
end

--- Reads at most `count` bytes from the offset `at` of a log.
local function piece(path: string, at: integer, count: integer): string
  local file <close> = assert(Fs.open_read(path))
  return assert(sys.pread(file.fd, count, at))
end

local function test_an_entry_is_there_again_with_the_same_bytes(tmp: string)
  local id = ""
  served(tmp, function(at: string, _: {string: boolean})
    id = begun(at)
    assert(#id == 8 and id:find("^%l") ~= nil and id:find("%d") ~= nil, id)
    assert(Fs.append(at .. "/" .. id .. "/ctl", "add one\nadd two\nadd three\nstate s\n"))
    assert(piece(at .. "/" .. id .. "/log", 0, 100) == "onetwothree")
  end)
  served(tmp, function(at: string, _: {string: boolean})
    assert(Fs.read(at .. "/" .. id .. "/ctl") == id .. "\ns\n")
    assert(piece(at .. "/" .. id .. "/log", 0, 100) == "onetwothree")
    assert(piece(at .. "/" .. id .. "/log", 2, 3) == "etw")
    assert(piece(at .. "/" .. id .. "/log", 6, 2) == "th")
    assert(Fs.append(at .. "/" .. id .. "/ctl", "add four\n"))
    assert(piece(at .. "/" .. id .. "/log", 8, 100) == "reefour")
    assert(Fs.stat(at .. "/none1") == nil)
  end)
end

local function test_a_log_ends_and_event_waits(tmp: string)
  served(tmp, function(at: string, _: {string: boolean})
    local entry = at .. "/" .. begun(at)
    local late = ""
    local reader = Poll.spawn(function() late = piece(entry .. "/event", 0, 100) end)
    assert(Clock.sleep(Clock.ms(10)))
    assert(late == "" and not reader:has_ended())
    assert(Fs.append(entry .. "/ctl", "add now\n"))
    assert(reader:join())
    assert(late == '{"file":"log","size":3}\n', late)
    assert(Fs.read(entry .. "/log") == "now", "it ends")
    assert(assert(Fs.stat(entry .. "/log")).size == 3)
    assert(piece(entry .. "/log", 3, 100) == "")
  end)
end

local function test_a_listing_reads_no_entry(tmp: string)
  local ids: mut {string} = {}
  served(tmp, function(at: string, _: {string: boolean})
    for _ = 1, 3 do
      local id = begun(at)
      assert(Fs.append(at .. "/" .. id .. "/ctl", "state s\n"))
      ids[#ids + 1] = id
    end
  end)
  served(tmp, function(at: string, made: {string: boolean})
    assert(#assert(Fs.list(at)) == 6, "the entries, clone, archive and event")
    assert(assert(Fs.stat(at .. "/" .. ids[1]!)).kind == "dir")
    assert(next(made) == nil, "a listing asked for the files of an entry")
    assert(table.concat(assert(Fs.list(at .. "/" .. ids[1]!)), " ") == "ctl event files log")
  end)
end

local function test_an_entry_is_kept_from_its_first_change_on(tmp: string)
  local read, changed = "", ""
  served(tmp, function(at: string, _: {string: boolean})
    read, changed = begun(at), begun(at)
    assert(#assert(Fs.list(at)) == 3, "one that nobody changed is not listed")
    assert(Fs.read(at .. "/" .. read .. "/ctl") == read .. "\n\n", "but it is there")
    assert(Fs.stat(at .. "/archive/" .. read) == nil)
    local before = Clock.now_ns() // 1000000000
    assert(Fs.append(at .. "/" .. changed .. "/ctl", "add x\nuse\n"))
    assert(#assert(Fs.list(at)) == 4)
    local folder = assert(Fs.stat(at .. "/" .. changed))
    assert(folder.mtime >= before and folder.mtime <= before + 60, tostring(folder.mtime))
    assert((assert(Fs.stat(at .. "/" .. changed .. "/log")).mode & 0x1ff) == 0x124)
    assert((assert(Fs.stat(at .. "/" .. changed .. "/ctl")).mode & 0x1ff) == 0x180)
  end)
  do
    local db <close> = assert(Sqlite.open(tmp .. "/deep/kept.db", { writable = true }))
    assert(db:exec("UPDATE entries SET used = 1000000000000000000"))
    assert(db:exec("UPDATE pieces SET made = 1100000000000000000"))
  end
  served(tmp, function(at: string, _: {string: boolean})
    assert(Fs.stat(at .. "/" .. read) == nil)
    assert(assert(Fs.stat(at .. "/" .. changed)).mtime == 1000000000, "the time of its last use")
    local log = at .. "/" .. changed .. "/log"
    assert(assert(Fs.stat(log)).mtime == 1100000000, "the time that the log grew")
    assert(Fs.append(at .. "/" .. changed .. "/ctl", "add more\n"))
    assert(assert(Fs.stat(log)).mtime > 1100000000)
  end)
end

local function test_a_deleted_entry_is_gone(tmp: string)
  served(tmp, function(at: string, _: {string: boolean})
    local id, other = begun(at), begun(at)
    local entry = at .. "/" .. id
    assert(Fs.append(entry .. "/ctl", "add one\n"))
    assert(Fs.append(at .. "/" .. other .. "/ctl", "add two\n"))
    local all = ""
    local reader = Poll.spawn(function() all = assert(Fs.read(entry .. "/event")) end)
    local ctl = assert(sys.open(entry .. "/ctl", sys.O_WRONLY))
    assert(Clock.sleep(Clock.ms(10)))
    assert(not reader:has_ended())
    assert(Fs.append(entry .. "/ctl", "delete\n"))
    assert(reader:join())
    assert(all == "", all)
    assert(Fs.stat(entry) == nil)
    local wrote, why = sys.write(ctl, "add more\n")
    local _, _ = sys.close(ctl)
    assert(wrote == nil and tostring(why):find("was deleted", 1, true) ~= nil, tostring(why))
    assert(Fs.read(at .. "/" .. other .. "/log") == "two")
  end)
  local db <close> = assert(Sqlite.open(tmp .. "/deep/kept.db"))
  local left = assert(db:map("SELECT count(*) FROM entries UNION ALL SELECT count(*) FROM pieces", {}, function(row: Sqlite.Row): string
    return tostring(row:integer(1))
  end))
  assert(table.concat(left, " ") == "1 1", table.concat(left, " "))
end

local function test_a_database_of_the_first_schema_is_opened(tmp: string)
  assert(Fs.mkdirs(tmp .. "/deep"))
  do
    local db <close> = assert(Sqlite.open(tmp .. "/deep/kept.db", { writable = true }))
    assert(db:exec([[CREATE TABLE entries (id TEXT PRIMARY KEY, made INTEGER NOT NULL, used INTEGER NOT NULL,
        archived INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL DEFAULT '');
      CREATE INDEX entries_listed ON entries (archived, made);
      CREATE TABLE pieces (entry TEXT NOT NULL REFERENCES entries (id), at INTEGER NOT NULL, bytes BLOB NOT NULL,
        PRIMARY KEY (entry, at));
      INSERT INTO entries (id, made, used) VALUES ('abc1defg', 5, 1000000000000000000);
      INSERT INTO pieces VALUES ('abc1defg', 0, 'old');
      PRAGMA user_version = 1;]]))
  end
  served(tmp, function(at: string, _: {string: boolean})
    assert(Fs.read(at .. "/abc1defg/log") == "old")
    assert(assert(Fs.stat(at .. "/abc1defg/log")).mtime == 1000000000)
  end)
end

local function test_the_archive_keeps_an_entry_out_of_the_listing(tmp: string)
  local id = ""
  served(tmp, function(at: string, _: {string: boolean})
    id = begun(at)
    assert(Fs.append(at .. "/" .. id .. "/ctl", "add kept\narchive\n"))
  end)
  served(tmp, function(at: string, _: {string: boolean})
    assert(table.concat(assert(Fs.list(at)), " ") == "archive clone event")
    assert(table.concat(assert(Fs.list(at .. "/archive")), " ") == id)
    assert(piece(at .. "/" .. id .. "/log", 0, 100) == "kept", "a path to it still works")
    assert(piece(at .. "/archive/" .. id .. "/log", 0, 100) == "kept")
    assert(Fs.append(at .. "/" .. id .. "/ctl", "use\n"))
    assert(#assert(Fs.list(at .. "/archive")) == 0)
    assert(#assert(Fs.list(at)) == 4)
  end)
end

local function test_another_database_is_refused(tmp: string)
  do
    local db <close> = assert(Sqlite.open(tmp .. "/other.db", { writable = true }))
    assert(db:exec("CREATE TABLE t (a)"))
  end
  Poll.run(function()
    local none, why = Collection.open(tmp .. "/other.db", function(_: Collection.Entry): {string: Service.At}
      return {}
    end)
    assert(none == nil, tostring(why))
  end)
end

local function test_an_entry_takes_files(tmp: string)
  local id = ""
  served(tmp, function(at: string, _: {string: boolean})
    id = begun(at)
    local files = at .. "/" .. id .. "/files"
    assert(#assert(Fs.list(files)) == 0)
    local none, why = Fs.read(files .. "/b.png")
    assert(none == nil and why.errno == sys.ENOENT, tostring(why))
    assert(Fs.write(files .. "/b.png", "old"))
    assert(Fs.write(files .. "/b.png", "\0b\255"))
    assert(Fs.write(files .. "/a b", ""))
  end)
  served(tmp, function(at: string, _: {string: boolean})
    local files = at .. "/" .. id .. "/files"
    assert(table.concat(assert(Fs.list(files)), ",") == "a b,b.png")
    assert(Fs.read(files .. "/b.png") == "\0b\255" and Fs.read(files .. "/a b") == "")
    assert(Fs.append(at .. "/" .. id .. "/ctl", "delete\n"))
    assert(Fs.stat(files) == nil)
  end)
end

--- A file of an entry learns who asks, also as it makes the entry.
local function test_a_file_learns_who_asks(tmp: string)
  Poll.run(function()
    local asked: mut {string} = {}
    local kept = assert(Collection.open(tmp .. "/kept.db", function(entry: Collection.Entry): {string: Service.At}
      return { ctl = function(_: string, user: string): Directory.File?
        return { open = function(_: Directory.How): Directory.Open
          asked[#asked + 1] = user
          assert(entry:append("x"))
          return { read = function(_: integer, _: integer): string return entry.id end }
        end }
      end }
    end))
    local how: Directory.How = { reads = true, writes = false, appends = false, empties = false }
    local made = assert(assert(assert(kept.at("clone", "ann")).open)(how))
    local id = assert(assert(made.read)(0, 100))
    local _ = assert(assert(assert(kept.at(id .. "/ctl", "bob")).open)(how))
    assert(table.concat(asked, " ") == "ann bob", table.concat(asked, " "))
    assert(kept.close())
  end)
end

local function test_its_entries_are_as_in_each_service(tmp: string)
  served(tmp, function(at: string, _: {string: boolean})
    Entries.check(at, { text = "state s\n", closes = "archive" })
  end)
end

local function test_event_tells_each_change(tmp: string)
  served(tmp, function(at: string, _: {string: boolean})
    local event <close> = assert(Fs.open_read(at .. "/event"))
    local id = begun(at)
    local ctl = at .. "/" .. id .. "/ctl"
    local function tells(op: string)
      local line = event:read(200)
      assert(line == ('{"id":"%s","op":"%s"}\n'):format(id, op), tostring(line))
    end
    assert(Fs.append(ctl, "state s\n"))
    tells("new")
    assert(Fs.append(ctl, "state t\narchive\n"))
    tells("closed")
    assert(Fs.append(ctl, "use\n"))
    tells("open")
    assert(Fs.append(ctl, "archive\n"))
    tells("closed")
    assert(sys.rmdir(at .. "/archive/" .. id))
    tells("del")
    assert(Fs.stat(at .. "/" .. id) == nil and #assert(Fs.list(at .. "/archive")) == 0)
  end)
end
