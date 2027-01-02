--- [`cosmic.volume`]: the files, directories and links of a mounted volume, through cosmic.fs and cosmic.sys.
--- ./volume_fuzz_test.tl holds the calls to those of a real directory.

local Defer = require("cosmic.defer")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Hash = require("cosmic.hash")
local Socket = require("internal.cosmic.socket")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")
local volume_files = require("internal.cosmic.volume_files")
local Volume = require("cosmic.volume")

--- A volume in memory at `directory`.
local function mounted(directory: string): Volume.Open
  local volume = assert(Volume.memory())
  assert(volume:mount(directory))
  return volume
end

local function names(directory: string): string
  return table.concat(assert(Fs.list(directory)), " ")
end

local function read(path: string): string
  return (assert(Fs.read(path)))
end

--- A program opens a volume that another is writing in, and reads it as it was.
local function test_a_volume_opens_while_another_program_writes(tmp: string)
  local path = tmp .. "/v.db"
  assert(assert(Volume.open(path)):close())
  local writer <close> = assert(Sqlite.open(path, { writable = true }))
  assert(writer:exec("BEGIN IMMEDIATE"))
  local volume <close> = assert(Volume.open(path))
  assert(volume:mount(tmp .. "/v"))
  assert(assert(Fs.stat(tmp .. "/v")).kind == "dir")
  assert(writer:exec("ROLLBACK"))
end

--- A new volume has its tables in its log, which takes fewer syncs than a journal. It is whole for another program, and in the file
--- once it is closed.
local function test_a_new_volume_begins_in_its_log(tmp: string)
  local path = tmp .. "/v.db"
  do
    local volume <close> = assert(Volume.open(path))
    assert(volume:mount(tmp .. "/v"))
    assert(assert(Fs.stat(path)).size == 4096)
    local other <close> = assert(Volume.open(path))
    assert(other:mount(tmp .. "/w"))
    assert(Fs.write(tmp .. "/v/a", "one"))
    assert(read(tmp .. "/w/a") == "one")
  end
  assert(assert(Fs.stat(path)).size > 4096 and not assert(Fs.status(path .. "-wal")).exists)
end

local function test_files_are_written_read_and_listed(tmp: string)
  local home = tmp .. "/home"
  local volume <close> = mounted(home)
  assert(Fs.mkdirs(home .. "/a/b"))
  assert(Fs.write(home .. "/a/b/one.txt", "first"))
  assert(Fs.append(home .. "/a/b/one.txt", " second"))
  assert(read(home .. "/a/b/one.txt") == "first second")
  assert(names(home .. "/a") == "b" and names(tmp) == "home")
  local st = assert(Fs.stat(home .. "/a/b/one.txt"))
  assert(st.size == 12 and st.kind == "file" and (st.mode & 0x180) == 0x180)
  assert(Fs.rename(home .. "/a", home .. "/c"))
  assert(read(home .. "/c/b/one.txt") == "first second")
  assert(not assert(Fs.status(home .. "/a/b")).exists)
  assert(Fs.remove_tree(home .. "/c"))
  assert(names(home) == "")
  assert(volume:unmount(home))
  assert(names(tmp) == "")
end

--- A whole write is one change of the volume and one sync, and leaves nothing beside the file. What one change cannot do, and what
--- it refuses, is as on a disk.
local function test_a_whole_file_is_written_in_one_change(tmp: string)
  local home = tmp .. "/home"
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(home))
  local db = volume.files.db
  local function ids(): integer
    return assert(db:one("SELECT seq FROM sqlite_sequence WHERE name = 'file'")):integer(1)
  end
  local syncs = 0
  local before = sys.fsync
  local _ = testing.swap_call("fsync", function(fd: integer): (true) | (false, string, integer)
    syncs = syncs + 1
    return before(fd)
  end)
  local _ <close> = Defer.new(function() local _ = testing.swap_call("fsync", before) end)
  local first = ids()
  assert(Fs.write(home .. "/a", "one", 0x180))
  assert(ids() == first + 1 and syncs == 0 and (assert(Fs.stat(home .. "/a")).mode & 0xfff) == 0x180)
  local held <close> = assert(Fs.open_read(home .. "/a"))
  assert(Fs.save(home .. "/a", "two"))
  assert(ids() == first + 2 and syncs == 1, tostring(syncs))
  assert(held:read(10) == "one" and read(home .. "/a") == "two" and names(home) == "a")
  assert(Fs.symlink("a", home .. "/link"))
  assert(Fs.mkdirs(home .. "/d"))
  assert(Fs.symlink("d", home .. "/e"))
  assert(Fs.write(home .. "/e/b", "three"))
  assert(read(home .. "/d/b") == "three" and read(home .. "/e/b") == "three" and read(home .. "/link") == "two")
  for path, errno in pairs({ ["d"] = sys.EISDIR, ["no/b"] = sys.ENOENT, ["a/b"] = sys.ENOTDIR }) do
    local done, why = Fs.write(home .. "/" .. path, "")
    assert(done == nil and why.errno == errno, path)
    local data, unread = Fs.read(home .. "/" .. path)
    assert(data == nil and unread.errno == errno, path)
  end
  assert(Fs.mkdirs(tmp .. "/out"))
  assert(Fs.symlink(tmp .. "/out", home .. "/out"))
  local snapshot = assert(volume:snapshot())
  local past <close> = assert(volume:at(snapshot.id))
  assert(past:mount(tmp .. "/past"))
  assert(Fs.write(home .. "/a", "four"))
  assert(read(tmp .. "/past/a") == "two" and read(home .. "/a") == "four")
  local done, why = Fs.write(tmp .. "/past/a", "")
  assert(done == nil and why.errno == 30)
  local lost, unfound = Fs.write(tmp .. "/past/no/b", "")
  assert(lost == nil and unfound.errno == sys.ENOENT)
  assert(Fs.write(tmp .. "/past/out/c", "five"))
  assert(read(tmp .. "/out/c") == "five" and read(tmp .. "/past/out/c") == "five")
end

--- A whole read gives the pieces of a long file, at most as many bytes as it was asked for, and zeros for what was never written.
local function test_a_whole_file_is_read_at_once(tmp: string)
  local home = tmp .. "/home"
  local _volume <close> = mounted(home)
  local long = {}
  for i = 1, 9000 do
    long[i] = ("%5d"):format(i)
  end
  local text = table.concat(long)
  assert(Fs.write(home .. "/long", text))
  assert(Fs.write(home .. "/empty", ""))
  assert(read(home .. "/long") == text and read(home .. "/empty") == "")
  for _, most in ipairs({ 0, 1, 16384, 16385, 40000, 45000, 99999 }) do
    assert(Fs.read(home .. "/long", most) == text:sub(1, most), tostring(most))
  end
  local fd = assert(sys.open(home .. "/holes", sys.O_RDWR | sys.O_CREAT, 0x180))
  assert(sys.ftruncate(fd, 40000))
  assert(Fs.append(home .. "/holes", "x"))
  assert(sys.ftruncate(fd, 70000))
  assert(sys.close(fd))
  assert(read(home .. "/holes") == ("\0"):rep(40000) .. "x" .. ("\0"):rep(29999))
end

--- A full disk refuses what does not fit, and then takes what does.
local function test_a_full_volume_refuses_a_file(tmp: string)
  local home = tmp .. "/home"
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(home))
  local pages = assert(volume.files.db:one("PRAGMA page_count")):integer(1)
  assert(volume.files.db:exec(("PRAGMA max_page_count = %d"):format(pages + 20)))
  local done, why = Fs.write(home .. "/big", ("x"):rep(1 << 20))
  assert(done == nil and why.errno == 28, tostring(why))
  assert(Fs.write(home .. "/small", "small"))
  assert(read(home .. "/small") == "small")
end

--- What a program wrote is there when the volume is opened again, and only there.
local function test_a_volume_is_kept_in_one_file(tmp: string)
  do
    local volume <close> = assert(Volume.open(tmp .. "/v.db"))
    assert(volume:mount(tmp .. "/v"))
    assert(Fs.write(tmp .. "/v/kept", ("x"):rep(50000)))
    local file = assert(Fs.create(tmp .. "/v/synced"))
    assert(file:write("kept"))
    assert(file:sync())
    assert(file:close())
  end
  assert(names(tmp) == "v.db", names(tmp))
  assert(not assert(Fs.status(tmp .. "/v/kept")).exists)
  local again <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(again:mount(tmp .. "/w"))
  assert(read(tmp .. "/w/kept") == ("x"):rep(50000))
  assert(names(tmp .. "/w") == "kept synced")
end

--- Pieces that the volume holds.
local function pieces(volume: Volume.Open): integer
  return assert(volume.files.db:one("SELECT count(*) FROM piece"))!:integer(1)
end

--- Has the files with no name seem to have lost it long ago.
local function age(volume: Volume.Open)
  assert(volume.files.db:run("UPDATE file SET changed = 0 WHERE path IS NULL"))
end

--- A journal of a disk in a page has 1 MiB of room (core/wasm/host.mjs), so a removal of files must do with less, however large
--- they are and however many go at a time. A journal that keeps its bytes shows the longest there was.
local function test_a_removal_needs_a_short_journal(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume.files.db:exec("PRAGMA journal_mode = PERSIST"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.write(tmp .. "/v/large", ("x"):rep(24 << 20)))
  for i = 1, 40 do
    assert(Fs.write(tmp .. "/v/small" .. tostring(i), ("x"):rep(200000)))
  end
  assert(Fs.write(tmp .. "/v/last", "x"))
  assert(Fs.remove(tmp .. "/v/large"))
  for i = 1, 40 do
    assert(Fs.remove(tmp .. "/v/small" .. tostring(i)))
  end
  assert(pieces(volume) > 1500, "the files with no name went at once")
  age(volume)
  assert(Fs.remove(tmp .. "/v/last"))
  assert(pieces(volume) == 1, tostring(pieces(volume)) .. " pieces are left")
  local longest = assert(sys.stat(tmp .. "/v.db-journal")).size
  assert(longest < 200000, "a journal had " .. tostring(longest) .. " bytes")
end

--- What a full disk has no room to delete stays for a later change, and does not refuse the removal that came upon it.
local function test_a_full_volume_removes_files(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  local db = volume.files.db
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.write(tmp .. "/v/large", ("x"):rep(8 << 20)))
  for i = 1, 2 do
    assert(Fs.write(tmp .. "/v/f" .. tostring(i), "x"))
  end
  -- Each piece that goes takes a page more than it gives back, and there are 40.
  assert(db:exec("CREATE TABLE more (b BLOB); CREATE TRIGGER grows AFTER DELETE ON piece BEGIN INSERT INTO more VALUES (zeroblob(20000)); END"))
  assert(Fs.remove(tmp .. "/v/large"))
  age(volume)
  assert(db:exec("PRAGMA max_page_count = " .. tostring(assert(db:one("PRAGMA page_count"))!:integer(1) + 40)))
  assert(Fs.remove(tmp .. "/v/f1"))
  assert(Fs.read(tmp .. "/v/f1") == nil)
  local left = pieces(volume)
  assert(left > 400 and left < 500, tostring(left) .. " pieces are left")
  assert(db:exec("PRAGMA max_page_count = 1000000"))
  assert(Fs.remove(tmp .. "/v/f2"))
  assert(pieces(volume) == 2, tostring(pieces(volume)) .. " pieces are left")
end

--- So it is where the volume is exclusive, whose files go as they lose their name.
local function test_a_full_exclusive_volume_removes_files(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db", { exclusive = true }))
  local db = volume.files.db
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.write(tmp .. "/v/large", ("x"):rep(8 << 20)))
  assert(db:exec("CREATE TABLE more (b BLOB); CREATE TRIGGER grows AFTER DELETE ON piece BEGIN INSERT INTO more VALUES (zeroblob(20000)); END"))
  assert(db:exec("PRAGMA max_page_count = " .. tostring(assert(db:one("PRAGMA page_count"))!:integer(1) + 40)))
  assert(Fs.remove(tmp .. "/v/large"))
  assert(Fs.read(tmp .. "/v/large") == nil)
  local left = pieces(volume)
  assert(left > 400 and left < 512, tostring(left) .. " pieces are left")
end

--- A file that is deleted in part, as by a program that ended, is gone for who has it open, and goes with the next change.
local function test_a_file_deleted_in_part_is_gone(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  local db = volume.files.db
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.write(tmp .. "/v/f", ("x"):rep(100000)))
  assert(Fs.write(tmp .. "/v/g", "x"))
  local id = assert(db:one("SELECT id FROM file WHERE path = '/f'"))!:integer(1)
  local file = assert(volume.files:held(id))
  assert(file.size == 100000 and assert(volume.files:read(id, 0, 3)) == "xxx")
  assert(db:run("UPDATE file SET path = NULL, directory = NULL, changed = -1 WHERE id = ?1", { id }))
  assert(db:run("DELETE FROM piece WHERE id = ?1", { id << 24 }))
  local _, _, held = volume.files:held(id)
  local _, _, got = volume.files:read(id, 0, 3)
  local _, _, written = volume.files:write(id, 0, "y")
  local _, _, set = volume.files:set(id, 384, nil)
  assert(held == sys.ENOENT and got == sys.ENOENT and written == sys.ENOENT and set == sys.ENOENT)
  assert(Fs.remove(tmp .. "/v/g"))
  assert(pieces(volume) == 1 and db:one("SELECT 1 FROM file WHERE id = ?1", { id }) == nil)
end

--- The number of a file at `path`.
local function number(volume: Volume.Open, path: string): integer
  return assert(volume.files.db:one("SELECT id FROM file WHERE path = ?1", { path }))!:integer(1)
end

--- Steps of one piece end, also at an empty file and at one whose last piece has gone.
local function test_the_smallest_steps_delete_whole_files(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.write(tmp .. "/v/f", ("x"):rep(50000)))
  assert(Fs.write(tmp .. "/v/empty", ""))
  local ids = { number(volume, "/f"), number(volume, "/empty") }
  assert(Fs.remove(tmp .. "/v/f"))
  assert(Fs.remove(tmp .. "/v/empty"))
  local first, steps = 1, 0
  while first <= 2 do
    first, steps = assert(volume.files:delete_some(ids, math.maxinteger, first, 1)), steps + 1
    assert(steps < 10, "the steps do not end")
  end
  assert(steps == 6 and pieces(volume) == 0, tostring(steps) .. " steps")
  assert(volume.files.db:one("SELECT 1 FROM file WHERE path IS NULL") == nil)
end

--- Between two steps a file can get its name back, and a program can tell that it has one open.
local function test_a_step_leaves_a_file_that_is_named_or_open(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.write(tmp .. "/v/named", "x"))
  assert(Fs.write(tmp .. "/v/open", "x"))
  local ids = { number(volume, "/named"), number(volume, "/open") }
  assert(Fs.remove(tmp .. "/v/open"))
  assert(volume.files:delete_some(ids, 1, 1, 256) == 3 and pieces(volume) == 2, "a file went that had just lost its name")
  local told = tmp .. "/v.db-lock-" .. tostring(ids[2]!) .. "-open"
  local fd = assert(sys.open(told, sys.O_RDWR | sys.O_CREAT, 384))
  assert(sys.flock(fd, "shared", 0))
  assert(volume.files:delete_some(ids, math.maxinteger, 1, 256) == 3)
  assert(Fs.read(tmp .. "/v/named") == "x" and pieces(volume) == 2)
  assert(sys.stat(told) ~= nil, "the lock of who has it open is gone")
  assert(sys.close(fd))
end

--- A file that had no name at a snapshot is not kept for it, and a file that is half gone stays so as an earlier snapshot is restored.
local function test_snapshots_and_files_with_no_name(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  local db = volume.files.db
  assert(volume:mount(tmp .. "/v"))
  local bytes = ("x"):rep(100000)
  assert(Fs.write(tmp .. "/v/f", bytes))
  local id = number(volume, "/f")
  local with_it = assert(volume:snapshot("with it"))
  assert(Fs.remove(tmp .. "/v/f"))
  assert(volume.files:delete_some({ id }, math.maxinteger, 1, 2) == 1)
  assert(volume:restore(with_it.id))
  assert(Fs.read(tmp .. "/v/f") == bytes)
  local _, _, got = volume.files:read(id, 0, 3)
  assert(got == sys.ENOENT, tostring(got))

  assert(Fs.write(tmp .. "/v/g", bytes))
  local other = number(volume, "/g")
  assert(Fs.remove(tmp .. "/v/g"))
  assert(volume:snapshot("without it"))
  assert(volume.files:delete_some({ other }, math.maxinteger, 1, 256) == 2)
  assert(assert(db:one("SELECT count(*) FROM piece_was WHERE id >> 24 = ?1", { other }))!:integer(1) == 0)
end

local function test_a_database_of_something_else_is_refused(tmp: string)
  do
    local db <close> = assert(Sqlite.open(tmp .. "/other.db", { writable = true }))
    assert(db:exec("CREATE TABLE note (body TEXT)"))
  end
  local volume, why = Volume.open(tmp .. "/other.db")
  assert(volume == nil and why.path == tmp .. "/other.db", tostring(why))
end

--- Two handles of one volume, as two programs have, see each other's files at once.
local function test_two_programs_share_a_volume(tmp: string)
  local one <close> = assert(Volume.open(tmp .. "/v.db"))
  local two <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(one:mount(tmp .. "/one"))
  assert(two:mount(tmp .. "/two"))
  assert(Fs.write(tmp .. "/one/f", ("a"):rep(40000)))
  local reader <close> = assert(Fs.open_read(tmp .. "/two/f"))
  assert(reader:read(5) == "aaaaa")
  -- A file that is replaced stays whole for who has it open.
  assert(Fs.write(tmp .. "/one/f", "b"))
  assert(assert(sys.pread(reader.fd, 100000, 0)) == ("a"):rep(40000))
  assert(read(tmp .. "/two/f") == "b")
  local left = assert(Fs.open_read(tmp .. "/one/f"))
  local right = assert(Fs.open_read(tmp .. "/two/f"))
  assert(sys.flock(left.fd, "exclusive", 0))
  local got, _, _ = sys.flock(right.fd, "exclusive", 0)
  assert(not got)
  assert(left:close())
  assert(sys.flock(right.fd, "exclusive", 0))
  assert(right:close())
end

--- One that a process has for itself is no other handle's, nor a child's, and holds its locks in memory.
local function test_an_exclusive_volume_is_this_process_s_alone(tmp: string)
  local path = tmp .. "/v.db"
  do
    local alone <close> = assert(Volume.open(path, { exclusive = true }))
    assert(alone:mount(tmp .. "/v"))
    assert(Fs.write(tmp .. "/v/f", "a"))
    local file <close> = assert(Fs.open_read(tmp .. "/v/f"))
    assert(sys.flock(file.fd, "exclusive", 0))
    -- There is no `-shm`, and no file for a lock.
    assert(names(tmp) == "v v.db v.db-wal", names(tmp))
    local id = assert(alone:snapshot()).id
    assert(assert(alone:at(id)):close())
    local other <close> = assert(Sqlite.open(path, { writable = true, busy_timeout_ns = 0 }))
    local row, busy = other:one("SELECT count(*) FROM file")
    assert(row == nil and busy!.code == Sqlite.BUSY, tostring(busy))
  end
  local shared <close> = assert(Volume.open(path))
  assert(shared:mount(tmp .. "/v"))
  assert(read(tmp .. "/v/f") == "a")
end

local function test_a_lock_in_memory_is_held_by_an_open_file(tmp: string)
  local _volume <close> = mounted(tmp .. "/v")
  assert(Fs.write(tmp .. "/v/f", ""))
  local left = assert(Fs.open_read(tmp .. "/v/f"))
  local right <close> = assert(Fs.open_read(tmp .. "/v/f"))
  assert(sys.flock(left.fd, "shared", 0))
  assert(sys.flock(right.fd, "shared", 0))
  local got, _, _ = sys.flock(right.fd, "exclusive", 0)
  assert(not got)
  assert(left:close())
  assert(sys.flock(right.fd, "exclusive", 0))
end

local function test_links_lead_within_out_of_and_back_to_a_volume(tmp: string)
  local _volume <close> = mounted(tmp .. "/v")
  assert(Fs.write(tmp .. "/outside", "out"))
  assert(Fs.mkdirs(tmp .. "/v/d/e"))
  assert(Fs.write(tmp .. "/v/d/f", "in"))
  assert(Fs.symlink("d", tmp .. "/v/near"))
  assert(Fs.symlink(tmp .. "/outside", tmp .. "/v/far"))
  assert(Fs.symlink("../outside", tmp .. "/v/up"))
  assert(Fs.symlink("loop", tmp .. "/v/loop"))
  assert(read(tmp .. "/v/near/f") == "in" and read(tmp .. "/v/near/../d/e/../f") == "in")
  assert(read(tmp .. "/v/far") == "out" and read(tmp .. "/v/up") == "out")
  assert(Fs.absolute(tmp .. "/v/near/e") == assert(Fs.absolute(tmp)) .. "/v/d/e")
  local looped, why = Fs.read(tmp .. "/v/loop")
  assert(looped == nil and why.errno == sys.ELOOP, tostring(why))
  -- Through a link to a missing file, the file is made.
  assert(Fs.symlink("d/new", tmp .. "/v/dangling"))
  local file <close> = assert(Fs.open_write(tmp .. "/v/dangling"))
  assert(file:write("made"))
  assert(read(tmp .. "/v/d/new") == "made")
end

--- A relative path starts at a directory of the volume once that is the current one.
local function test_the_current_directory_can_be_in_a_volume(tmp: string)
  local before = assert(sys.getcwd())
  local real = assert(Fs.absolute(tmp))
  local volume <close> = mounted(tmp .. "/v")
  assert(Fs.mkdirs(tmp .. "/v/d"))
  assert(Fs.write(tmp .. "/outside", "out"))
  assert(sys.chdir(tmp .. "/v/d"))
  assert(sys.getcwd() == real .. "/v/d")
  assert(Fs.write("here", "relative"))
  assert(read(tmp .. "/v/d/here") == "relative" and read("../../outside") == "out")
  assert(sys.chdir("../.."))
  assert(read("outside") == "out" and read("v/d/here") == "relative")
  assert(sys.chdir("v"))
  assert(volume:close())
  assert(sys.getcwd() == real)
  assert(sys.chdir(before))
end

--- Where standard output is a file of a volume, what is written to it goes there, and it is put back.
local function test_a_descriptor_is_copied_onto_another(tmp: string)
  local _volume <close> = mounted(tmp .. "/v")
  local target = assert(sys.open(tmp .. "/plain", sys.O_RDWR | sys.O_CREAT))
  local kept = assert(sys.dup(target))
  local file = assert(sys.open(tmp .. "/v/f", sys.O_WRONLY | sys.O_CREAT))
  assert(sys.dup2(file, target))
  assert(sys.write(file, "one "))
  assert(sys.close(file))
  assert(sys.write(target, "two"))
  assert(read(tmp .. "/v/f") == "one two")
  assert(sys.dup2(kept, target))
  assert(sys.write(target, "three"))
  assert(sys.close(target))
  assert(sys.close(kept))
  assert(read(tmp .. "/v/f") == "one two" and read(tmp .. "/plain") == "three")
end

--- Closing a volume closes its files and leaves the system's functions as they were.
local function test_a_closed_volume_leaves_nothing(tmp: string)
  local open, close = sys.open, sys.close
  local volume = mounted(tmp .. "/v")
  assert(sys.open ~= open)
  local file <close> = assert(Fs.open_write(tmp .. "/v/f"))
  assert(volume:close())
  assert(volume:close())
  assert(sys.open == open and sys.close == close)
  local wrote, why = file:write("x")
  assert(not wrote and why.errno == sys.EBADF, tostring(why))
  local again, closed = volume:mount(tmp .. "/v")
  assert(not again and closed.path == tmp .. "/v", tostring(closed))
end

local function test_a_mount_needs_a_directory_above_it(tmp: string)
  local volume <close> = assert(Volume.memory())
  local cases: {{string | integer}} = {
    { tmp .. "/no/v", sys.ENOENT }, { "relative", sys.EINVAL }, { "/", sys.EINVAL },
  }
  for _, case in ipairs(cases) do
    local done, why = volume:mount(tostring(case[1]))
    assert(not done and why.errno == case[2], tostring(why))
  end
  local gone, why = volume:unmount(tmp .. "/v")
  assert(not gone and why.path == tmp .. "/v", tostring(why))
end

--- A volume within another, and a removed tree with its rows.
local function test_a_volume_can_be_mounted_in_a_volume(tmp: string)
  local outer <close> = mounted(tmp .. "/v")
  local inner <close> = mounted(tmp .. "/v/in")
  assert(Fs.write(tmp .. "/v/in/f", "inner"))
  assert(names(tmp .. "/v") == "in")
  local moved, why = Fs.rename(tmp .. "/v/in/f", tmp .. "/v/f")
  assert(not moved and why.errno == sys.EXDEV, tostring(why))
  assert(inner:close())
  assert(names(tmp .. "/v") == "")
  assert(outer:close())
end

--- A repository in a volume: cosmic.git writes and reads it as it does one on a disk.
local function test_git_works_in_a_volume(tmp: string)
  local _volume <close> = mounted(tmp .. "/v")
  local repo = assert(Git.init(tmp .. "/v/repo"))
  local person: Git.Person = { name = "V", email = "v@example.com", time = 1, tz = "+0000" }
  assert(Fs.write(tmp .. "/v/repo/a.txt", "a\n"))
  assert(repo:add({ "a.txt" }))
  local commit = assert(repo:commit({ message = "first", author = person, committer = person }))
  assert(#tostring(commit) > 0)
  assert(repo:commit_info(commit))
end

local function test_a_file_is_hashed_and_copied_out(tmp: string)
  local _volume <close> = mounted(tmp .. "/v")
  assert(Fs.mkdirs(tmp .. "/v/d"))
  assert(Fs.write(tmp .. "/v/d/f", ("ab"):rep(30000), 0x1ed))
  assert(Fs.symlink("f", tmp .. "/v/d/l"))
  assert(Hash.file("sha256", tmp .. "/v/d/f") == Hash.sha256(("ab"):rep(30000)))
  assert(Fs.copy_tree(tmp .. "/v/d", tmp .. "/out"))
  assert(Fs.copy_tree(tmp .. "/out", tmp .. "/v/back"))
  assert(read(tmp .. "/v/back/l") == ("ab"):rep(30000))
  assert(assert(Fs.stat(tmp .. "/v/back/f")).mtime_ns == assert(Fs.stat(tmp .. "/v/d/f")).mtime_ns)
  assert((assert(Fs.stat(tmp .. "/out/f")).mode & 0x1ff) == 0x1ed)
end

--- A name of bytes that are no UTF-8 is in its directory as any other.
local function test_a_name_of_any_bytes_is_listed(tmp: string)
  local home = tmp .. "/v"
  local _volume <close> = mounted(home)
  assert(Fs.mkdirs(home .. "/d"))
  local name = "\xa9\xc3\xa9"
  assert(Fs.write(home .. "/d/" .. name, "x"))
  assert(names(home .. "/d") == name)
  local gone, _, _ = sys.rmdir(home .. "/d")
  assert(not gone)
  assert(Fs.rename(home .. "/d", home .. "/\xc3"))
  assert(names(home .. "/\xc3") == name and read(home .. "/\xc3/" .. name) == "x")
end

--- A name and a time that a disk does not take get its answer.
local function test_long_names_and_far_times(tmp: string)
  local volume <close> = assert(Volume.memory())
  assert(volume:mount(tmp .. "/v"))
  local root = tmp .. "/v/"
  assert(Fs.write(root .. ("n"):rep(255), "a"))
  assert(table.concat(assert(Fs.list(root)), " ") == ("n"):rep(255))
  local _, _, errno = sys.open(root .. ("n"):rep(256), sys.O_WRONLY | sys.O_CREAT)
  assert(errno == Socket.ENAMETOOLONG)
  local _, _, path_errno = sys.stat(root .. ("d/"):rep(2100))
  assert(path_errno == Socket.ENAMETOOLONG)
  local file = root .. "f"
  assert(Fs.write(file, "a"))
  -- 2300 and 1640.
  assert(sys.utimensat(file, nil, nil, 10413792000, 7))
  assert(assert(sys.stat(file)).mtime == math.maxinteger // 1000000000)
  assert(sys.utimensat(file, nil, nil, -10413792000, 7))
  assert(assert(sys.stat(file)).mtime == math.mininteger // 1000000000)
  assert(sys.utimensat(file, nil, nil, -5, 7))
  local st = assert(sys.stat(file))
  assert(st.mtime == -5 and st.mtime_ns == 7)
end

--- A byte that the disk changed is a failure, and not other text. A copy of a volume with no checksums has them.
local function test_a_byte_that_the_disk_changed_fails_the_read(tmp: string)
  for _, name in ipairs({ "new", "copied" }) do
    local path, home = ("%s/%s.db"):format(tmp, name), tmp .. "/" .. name
    if name == "copied" then
      do
        local plain <close> = assert(Sqlite.open(tmp .. "/plain.db", { writable = true }))
        assert(plain:exec("PRAGMA user_version = 0"))
        assert(Sqlite.hold(plain, volume_files.Files))
      end
      local volume <close> = assert(Volume.open(tmp .. "/plain.db"))
      assert(volume:copy(path))
    end
    do
      local volume <close> = assert(Volume.open(path, { exclusive = true }))
      assert(volume:mount(home))
      assert(Fs.write(home .. "/good", ("GOODBYTES "):rep(1000)))
      assert(Fs.write(home .. "/bad", ("BADDBYTES "):rep(500) .. "ZQXJ " .. ("BADDBYTES "):rep(500)))
    end
    local raw = assert(Fs.read(path))
    local at = raw:find("ZQXJ ", 1, true)!
    assert(Fs.write(path, raw:sub(1, at - 1) .. "X" .. raw:sub(at + 1)))
    local volume <close> = assert(Volume.open(path, { exclusive = true }))
    assert(volume:mount(home))
    local got, why = Fs.read(home .. "/bad")
    assert(got == nil and why.errno == 5, tostring(why))
    assert(Fs.read(home .. "/good") == ("GOODBYTES "):rep(1000))
  end
end

--- A file that a program removes while it has it open is its own until it closes it, whatever other programs do.
local function test_an_open_file_with_no_name_stays(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  local fd = assert(sys.open(tmp .. "/v/f", sys.O_RDWR | sys.O_CREAT))
  assert(sys.write(fd, "kept"))
  assert(sys.unlink(tmp .. "/v/f"))
  assert(Fs.write(tmp .. "/v/g", "gone"))
  assert(Fs.remove(tmp .. "/v/g"))
  -- As if it was all long ago, for the volume of another program.
  local db <close> = assert(Sqlite.open(tmp .. "/v.db", { writable = true }))
  assert(db:exec("UPDATE file SET changed = 1 WHERE path IS NULL"))
  local other <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(other:mount(tmp .. "/w"))
  assert(Fs.write(tmp .. "/w/h", ""))
  assert(Fs.remove(tmp .. "/w/h"))
  assert(sys.pread(fd, 10, 0) == "kept")
  assert(sys.write(fd, " on"))
  assert(sys.close(fd))
  assert(Fs.write(tmp .. "/w/h", ""))
  assert(Fs.remove(tmp .. "/w/h"))
  assert(assert(db:rows("SELECT count(*) FROM file WHERE path IS NULL AND changed = 1"))[1]!:integer(1) == 0)
end
