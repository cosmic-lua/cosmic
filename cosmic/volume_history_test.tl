--- The snapshots of a [`cosmic.volume`]: what they show, what differs from them, and the way back.

local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Volume = require("cosmic.volume")
local volume_files = require("internal.cosmic.volume_files")

--- Every file beneath `root`, with what it is, a line for each.
local function tree(root: string): string
  local lines: mut {string} = {}
  local function walk(path: string)
    local names = assert(Fs.list(root .. path))
    for _, name in ipairs(names) do
      local whole = path .. "/" .. name
      local st = assert(sys.lstat(root .. whole))
      local holds = if st.kind == "file" then assert(Fs.read(root .. whole)) elseif st.kind == "link" then
        assert(Fs.readlink(root .. whole)) else "" end
      local shown = if #holds > 40 then Hash.hex_sha256(holds) else holds end
      lines[#lines + 1] = ("%s %o %d %d %s"):format(whole, st.mode, st.mtime_ns, #holds, shown)
      if st.kind == "dir" then walk(whole) end
    end
  end
  walk("")
  return table.concat(lines, "\n")
end

local function told(changes: {Volume.Change}): string
  local lines: mut {string} = {}
  for _, change in ipairs(changes) do
    lines[#lines + 1] = change.what .. " " .. change.path .. (if change.from ~= nil then " from " .. change.from else "" end)
  end
  return table.concat(lines, ", ")
end

local function test_a_volume_goes_back_and_forward(tmp: string)
  local home = tmp .. "/v"
  local volume <close> = assert(Volume.memory())
  assert(volume:mount(home))
  assert(Fs.mkdirs(home .. "/d"))
  assert(Fs.write(home .. "/d/kept", "kept"))
  assert(Fs.write(home .. "/d/changed", "one"))
  assert(Fs.write(home .. "/removed", "removed"))
  assert(Fs.write(home .. "/moved", "moved"))
  assert(Fs.append(home .. "/log", ("a"):rep(40000)))
  local first = tree(home)
  local one = assert(volume:snapshot("first"))
  assert(told(assert(volume:changes(one.id))) == "")
  assert(Fs.write(home .. "/d/changed", "two"))
  assert(Fs.remove(home .. "/removed"))
  assert(Fs.rename(home .. "/moved", home .. "/d/elsewhere"))
  assert(Fs.write(home .. "/added", "added"))
  assert(Fs.append(home .. "/log", "b"))
  assert(Fs.mkdirs(home .. "/new"))
  local second = tree(home)
  local changes = told(assert(volume:changes(one.id)))
  assert(changes == "added /added, changed /d/changed, moved /d/elsewhere from /moved, changed /log, added /new, removed /removed",
    changes)
  local undo = assert(volume:restore(one.id))
  assert(tree(home) == first, tree(home))
  assert(told(assert(volume:changes(one.id))) == "", told(assert(volume:changes(one.id))))
  assert(volume:restore(undo.id))
  assert(tree(home) == second, tree(home))
  local names: mut {string} = {}
  for _, snapshot in ipairs(assert(volume:snapshots())) do
    names[#names + 1] = snapshot.name
  end
  assert(#names == 3 and names[1] == "first" and names[2] == "before a return to snapshot 1", table.concat(names, ", "))
end

local function test_a_snapshot_is_mounted_beside_the_volume(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.mkdirs(tmp .. "/v/d"))
  assert(Fs.write(tmp .. "/v/d/f", "then"))
  local before = tree(tmp .. "/v")
  local taken = assert(volume:snapshot())
  assert(Fs.write(tmp .. "/v/d/f", "now"))
  assert(Fs.write(tmp .. "/v/new", "now"))
  local past <close> = assert(volume:at(taken.id))
  assert(past:mount(tmp .. "/past"))
  assert(tree(tmp .. "/past") == before, tree(tmp .. "/past"))
  local wrote, why = Fs.write(tmp .. "/past/d/f", "changed")
  assert(not wrote and why.errno == 30, tostring(why))
  assert(Fs.read(tmp .. "/v/d/f") == "now")
  local none, missing = volume:at(taken.id + 1)
  assert(none == nil and tostring(missing):find("no snapshot", 1, true) ~= nil, tostring(missing))
end

--- A snapshot has nothing of the files that it leaves out, keeps nothing of them, and takes nothing from an earlier one.
local function test_a_snapshot_leaves_files_out(tmp: string)
  local home = tmp .. "/v"
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(home))
  assert(Fs.mkdirs(home .. "/d/deep"))
  assert(Fs.write(home .. "/d/deep/f", "first"))
  assert(Fs.write(home .. "/d-beside", "beside"))
  assert(Fs.write(home .. "/secret", ("one"):rep(20000)))
  local whole = assert(volume:snapshot())
  local before = tree(home)
  local less = assert(volume:snapshot("less", { "/secret", "/d" }))
  local also = assert(volume:snapshot("also", { "/secret", "/d" }))
  assert(Fs.write(home .. "/secret", "two"))
  assert(Fs.write(home .. "/d/deep/f", "second"))
  assert(Fs.write(home .. "/d-beside", "changed"))
  for _, one in ipairs({ less, also }) do
    local past <close> = assert(volume:at(one.id))
    assert(past:mount(tmp .. "/less"))
    local names = assert(Fs.list(tmp .. "/less"))
    assert(#names == 1 and names[1] == "d-beside", table.concat(names, ", "))
    assert(Fs.read(tmp .. "/less/d-beside") == "beside")
  end
  do
    local past <close> = assert(volume:at(whole.id))
    assert(past:mount(tmp .. "/whole"))
    assert(tree(tmp .. "/whole") == before, tree(tmp .. "/whole"))
  end
end

local function test_nothing_is_kept_of_a_file_that_a_snapshot_leaves_out(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.write(tmp .. "/v/kept", "kept"))
  assert(Fs.write(tmp .. "/v/secret", "secret"))
  assert(volume:snapshot("", { "/secret" }))
  assert(volume:snapshot("", { "/secret" }))
  assert(Fs.append(tmp .. "/v/kept", ", and more"))
  assert(Fs.append(tmp .. "/v/secret", ", and more"))
  local db <close> = assert(Sqlite.open(tmp .. "/v.db"))
  local all = assert(db:map("SELECT CAST(bytes AS TEXT) FROM piece_was WHERE bytes IS NOT NULL", nil, function(row: Sqlite.Row): string
    return row:text(1)
  end))
  assert(#all == 1 and all[1] == "kept", table.concat(all, "|"))
end

--- Returns how many blocks the volume has, how many kept pieces are in them, and how many have their bytes beside them.
local function blocks(volume: Volume.Open): string
  local row = assert(volume.files.db:one("SELECT (SELECT count(*) FROM block), count(block), count(bytes) FROM piece_was"))!
  return ("%d %d %d"):format(row:integer(1), row:integer(2), row:integer(3))
end

local function test_what_snapshots_keep_is_packed_by_its_hash(tmp: string)
  local home = tmp .. "/v"
  local volume <close> = assert(Volume.open(tmp .. "/v.db", { exclusive = true }))
  assert(volume:mount(home))
  local text = ("a line of text\n"):rep(3000)
  assert(Fs.write(home .. "/one", text))
  assert(Fs.write(home .. "/two", text))
  assert(Fs.write(home .. "/short", "short"))
  local trees: mut {string} = {}
  local ids: mut {integer} = {}
  for i = 1, 3 do
    trees[i] = tree(home)
    ids[i] = assert(volume:snapshot()).id
    -- As programs write a file: another one with its name. Two of the three pieces have the same bytes each time.
    for _, name in ipairs({ "one", "two", "short" }) do
      assert(Fs.write(home .. "/" .. name, assert(Fs.read(home .. "/" .. name)) .. tostring(i)))
    end
  end
  assert(blocks(volume) == "0 0 21", blocks(volume))
  assert(volume:pack())
  assert(blocks(volume) == "5 18 3", blocks(volume))
  assert(volume:pack())
  assert(blocks(volume) == "5 18 3", blocks(volume))
  for i, id in ipairs(ids) do
    local past <close> = assert(volume:at(id))
    assert(past:mount(tmp .. "/past"))
    assert(tree(tmp .. "/past") == trees[i])
  end
  local undo = assert(volume:restore(ids[1]!))
  assert(tree(home) == trees[1])
  ids[#ids + 1] = undo.id
  assert(volume:pack())
  for _, id in ipairs(ids) do
    assert(volume:drop(id))
  end
  assert(blocks(volume) == "0 0 0", blocks(volume))
end

--- A volume made before it had blocks gets them when it opens, and keeps its snapshots.
local function test_an_older_volume_gets_what_it_lacks(tmp: string)
  local path = tmp .. "/v.db"
  local id = 0
  do
    local volume <close> = assert(Volume.open(path, { exclusive = true }))
    assert(volume:mount(tmp .. "/v"))
    assert(Fs.write(tmp .. "/v/plan", ("old "):rep(1000)))
    id = assert(volume:snapshot()).id
    assert(Fs.write(tmp .. "/v/plan", "new"))
  end
  do
    local db <close> = assert(Sqlite.open(path, { writable = true }))
    assert(db:exec("DROP TRIGGER block_unused; DROP INDEX piece_was_block; DROP TABLE block; ALTER TABLE piece_was DROP COLUMN block"))
  end
  local volume <close> = assert(Volume.open(path))
  -- Another program that opened the old one at the same time finds that it has them, and opens it too.
  assert(volume_files.renew(volume.files.db) == true)
  do
    local other <close> = assert(Sqlite.memory())
    assert(volume_files.renew(other) == false)
  end
  assert(volume:pack())
  assert(blocks(volume) == "1 1 0", blocks(volume))
  local past <close> = assert(volume:at(id))
  assert(past:mount(tmp .. "/past"))
  assert(Fs.read(tmp .. "/past/plan") == ("old "):rep(1000))
end

--- An earlier snapshot that has the file needs its bytes, and they go with that snapshot.
local function test_the_bytes_of_a_left_out_file_go_with_the_last_snapshot_that_has_it(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.append(tmp .. "/v/secret", "1"))
  local whole = assert(volume:snapshot())
  for i = 2, 4 do
    assert(volume:snapshot("", { "/secret" }))
    assert(Fs.append(tmp .. "/v/secret", tostring(i)))
  end
  do
    local past <close> = assert(volume:at(whole.id))
    assert(past:mount(tmp .. "/whole"))
    assert(Fs.read(tmp .. "/whole/secret") == "1")
  end
  assert(volume:drop(whole.id))
  local db <close> = assert(Sqlite.open(tmp .. "/v.db"))
  assert(assert(db:one("SELECT count(*) FROM piece_was")):integer(1) == 0)
  -- So too if an earlier snapshot left it out.
  local later = assert(volume:snapshot())
  assert(Fs.append(tmp .. "/v/secret", "5"))
  assert(assert(db:one("SELECT count(*) FROM piece_was")):integer(1) == 1)
  assert(volume:drop(later.id))
  assert(assert(db:one("SELECT count(*) FROM piece_was")):integer(1) == 0)
  for _, path in ipairs({ "secret", "/secret/", "/", "" }) do
    local none, why = volume:snapshot("", { path })
    assert(none == nil and tostring(why):find("leave out", 1, true) ~= nil, tostring(why))
  end
  assert(#assert(volume:snapshots()) == 3)
end

--- [`Volume.mounted`] opens the volume at a directory again, also that of a snapshot, and leaves the mount.
local function test_a_mounted_volume_is_opened_again(tmp: string)
  local key = ("k"):rep(32)
  local volume <close> = assert(Volume.open(tmp .. "/v.db", { key = key }))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.mkdirs(tmp .. "/v/d"))
  assert(Fs.write(tmp .. "/v/f", "then"))
  local taken = assert(volume:snapshot())
  do
    local again <close> = assert(Volume.mounted(tmp .. "/v"))
    assert(assert(again:snapshots())[1]!.id == taken.id)
  end
  assert(Fs.write(tmp .. "/v/f", "now"))
  local past <close> = assert(volume:at(taken.id))
  assert(past:mount(tmp .. "/past"))
  local same <close> = assert(Volume.mounted(tmp .. "/past"))
  assert(same:mount(tmp .. "/same"))
  assert(Fs.read(tmp .. "/same/f") == "then" and Fs.read(tmp .. "/v/f") == "now")
  for _, place in ipairs({ tmp, tmp .. "/v/d", tmp .. "/none" }) do
    local none, why = Volume.mounted(place)
    assert(none == nil and why.message:find("no volume", 1, true) ~= nil, tostring(why))
  end
end

--- A volume that no other program can open shows its snapshots by the connection that it has.
local function test_a_snapshot_of_a_volume_of_this_process_alone(tmp: string)
  for i, volume in ipairs({ assert(Volume.memory()), assert(Volume.open(tmp .. "/v.db", { exclusive = true })) }) do
    local home, old = ("%s/v%d"):format(tmp, i), ("%s/old%d"):format(tmp, i)
    assert(volume:mount(home))
    assert(Fs.mkdirs(home .. "/d"))
    assert(Fs.write(home .. "/d/f", ("then"):rep(9000)))
    assert(Fs.symlink("f", home .. "/d/link"))
    local first, one = tree(home), assert(volume:snapshot()).id
    assert(Fs.write(home .. "/d/f", "now"))
    assert(Fs.write(home .. "/new", "new"))
    assert(Fs.remove(home .. "/d/link"))
    local second, two = tree(home), assert(volume:snapshot()).id
    assert(Fs.remove_tree(home .. "/d"))
    local third = tree(home)
    local again = assert(Volume.mounted(home))
    local past, later, same = assert(again:at(one)), assert(volume:at(two)), assert(volume:at(one))
    assert(again:close())
    assert(past:mount(old))
    assert(tree(old) == first, tree(old))
    assert(past:close())
    assert(later:mount(old))
    assert(tree(old) == second, tree(old))
    local wrote, why = Fs.write(old .. "/new", "changed")
    assert(not wrote and why.errno == 30, tostring(why))
    assert(later:close())
    assert(Fs.stat(old) == nil)
    assert(same:mount(old))
    assert(tree(old) == first and tree(home) == third)
    assert(same:close())
    local none, missing = volume:at(two + 1)
    assert(none == nil and missing.message:find("no snapshot", 1, true) ~= nil, tostring(missing))
    -- The close of the volume closes what reads its database, and the mount of that goes.
    local left, twice = assert(volume:at(one)), assert(Volume.mounted(home))
    local unused = assert(twice:at(two))
    assert(left:mount(old))
    local kept, refused = left:restore(two)
    assert(kept == nil and refused.errno == 30, tostring(refused))
    assert(tree(old) == first and tree(home) == third)
    assert(volume:close())
    assert(Fs.stat(old) == nil)
    assert(left:close() and unused:close() and twice:close())
    assert(Volume.mounted(home) == nil and volume:at(one) == nil and twice:at(one) == nil)
  end
end

--- A program that has a file open as the volume goes back keeps the bytes it knows, and what it writes is not in the file of
--- that name.
local function test_an_open_file_is_not_changed_by_a_return(tmp: string)
  local home = tmp .. "/v"
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(home))
  assert(Fs.write(home .. "/f", "one"))
  assert(Fs.write(home .. "/x", "x"))
  assert(Fs.write(home .. "/y", "y"))
  local marked = assert(volume:snapshot())
  assert(Fs.write(home .. "/f", "two"))
  assert(Fs.rename(home .. "/x", home .. "/y"))
  local changes = told(assert(volume:changes(marked.id)))
  assert(changes == "changed /f, removed /x, changed /y", changes)
  local fd = assert(sys.open(home .. "/f", sys.O_RDWR))
  assert(sys.write(fd, "2"))
  assert(volume:restore(marked.id))
  assert(sys.pread(fd, 10, 0) == "2wo")
  assert(sys.write(fd, "3"))
  assert(Fs.read(home .. "/f") == "one")
  -- Another program's volume lets go of files that lost their name long ago, but not of this one.
  local db <close> = assert(Sqlite.open(tmp .. "/v.db", { writable = true }))
  assert(db:exec("UPDATE file SET changed = 1 WHERE path IS NULL"))
  local other <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(other:mount(tmp .. "/w"))
  assert(Fs.write(tmp .. "/w/h", ""))
  assert(Fs.remove(tmp .. "/w/h"))
  assert(sys.pread(fd, 10, 0) == "23o")
  assert(sys.close(fd))
  assert(told(assert(volume:changes(marked.id))) == "")
end

--- What each path of a tree is. A directory is told for itself, not for what is in it.
local function lines_of(text: string): {string: string}
  local lines: mut {string: string} = {}
  for path, mode, rest in text:gmatch("(%S+) (%S+) ([^\n]*)") do
    lines[path] = if #mode == 5 then mode else mode .. rest end
  end
  return lines
end

--- A path that differs between two trees and that `all`, the changes told, does not name; nil for none.
local function missed(before: string, now: string, all: string): string?
  local one, other = lines_of(before), lines_of(now)
  local function first(from: {string: string}, to: {string: string}): string?
    for path, line in pairs(from) do
      if to[path] ~= line and (all .. ","):find(" " .. path:gsub("-", "%%-") .. "[ ,]") == nil then
        return path
      end
    end
    return nil
  end
  return first(one, other) or first(other, one)
end

--- A volume with many snapshots, after random changes, drops and returns, shows at each what was there when it was taken.
local function fuzz_each_snapshot_stays_what_it_was(tmp: string): Fuzz.Target
  local runs = 0
  -- Each input gets a copy of this volume. To make one syncs its file 14 times, and with that this test runs out of time
  -- on a busy disk.
  assert(assert(Volume.open(tmp .. "/empty.db")):close())
  local empty = assert(Fs.read(tmp .. "/empty.db"))
  return Fuzz.target({
    name = "volume snapshots",
    -- An input makes a volume and changes it up to 40 times, about 17 ms: 300 of them took over half of the 10 s limit of a test.
    cost = 3,
    gen = function(src: Fuzz.Source): string
      local calls: mut {string} = {}
      repeat
        calls[#calls + 1] = ("%s %s %s %d"):format(
          Fuzz.pick(src, { "write", "write", "put", "put", "remove", "move", "link", "cut", "take", "take", "pack", "drop", "restore" }),
          Fuzz.pick(src, { "a", "a-wal", "b", "d/a", "d/b", "d/e/a" }), Fuzz.pick(src, { "a", "a-wal", "b", "d/a", "d/b", "e" }), src:int(0, 40000))
      until not Fuzz.more(src, #calls, 40)
      return table.concat(calls, "\n")
    end,
    check = function(input: string): boolean, string
      runs = runs + 1
      local path = ("%s/%d.db"):format(tmp, runs)
      local root = ("%s/v%d"):format(tmp, runs)
      -- One in memory forgets a removed file at once, and shows its past only by going back to it.
      local in_memory = #input % 2 == 0
      if not in_memory then assert(Fs.write(path, empty)) end
      local volume <close> = assert(if in_memory then Volume.memory() else Volume.open(path) end)
      assert(volume:mount(root))
      assert(Fs.mkdirs(root .. "/d/e"))
      local ids: mut {integer} = {}
      local trees: mut {integer: string} = {}
      for call, one, two, number in input:gmatch("(%l+) (%S+) (%S+) (%d+)") do
        local n = math.tointeger(tonumber(number)) or 0
        local file, other = root .. "/" .. one, root .. "/" .. two
        if call == "write" then
          local _, _ = Fs.write(file, number:rep(n // 5 + 1))
        elseif call == "put" then
          local fd, _, _ = sys.open(file, sys.O_WRONLY | sys.O_CREAT)
          if fd ~= nil then
            assert(sys.lseek(fd, n, sys.SEEK_SET))
            assert(sys.write(fd, number))
            assert(sys.close(fd))
          end
        elseif call == "cut" then
          local fd, _, _ = sys.open(file, sys.O_WRONLY)
          if fd ~= nil then
            assert(sys.ftruncate(fd, n))
            assert(sys.close(fd))
          end
        elseif call == "remove" then
          local _, _ = Fs.remove(file)
        elseif call == "move" then
          local _, _ = Fs.rename(file, other)
        elseif call == "link" then
          local _, _ = Fs.symlink(two, file)
        elseif call == "pack" then
          assert(volume:pack())
        elseif call == "take" then
          local taken = assert(volume:snapshot())
          ids[#ids + 1] = taken.id
          trees[taken.id] = tree(root)
        elseif #ids > 0 then
          local id = ids[n % #ids + 1]!
          if call == "drop" then
            assert(volume:drop(id))
            table.remove(ids, n % #ids + 1)
          else
            local was = tree(root)
            local undo = assert(volume:restore(id))
            if tree(root) ~= trees[id] then
              return false, "a return to " .. tostring(id) .. " gave\n" .. tree(root) .. "\nnot\n" .. trees[id]!
            end
            local left = told(assert(volume:changes(id)))
            if left ~= "" then
              return false, "after a return to " .. tostring(id) .. ": " .. left
            end
            Fuzz.label("restored")
            ids[#ids + 1] = undo.id
            trees[undo.id] = was
          end
        end
      end
      for _, id in ipairs(ids) do
        local all = told(assert(volume:changes(id)))
        local wrong = missed(trees[id]!, tree(root), all)
        if wrong ~= nil then
          return false, "since " .. tostring(id) .. ": " .. wrong .. " is not in " .. all
        end
      end
      if in_memory then
        for _, id in ipairs(ids) do
          assert(volume:restore(id))
          if tree(root) ~= trees[id] then
            return false, "at last " .. tostring(id) .. "\n" .. tree(root) .. "\nnot\n" .. trees[id]!
          end
        end
        return true, ""
      end
      for _, id in ipairs(ids) do
        local past <close> = assert(volume:at(id))
        assert(past:mount(root .. "-then"))
        local then_ = tree(root .. "-then")
        if then_ ~= trees[id] then
          return false, "at " .. tostring(id) .. "\n" .. then_ .. "\nnot\n" .. trees[id]!
        end
      end
      for _, id in ipairs(ids) do
        assert(volume:drop(id))
      end
      assert(volume:close())
      local db <close> = assert(Sqlite.open(path))
      local kept = assert(db:one("SELECT (SELECT count(*) FROM file_was) + (SELECT count(*) FROM piece_was) + (SELECT count(*) FROM block)")):integer(1)
      return kept == 0, tostring(kept) .. " rows are kept for no snapshot"
    end,
    requires = { "restored" },
  })
end
