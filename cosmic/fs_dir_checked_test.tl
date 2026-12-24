--- [`Fs.dir`]'s writes, [`Fs.create`] and [`Fs.write_new`] against I/O failures the checked core's fault
--- points make. Another core has no fault points, so this module requires
--- `checked`.

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local testing = require("internal.cosmic.testing")

Test.policy{ requires = { "checked" } }

--- A write or a rename that fails leaves the file as it was, and no
--- temporary file beside it.
local function test_a_failed_write_leaves_no_temporary_file(tmp: string)
  local d <close> = assert(Fs.dir((assert(sys.realpath(tmp)))))
  assert(d:write("a", "before"))
  for _, point in ipairs({ "write", "renameat" }) do
    testing.fail_at(point)
    local wrote, why = d:write("a", "after")
    assert(not testing.fail_at(), point .. " was never reached")
    assert(wrote == nil and why.errno == sys.ENOSPC, tostring(why))
    assert(table.concat(assert(Fs.list(tmp)), " ") == "a", point .. " left a file")
    assert(d:read("a") == "before", point)
  end
end

--- A small write that [`Fs.create`] held back fails where it is written at last: `sync` and `close` say so, the path
--- keeps what it had and no temporary file is left.
local function test_a_failed_write_that_was_held_back_is_reported(tmp: string)
  local path = tmp .. "/a"
  assert(Fs.write(path, "before"))
  for _, synced in ipairs({ true, false }) do
    local file = assert(Fs.create(path))
    assert(file:write("after"))
    testing.fail_at("write")
    if synced then
      local flushed, why = file:sync()
      assert(flushed == nil and why.errno == sys.ENOSPC, tostring(why))
      local more, more_why = file:write("more")
      assert(more == nil and more_why.errno == sys.ENOSPC, tostring(more_why))
    end
    local closed, close_why = file:close()
    assert(not testing.fail_at(), "write was never reached")
    assert(closed == nil and close_why.errno == sys.ENOSPC, tostring(close_why))
    assert(Fs.read(path) == "before")
    assert(table.concat(assert(Fs.list(tmp)), " ") == "a", "a file is left")
  end
end

--- Where the file system has no move that never replaces, `write_new` links the new file into its place: it still
--- replaces nothing and leaves no temporary file.
local function test_write_new_without_the_move(tmp: string)
  testing.fail_at("rename_new")
  assert(Fs.write_new(tmp .. "/new", "first"))
  assert(not testing.fail_at(), "rename_new was never reached")
  testing.fail_at("rename_new")
  local wrote, why = Fs.write_new(tmp .. "/new", "second")
  assert(not testing.fail_at(), "rename_new was never reached again")
  assert(wrote == nil and why.errno == sys.EEXIST, tostring(why))
  assert(Fs.read(tmp .. "/new") == "first")
  assert(table.concat(assert(Fs.list(tmp)), " ") == "new")
end

--- Where the file system takes no hard link either, `write_new` makes the file in place: it still replaces
--- nothing and leaves no temporary file.
local function test_write_new_makes_the_file_in_place_where_no_link_is_taken(tmp: string)
  local path = tmp .. "/key"
  testing.fail_at("rename_new_no_link")
  assert(Fs.write_new(path, "secret", 0x180))
  assert(not testing.fail_at(), "the write never reached rename_new")
  assert(Fs.read(path) == "secret")
  assert((assert(sys.stat(path)).mode & 0x1ff) == 0x180)
  testing.fail_at("rename_new_no_link")
  local again, why = Fs.write_new(path, "other")
  assert(not testing.fail_at(), "the write never reached rename_new")
  assert(again == nil and why.errno == sys.EEXIST, tostring(why))
  assert(Fs.read(path) == "secret")
  assert(table.concat(assert(Fs.list(tmp)), " ") == "key")
end
