--- What [`internal.build.disk_fixture`] says a loss of power leaves, of the ways [`cosmic.fs`] writes a file.

local Disk = require("internal.build.disk_fixture")
local Fs = require("cosmic.fs")
local Rand = require("cosmic.rand")
local testing = require("internal.cosmic.testing")
local type Fuzz = require("cosmic.fuzz")

--- A source of `rng`'s draws.
local function drawing(rng: Rand.Source): Fuzz.Source
  return { int = function(_self: Fuzz.Source, min: integer, max: integer): integer
    return rng:int(min, max)
  end }
end

--- What `path` may hold after each of 200 losses of power at change `last` of `disk`, sorted: "-" where it is not there.
local function left(disk: Disk.Record, tmp: string, last: integer): {string}
  local rng = Rand.new(7)
  local seen: mut {string: boolean} = {}
  for i = 1, 200 do
    local into = ("%s/left%d.%d"):format(tmp, last, i)
    disk:after_power_loss(into, last, drawing(rng))
    local text, _ = Fs.read(into .. "/f")
    seen[text or "-"] = true
  end
  local out: mut {string} = {}
  for text in pairs(seen) do
    out[#out + 1] = text
  end
  table.sort(out)
  return out
end

local function same(got: {string}, want: {string})
  assert(table.concat(got, "|") == table.concat(want, "|"), table.concat(got, "|"))
end

local function test_a_file_moved_into_place_unsynced_may_be_empty(tmp: string)
  assert(Fs.mkdirs(tmp .. "/live"))
  assert(Fs.write(tmp .. "/live/f", "old"))
  local disk <close> = Disk.record(tmp .. "/live")
  assert(Fs.write(tmp .. "/live/f", "new"))
  same(left(disk, tmp, 0), { "old" })
  same(left(disk, tmp, disk:count()), { "", "\0\0\0", "new", "old" })
end

local function test_a_file_synced_before_its_move_is_whole(tmp: string)
  assert(Fs.mkdirs(tmp .. "/live"))
  assert(Fs.write(tmp .. "/live/f", "old"))
  local disk <close> = Disk.record(tmp .. "/live")
  local file <close> = assert(Fs.open_write(tmp .. "/live/g"))
  assert(file:write("new"))
  assert(file:sync())
  assert(Fs.rename(tmp .. "/live/g", tmp .. "/live/f"))
  for last = 0, disk:count() - 1 do
    same(left(disk, tmp, last), { "old" })
  end
  -- The move itself may be lost until the directory is synced.
  same(left(disk, tmp, disk:count()), { "new", "old" })
  assert(Fs.sync_dir(tmp .. "/live"))
  same(left(disk, tmp, disk:count()), { "new" })
end

local function test_a_saved_file_is_there_whole(tmp: string)
  assert(Fs.mkdirs(tmp .. "/live"))
  local disk <close> = Disk.record(tmp .. "/live")
  assert(Fs.save(tmp .. "/live/f", "one"))
  same(left(disk, tmp, disk:count()), { "one" })
  assert(Fs.save(tmp .. "/live/f", "two"))
  same(left(disk, tmp, disk:count()), { "two" })
end

local function test_a_new_file_is_whole_or_not_there(tmp: string)
  assert(Fs.mkdirs(tmp .. "/live"))
  local disk <close> = Disk.record(tmp .. "/live")
  assert(Fs.write_new(tmp .. "/live/f", "key"))
  for last = 0, disk:count() - 1 do
    for _, text in ipairs(left(disk, tmp, last)) do
      assert(text == "-" or text == "key", text)
    end
  end
  same(left(disk, tmp, disk:count()), { "key" })
end

local function test_an_unsynced_disk_makes_no_sync_and_still_records_it(tmp: string)
  assert(Fs.mkdirs(tmp .. "/live"))
  local real = 0
  local fsync = testing.swap_call("fsync", function(_fd: integer): (true) | (false, string, integer)
    real = real + 1
    return true
  end)
  do
    local _unsynced <close> = Disk.unsynced()
    local disk <close> = Disk.record(tmp .. "/live")
    assert(Fs.save(tmp .. "/live/f", "kept"))
    same(left(disk, tmp, disk:count()), { "kept" })
  end
  assert(real == 0, tostring(real) .. " syncs were made")
  assert(Fs.save(tmp .. "/live/f", "last"))
  local _ = testing.swap_call("fsync", fsync)
  assert(real > 0, "the system's own call is back")
end
