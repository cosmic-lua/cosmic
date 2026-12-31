--- Entries that a service keeps ([`cosmic.service.collection`]).

local Clock = require("cosmic.clock")
local Collection = require("cosmic.service.collection")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- Runs `body` with a collection at the path that it is given. In an entry, `ctl` has the id and takes `add TEXT`,
--- `state TEXT`, `use` and `archive`, and `log` is the log. `made` has the ids whose files were asked for.
local function served(tmp: string, body: function(string, {string: boolean}))
  Poll.run(function()
    local made: mut {string: boolean} = {}
    local kept = assert(Collection.open(tmp .. "/deep/kept.db", { "ctl" }, function(entry: Collection.Entry): {string: Service.At}
      made[entry.id] = true
      return {
        log = Service.file(entry:file()),
        follow = Service.file(entry:follow()),
        ctl = Service.control(function(): string return entry.id .. " " .. entry.state end,
          function(name: string, value: string): (true) | (nil, Failure)
            if name == "add" then return entry:append(value) end
            if name == "state" then return entry:save(value) end
            if name == "use" then return entry:use() end
            return entry:archive()
          end),
      }
    end))
    local files <close> = assert(Directory.serve(tmp .. "/c", kept.at))
    body(tmp .. "/c", made)
    files:close()
    assert(kept.close())
  end)
end

local function begun(at: string): string
  return assert(Fs.read(at .. "/new/ctl")):match("^%w+")!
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
    assert(Fs.read(at .. "/" .. id .. "/ctl") == id .. " s")
    assert(piece(at .. "/" .. id .. "/log", 0, 100) == "onetwothree")
    assert(piece(at .. "/" .. id .. "/log", 2, 3) == "etw")
    assert(piece(at .. "/" .. id .. "/log", 6, 2) == "th")
    assert(Fs.append(at .. "/" .. id .. "/ctl", "add four\n"))
    assert(piece(at .. "/" .. id .. "/log", 8, 100) == "reefour")
    assert(Fs.stat(at .. "/none1") == nil)
  end)
end

local function test_a_log_ends_and_its_follow_waits(tmp: string)
  served(tmp, function(at: string, _: {string: boolean})
    local entry = at .. "/" .. begun(at)
    local late = ""
    local reader = Poll.spawn(function() late = piece(entry .. "/follow", 0, 100) end)
    assert(Clock.sleep(Clock.ms(10)))
    assert(late == "" and not reader:has_ended())
    assert(Fs.append(entry .. "/ctl", "add now\n"))
    assert(reader:join())
    assert(late == "now", late)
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
      ids[#ids + 1] = id
    end
  end)
  served(tmp, function(at: string, made: {string: boolean})
    assert(#assert(Fs.list(at)) == 5, "the entries, new and archive")
    assert(assert(Fs.stat(at .. "/" .. ids[1]!)).kind == "dir")
    assert(next(made) == nil, "a listing asked for the files of an entry")
    assert(table.concat(assert(Fs.list(at .. "/" .. ids[1]!)), " ") == "ctl log", "follow is there, and not listed")
  end)
end

local function test_the_archive_keeps_an_entry_out_of_the_listing(tmp: string)
  local id = ""
  served(tmp, function(at: string, _: {string: boolean})
    id = begun(at)
    assert(Fs.append(at .. "/" .. id .. "/ctl", "add kept\narchive\n"))
  end)
  served(tmp, function(at: string, _: {string: boolean})
    assert(table.concat(assert(Fs.list(at)), " ") == "archive new")
    assert(table.concat(assert(Fs.list(at .. "/archive")), " ") == id)
    assert(piece(at .. "/" .. id .. "/log", 0, 100) == "kept", "a path to it still works")
    assert(piece(at .. "/archive/" .. id .. "/log", 0, 100) == "kept")
    assert(Fs.append(at .. "/" .. id .. "/ctl", "use\n"))
    assert(#assert(Fs.list(at .. "/archive")) == 0)
    assert(#assert(Fs.list(at)) == 3)
  end)
end

local function test_another_database_is_refused(tmp: string)
  do
    local db <close> = assert(Sqlite.open(tmp .. "/other.db", { writable = true }))
    assert(db:exec("CREATE TABLE t (a)"))
  end
  Poll.run(function()
    local none, why = Collection.open(tmp .. "/other.db", {}, function(_: Collection.Entry): {string: Service.At}
      return {}
    end)
    assert(none == nil, tostring(why))
  end)
end
