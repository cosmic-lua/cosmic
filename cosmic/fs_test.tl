local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local Bench = require("cosmic.bench")
local Rand = require("cosmic.rand")

-- `setid`: two tests set a setuid and setgid mode, which a worker's filter
-- refuses otherwise.
Test.policy{ grants = { { calls = "setid" } } }

--- A read that fails returns nil and a failure that names the path and the errno.
local function test_read_answers_a_failure_with_the_path_and_the_errno(tmp: string)
  local text, why = Fs.read(tmp .. "/absent")
  assert(text == nil)
  assert(why.errno == sys.ENOENT, tostring(why.errno))
  assert(why.path == tmp .. "/absent", tostring(why.path))
  assert(tostring(why) == tmp .. "/absent: " .. why.message, tostring(why))
  assert(Fs.write(tmp .. "/present", "x"))
  assert(assert(Fs.read(tmp .. "/present")) == "x")
end

--- A read with a limit stops there, even on a file with no end.
local function test_read_with_a_limit_stops_at_the_limit(tmp: string)
  assert(Fs.write(tmp .. "/ten", "0123456789"))
  assert(Fs.read(tmp .. "/ten", 4)! == "0123")
  assert(Fs.read(tmp .. "/ten", 0)! == "")
  assert(Fs.read(tmp .. "/ten", 99)! == "0123456789")
  -- /dev/zero never ends: the limit alone ends the read.
  assert(Fs.read("/dev/zero", 70000)! == ("\0"):rep(70000))
end

local function test_stat_answers_a_failure_with_the_path_and_the_errno(tmp: string)
  local st, why = Fs.stat(tmp .. "/absent")
  assert(st == nil)
  assert(why.errno == sys.ENOENT, tostring(why.errno))
  assert(why.path == tmp .. "/absent", tostring(why.path))
  assert(Fs.write(tmp .. "/present", "xy"))
  assert(assert(Fs.stat(tmp .. "/present")).size == 2)
end

--- [`Fs.stat`] describes what a link leads to and [`Fs.lstat`] the link, one that leads nowhere too.
local function test_lstat_describes_the_link_itself(tmp: string)
  assert(Fs.write(tmp .. "/file", "xy"))
  assert(Fs.symlink(tmp .. "/file", tmp .. "/link"))
  assert(Fs.symlink(tmp .. "/nowhere", tmp .. "/dangling"))
  assert(assert(Fs.stat(tmp .. "/link")).kind == "file")
  assert(assert(Fs.lstat(tmp .. "/link")).kind == "link")
  assert(assert(Fs.lstat(tmp .. "/file")).kind == "file")
  assert(Fs.stat(tmp .. "/dangling") == nil)
  assert(assert(Fs.lstat(tmp .. "/dangling")).kind == "link")
  local st, why = Fs.lstat(tmp .. "/absent")
  assert(st == nil and why.errno == sys.ENOENT and why.path == tmp .. "/absent", tostring(why))
end

local function test_list_and_absolute_answer_a_failure_with_the_path_and_the_errno(tmp: string)
  local names, list_why = Fs.list(tmp .. "/absent")
  assert(names == nil and list_why.errno == sys.ENOENT and list_why.path == tmp .. "/absent", tostring(list_why))
  local real, real_why = Fs.absolute(tmp .. "/absent")
  assert(real == nil and real_why.errno == sys.ENOENT and real_why.path == tmp .. "/absent", tostring(real_why))
  assert(#assert(Fs.list(tmp)) == 0)
end

local function test_write_answers_a_failure_with_the_path_and_the_errno(tmp: string)
  local wrote, why = Fs.write(tmp .. "/absent/file", "x")
  assert(not wrote and why.errno == sys.ENOENT and why.path == tmp .. "/absent/file", tostring(why))
end

local function test_status_tells_a_missing_path_from_a_failure(tmp: string)
  local file = tmp .. "/file"
  assert(Fs.write(file, "contents"))

  local found = assert(Fs.status(file))
  assert(found.exists and not found.is_dir and assert(found.stat).size == 8)
  local directory = assert(Fs.status(tmp))
  assert(directory.exists and directory.is_dir and assert(directory.stat).kind == "dir")

  for _, path in ipairs({ tmp .. "/missing", file .. "/child", tmp .. "/missing/child" }) do
    local missing = assert(Fs.status(path))
    assert(not missing.exists and not missing.is_dir and missing.stat == nil, path)
  end

  local too_long = tmp .. "/" .. string.rep("x", 300)
  local unknown, why = Fs.status(too_long)
  assert(unknown == nil and why.path == too_long and why.errno ~= 0, tostring(why))
end

local function test_remove_tolerates_absence_but_reports_other_errors(tmp: string)
  local missing = tmp .. "/missing"
  assert(Fs.remove(missing))

  local file = tmp .. "/file"
  assert(Fs.write(file, "contents"))
  assert(Fs.remove(file .. "/child"))
  assert(Fs.remove(file))
  assert(not assert(Fs.status(file)).exists)

  local too_long = tmp .. "/" .. string.rep("x", 300)
  local failed, trouble = Fs.remove(too_long)
  assert(not failed and trouble.path == too_long)
end

local function test_write_leaves_the_old_fixed_neighbor_untouched(tmp: string)
  local path = tmp .. "/target"
  local neighbor = path .. ".writing"
  assert(Fs.write(path, "old"))
  assert(Fs.write(neighbor, "belongs to somebody else"))
  assert(Fs.write(path, "new"))
  assert(assert(Fs.read(path)) == "new")
  assert(assert(Fs.read(neighbor)) == "belongs to somebody else")
end

local function test_interleaved_writers_have_distinct_temporary_files(tmp: string)
  local path = tmp .. "/target"
  assert(Fs.write(path, "old"))
  local real_open_temporary = sys.open_temporary
  local real_write = sys.write
  local temporaries: mut {string} = {}
  local nested: boolean = false
  sys.open_temporary = function(destination: string, mode?: integer): (sys.TemporaryFile) | (nil, string, integer) -- checked: field_fixed
    local file, trouble, number = real_open_temporary(destination, mode)
    if file == nil then return nil, trouble, number end
    temporaries[#temporaries + 1] = file.path
    return file
  end
  sys.write = function(fd: integer, data: string, from?: integer, count?: integer): (integer) | (nil, string, integer) -- checked: field_fixed
    if not nested then
      nested = true
      assert(Fs.write(path, "inner"))
    end
    return real_write(fd, data, from, count)
  end
  local ok, trouble = Fs.write(path, "outer")
  sys.write = real_write -- checked: field_fixed
  sys.open_temporary = real_open_temporary -- checked: field_fixed
  assert(ok, trouble)
  assert(#temporaries == 2 and temporaries[1] ~= temporaries[2])
  assert(assert(Fs.read(path)) == "outer")
end

local function test_write_failure_preserves_destination_and_cleans_its_temp(tmp: string)
  local path = tmp .. "/target"
  assert(Fs.write(path, "old"))
  local real_write = sys.write
  local created: string = ""
  local real_open_temporary = sys.open_temporary
  sys.open_temporary = function(destination: string, mode?: integer): (sys.TemporaryFile) | (nil, string, integer) -- checked: field_fixed
    local file, trouble, number = real_open_temporary(destination, mode)
    if file == nil then return nil, trouble, number end
    created = file.path
    return file
  end
  sys.write = function(_fd: integer, _data: string): (integer) | (nil, string, integer) -- checked: field_fixed
    return nil, "injected write failure", 0
  end
  local ok, trouble = Fs.write(path, "new")
  sys.write = real_write -- checked: field_fixed
  sys.open_temporary = real_open_temporary -- checked: field_fixed
  assert(not ok and tostring(trouble) == path .. ": injected write failure", tostring(trouble))
  assert(assert(Fs.read(path)) == "old")
  assert(created ~= "" and not assert(Fs.status(created)).exists)
end

local function test_close_failure_preserves_destination_and_cleans_its_temp(tmp: string)
  local path = tmp .. "/target"
  assert(Fs.write(path, "old"))
  local real_close = sys.close
  local real_open_temporary = sys.open_temporary
  local created: string = ""
  local injected_fd: integer = -1
  sys.open_temporary = function(destination: string, mode?: integer): (sys.TemporaryFile) | (nil, string, integer) -- checked: field_fixed
    local file, trouble, number = real_open_temporary(destination, mode)
    if file == nil then return nil, trouble, number end
    created = file.path
    injected_fd = file.fd
    return file
  end
  sys.close = function(fd: integer): (true) | (false, string, integer) -- checked: field_fixed
    if fd == injected_fd then
      local _, _ = real_close(fd)
      return false, "injected close failure", 0
    end
    return real_close(fd)
  end
  local ok, trouble = Fs.write(path, "new")
  sys.close = real_close -- checked: field_fixed
  sys.open_temporary = real_open_temporary -- checked: field_fixed
  assert(not ok and tostring(trouble) == path .. ": injected close failure", tostring(trouble))
  assert(assert(Fs.read(path)) == "old")
  assert(created ~= "" and not assert(Fs.status(created)).exists)
end

local function test_rename_failure_preserves_destination_and_cleans_its_temp(tmp: string)
  local path = tmp .. "/target"
  assert(Fs.write(path, "old"))
  local real_rename = sys.rename
  local real_open_temporary = sys.open_temporary
  local created: string = ""
  sys.open_temporary = function(destination: string, mode?: integer): (sys.TemporaryFile) | (nil, string, integer) -- checked: field_fixed
    local file, trouble, number = real_open_temporary(destination, mode)
    if file == nil then return nil, trouble, number end
    created = file.path
    return file
  end
  sys.rename = function(_from: string, _to: string): (true) | (false, string, integer) -- checked: field_fixed
    return false, "injected rename failure", sys.EACCES
  end
  local ok, trouble = Fs.write(path, "new")
  sys.rename = real_rename -- checked: field_fixed
  sys.open_temporary = real_open_temporary -- checked: field_fixed
  assert(not ok and trouble.errno == sys.EACCES and trouble.path == path, tostring(trouble))
  assert(assert(Fs.read(path)) == "old")
  assert(created ~= "" and not assert(Fs.status(created)).exists)
end

local function test_a_failed_rename_names_both_paths(tmp: string)
  local ok, why = Fs.rename(tmp .. "/absent", tmp .. "/b")
  assert(not ok and why.path == tmp .. "/absent" and why.errno == sys.ENOENT)
  assert(tostring(why) == tmp .. "/absent: rename to " .. tmp .. "/b: No such file or directory", tostring(why))
end

--- A file begun with `create` is a stage of `write`: nothing is at the
--- path until `close`, `abort` leaves the old file, and a failure is
--- sticky and names the caller's path, never the temporary file's.
local function test_create_stages_a_file_until_it_is_closed(tmp: string)
  local path = tmp .. "/target"
  assert(Fs.write(path, "old"))
  local file = assert(Fs.create(path))
  assert(file:write("ne"))
  assert(file:write("w"))
  assert(file:sync())
  assert(assert(Fs.read(path)) == "old")
  assert(file:close())
  local closed_again, _ = file:close()
  assert(closed_again, "a second close is harmless")
  assert(assert(Fs.read(path)) == "new")
  local again, trouble = file:write("more")
  assert(not again and tostring(trouble) == path .. ": the file is closed", tostring(trouble))
  local draft = assert(Fs.create(path))
  assert(draft:write("discarded"))
  assert(draft:abort())
  assert(draft:abort())
  local closed_after_abort, _ = draft:close()
  assert(closed_after_abort, "a close after abort renames nothing and answers true")
  assert(assert(Fs.read(path)) == "new")
  assert(#assert(Fs.list(tmp)) == 1, "a temporary file was left behind")
end

local function test_create_failures_name_the_path_and_stay(tmp: string)
  local path = tmp .. "/target"
  local real_write = sys.write
  local file = assert(Fs.create(path))
  sys.write = function(_fd: integer, _data: string): (integer) | (nil, string, integer) -- checked: field_fixed
    return nil, "injected write failure", 0
  end
  -- Large enough to be written at once, not held back.
  local ok, trouble = file:write(("data"):rep(25000))
  sys.write = real_write -- checked: field_fixed
  assert(not ok and tostring(trouble) == path .. ": injected write failure", tostring(trouble))
  local again, again_trouble = file:write("data")
  assert(not again and again_trouble == trouble, tostring(again_trouble))
  local synced, sync_trouble = file:sync()
  assert(not synced and sync_trouble == trouble, tostring(sync_trouble))
  local closed, close_trouble = file:close()
  assert(not closed and close_trouble == trouble, tostring(close_trouble))
  assert(not assert(Fs.status(path)).exists and #assert(Fs.list(tmp)) == 0, "a failed file was left behind")
  local missing = tmp .. "/missing/target"
  local made, make_trouble = Fs.create(missing)
  assert(made == nil and make_trouble.path == missing and make_trouble.errno ~= 0, tostring(make_trouble))
end

local function test_write_rejects_zero_progress(tmp: string)
  local path = tmp .. "/stream"
  local out = assert(Fs.open_write(path))
  local real_write = sys.write
  sys.write = function(_fd: integer, _data: string): (integer) | (nil, string, integer) -- checked: field_fixed
    return 0
  end
  local ok, trouble = out:write("data")
  sys.write = real_write -- checked: field_fixed
  assert(out:close())
  assert(not ok and tostring(trouble) == "fs: write made no progress" and trouble.errno == 0)
end

local function test_cache_dir_has_no_shared_fallback()
  for _, environment in ipairs({ {}, { HOME = "" }, { XDG_CACHE_HOME = "rel", HOME = "also/rel" } }) do -- checked: literal_needs_type
    local dir, trouble = Fs.cache_dir("tool", { environment = environment })
    assert(dir == nil and tostring(trouble):find("no cache directory", 1, true) ~= nil, tostring(dir))
  end
end

local function test_cache_dir_is_made_private_under_xdg_or_home(tmp: string)
  local dir = assert(Fs.cache_dir("tool", { environment = { XDG_CACHE_HOME = tmp .. "/xdg", HOME = tmp .. "/home" } }))
  assert(dir == tmp .. "/xdg/cosmic/tool", dir)
  for _, path in ipairs({ tmp .. "/xdg/cosmic", dir }) do
    local st = assert(Fs.stat(path))
    assert(st.uid == sys.getuid() and (st.mode & 0x3f) == 0, path)
  end
  -- a relative XDG_CACHE_HOME is ignored, as the XDG spec says
  dir = assert(Fs.cache_dir("tool", { environment = { XDG_CACHE_HOME = "rel", HOME = tmp .. "/home" } }))
  assert(dir == tmp .. "/home/.cache/cosmic/tool", dir)
end

--- With `make = false` only the name is returned, from the environment,
--- where the default makes the directories and holds them to a private
--- owner.
local function test_cache_dir_without_make_makes_and_checks_nothing(tmp: string)
  local environment = { XDG_CACHE_HOME = tmp .. "/xdg" }
  local named = assert(Fs.cache_dir("tool", { environment = environment, make = false }))
  assert(named == tmp .. "/xdg/cosmic/tool", named)
  assert(not assert(Fs.status(tmp .. "/xdg")).exists, "the name alone made a directory")
  assert(assert(Fs.cache_dir("tool", { environment = environment })) == named)
  assert(assert(Fs.status(named)).is_dir, "the default did not make it")
  assert(sys.chmod(named, 0x1ff))
  local refused, _ = Fs.cache_dir("tool", { environment = environment })
  assert(refused == nil)
  assert(assert(Fs.cache_dir("tool", { environment = environment, make = false })) == named,
    "the name alone looked at the directory")
  local none, trouble = Fs.cache_dir("tool", { environment = {}, make = false })
  assert(none == nil and tostring(trouble):find("no cache directory", 1, true) ~= nil, tostring(none))
end

local function test_cache_dir_refuses_one_others_can_write_to(tmp: string)
  local environment = { XDG_CACHE_HOME = tmp }
  assert(Fs.cache_dir("tool", { environment = environment }))
  assert(sys.chmod(tmp .. "/cosmic/tool", 0x1ff))
  local dir, trouble = Fs.cache_dir("tool", { environment = environment })
  assert(dir == nil and tostring(trouble):find("writable by its group or others", 1, true) ~= nil, tostring(trouble))
  assert(sys.chmod(tmp .. "/cosmic", 0x1f8))
  dir, trouble = Fs.cache_dir("other", { environment = environment })
  assert(dir == nil and tostring(trouble) == tmp .. "/cosmic: writable by its group or others", tostring(trouble))
  assert(Fs.write(tmp .. "/plain", ""))
  dir, trouble = Fs.cache_dir("tool", { environment = { XDG_CACHE_HOME = tmp .. "/plain" } })
  assert(dir == nil, tostring(dir))
end

--- Each directory `mkdirs` makes has the mode it was given from the
--- start; one that is there keeps its own.
local function test_mkdirs_makes_each_directory_with_the_mode_given(tmp: string)
  assert(sys.mkdir(tmp .. "/there"))
  assert(sys.chmod(tmp .. "/there", 0x1ed))
  assert(Fs.mkdirs(tmp .. "/there/a/b", 0x1c0))
  for _, path in ipairs({ tmp .. "/there/a", tmp .. "/there/a/b" }) do
    assert((assert(Fs.stat(path)).mode & 0x1ff) == 0x1c0, path)
  end
  assert((assert(Fs.stat(tmp .. "/there")).mode & 0x1ff) == 0x1ed, "a directory there took the mode")
  assert(Fs.mkdirs(tmp .. "/there/a", 0x1ff))
  assert((assert(Fs.stat(tmp .. "/there/a")).mode & 0x1ff) == 0x1c0, "a directory there took the mode")
end

--- The mode is the directory's as `mkdir` makes it, less the umask, not
--- set after it: under a umask of 022, 0777 makes 0755, where a chmod
--- after would make 0777.
local function test_mkdirs_gives_the_mode_at_mkdir_less_the_umask(tmp: string)
  local before = sys.umask(0x12)
  local made, why = Fs.mkdirs(tmp .. "/open/inner", 0x1ff)
  sys.umask(before)
  assert(made, tostring(why))
  for _, path in ipairs({ tmp .. "/open", tmp .. "/open/inner" }) do
    assert((assert(Fs.stat(path)).mode & 0x1ff) == 0x1ed, path)
  end
end

local function test_program_cache_dir_refuses_one_others_can_write_to(tmp: string)
  local environment = { XDG_CACHE_HOME = tmp }
  local dir = assert(Fs.program_cache_dir("prog", { environment = environment }))
  assert(sys.chmod(dir, 0x1fd))
  local none, why = Fs.program_cache_dir("prog", { environment = environment })
  assert(none == nil and tostring(why) == dir .. ": writable by its group or others", tostring(why))
end

local function test_data_dir_is_made_private_under_xdg_or_home(tmp: string)
  local dir = assert(Fs.data_dir("prog", { environment = { XDG_DATA_HOME = tmp .. "/xdg", HOME = tmp .. "/home" } }))
  assert(dir == tmp .. "/xdg/prog", dir)
  local st = assert(Fs.stat(dir))
  assert(st.uid == sys.getuid() and (st.mode & 0x3f) == 0, dir)
  -- a relative XDG_DATA_HOME is ignored, as the XDG spec says
  dir = assert(Fs.data_dir("prog", { environment = { XDG_DATA_HOME = "rel", HOME = tmp .. "/home" } }))
  assert(dir == tmp .. "/home/.local/share/prog", dir)
  local unset: {{string:string}} = { {}, { XDG_DATA_HOME = "rel", HOME = "also/rel" } }
  for _, environment in ipairs(unset) do
    local none, trouble = Fs.data_dir("prog", { environment = environment, make = false })
    assert(none == nil and tostring(trouble):find("no data directory", 1, true) ~= nil, tostring(none))
  end
end

local function test_state_dir_is_made_private_under_xdg_or_home(tmp: string)
  local dir = assert(Fs.state_dir("prog", { environment = { XDG_STATE_HOME = tmp .. "/xdg", HOME = tmp .. "/home" } }))
  assert(dir == tmp .. "/xdg/prog", dir)
  local st = assert(Fs.stat(dir))
  assert(st.uid == sys.getuid() and (st.mode & 0x3f) == 0, dir)
  dir = assert(Fs.state_dir("prog", { environment = { XDG_STATE_HOME = "rel", HOME = tmp .. "/home" } }))
  assert(dir == tmp .. "/home/.local/state/prog", dir)
  local none, trouble = Fs.state_dir("prog", { environment = {}, make = false })
  assert(none == nil and tostring(trouble):find("no state directory", 1, true) ~= nil, tostring(none))
end

local function test_data_dir_refuses_one_others_can_write_to_and_names_that_are_not_one(tmp: string)
  local environment = { XDG_DATA_HOME = tmp }
  local named = assert(Fs.data_dir("prog", { environment = environment, make = false }))
  assert(not assert(Fs.status(named)).exists, "the name alone made a directory")
  assert(assert(Fs.data_dir("prog", { environment = environment })) == named)
  assert(sys.chmod(named, 0x1ff))
  local dir, trouble = Fs.data_dir("prog", { environment = environment })
  assert(dir == nil and tostring(trouble) == named .. ": writable by its group or others", tostring(trouble))
  for _, name in ipairs({ "", ".", "..", "a/b" }) do
    local none, why = Fs.data_dir(name, { environment = environment })
    assert(none == nil and tostring(why):find("is not the name of one directory", 1, true) ~= nil, name)
  end
end

local function test_program_cache_dir_is_outside_cosmics_own(tmp: string)
  local environment = { XDG_CACHE_HOME = tmp .. "/xdg", HOME = tmp .. "/home" }
  local dir = assert(Fs.program_cache_dir("prog", { environment = environment }))
  assert(dir == tmp .. "/xdg/prog", dir)
  assert((assert(Fs.stat(dir)).mode & 0x3f) == 0, dir)
  assert(not assert(Fs.status(tmp .. "/xdg/cosmic")).exists, "made cosmic's own")
  dir = assert(Fs.program_cache_dir("prog", { environment = { HOME = tmp .. "/home" }, make = false }))
  assert(dir == tmp .. "/home/.cache/prog", dir)
  local none, trouble = Fs.program_cache_dir("a/b", { environment = environment })
  assert(none == nil and tostring(trouble):find("is not the name of one directory", 1, true) ~= nil, tostring(none))
end

local function test_mkdirs_with_a_trailing_slash_makes_every_parent()
  local root = assert(Fs.mkdtemp("mkdirs"))
  local ok, trouble = Fs.mkdirs(root .. "/a/b/c/")
  assert(ok, trouble)
  assert(assert(Fs.status(root .. "/a/b/c")).is_dir)
end

--- A link to nothing is something at the path: mkdirs says it exists,
--- not that nothing is there.
local function test_mkdirs_on_a_dangling_link_says_it_exists(tmp: string)
  local link = tmp .. "/dangling"
  assert(Fs.symlink(tmp .. "/nowhere", link))
  local made, why = Fs.mkdirs(link)
  assert(not made and why.errno == sys.EEXIST and why.path == link)
end

local function test_symlink_and_set_mtime_answer_a_failure_with_the_path_and_the_errno(tmp: string)
  local taken = tmp .. "/taken"
  assert(Fs.write(taken, "x"))
  local linked, link_why = Fs.symlink("anywhere", taken)
  assert(not linked and link_why.path == taken and link_why.errno == sys.EEXIST)
  local missing = tmp .. "/missing"
  local set, set_why = Fs.set_mtime(missing, 1000)
  assert(not set and set_why.path == missing and set_why.errno == sys.ENOENT)
end

local function test_open_and_read_return_a_failure_with_the_errno(tmp: string)
  local missing = tmp .. "/missing"
  local fd, why = Fs.open_read(missing)
  assert(fd == nil and why.errno == sys.ENOENT and why.path == missing, tostring(why))
  local wfd, wwhy = Fs.open_write(tmp .. "/none/file")
  assert(wfd == nil and wwhy.errno == sys.ENOENT and wwhy.path == tmp .. "/none/file", tostring(wwhy))
  local closed = assert(Fs.open_write(tmp .. "/file"))
  assert(closed:close())
  local data, twhy = closed:read(1)
  assert(data == nil and twhy.errno == sys.EBADF and twhy.path == nil, tostring(twhy))
  assert(tostring(twhy) == twhy.message)
end

local function test_symlink_and_readlink_round_trip(tmp: string)
  local target = tmp .. "/target"
  local link = tmp .. "/link"
  assert(Fs.write(target, "contents"))
  assert(Fs.symlink(target, link))

  assert(assert(Fs.readlink(link)) == target)

  -- The link resolves through to the target's contents.
  assert(assert(Fs.read(link)) == "contents")

  local missing, missing_trouble = Fs.readlink(tmp .. "/missing")
  assert(missing == nil and missing_trouble.path == tmp .. "/missing" and missing_trouble.errno == sys.ENOENT)
end

--- The modification time is set to the nanosecond, and the access
--- time is left as it was.
local function test_set_mtime_sets_nanoseconds_and_leaves_the_access_time(tmp: string)
  local path = tmp .. "/file"
  assert(Fs.write(path, "contents"))
  assert(sys.utimensat(path, 1000, 7))
  assert(Fs.set_mtime(path, 2000, 123456789))
  local st = assert(sys.stat(path))
  assert(st.mtime == 2000 and st.mtime_ns == 123456789, tostring(st.mtime) .. "." .. tostring(st.mtime_ns))
  assert(st.atime == 1000 and st.atime_ns == 7, tostring(st.atime) .. "." .. tostring(st.atime_ns))
end

--- A whole second is the default, and nanoseconds out of range are a
--- mistake that raises rather than a time to set.
local function test_set_mtime_defaults_to_a_whole_second_and_checks_ns(tmp: string)
  local path = tmp .. "/file"
  assert(Fs.write(path, "contents"))
  assert(Fs.set_mtime(path, 3000, 5))
  assert(Fs.set_mtime(path, 4000))
  local st = assert(sys.stat(path))
  assert(st.mtime == 4000 and st.mtime_ns == 0, tostring(st.mtime) .. "." .. tostring(st.mtime_ns))
  Test.raises(function() local _, _ = Fs.set_mtime(path, 4000, 1000000000) end, "fs: nanoseconds are outside [0, 1e9)")
  Test.raises(function() local _, _ = Fs.set_mtime(path, 4000, -1) end)
end

--- A file being written takes its time before it is at its path, and has
--- it there; one that is closed takes none.
local function test_a_staged_file_takes_its_mtime_before_close(tmp: string)
  local path = tmp .. "/file"
  local w = assert(Fs.create(path))
  assert(w:write("contents"))
  assert(w:set_mtime(2000, 123456789))
  assert(not Fs.status(path)!.exists)
  Test.raises(function() local _, _ = w:set_mtime(2000, 1000000000) end, "fs: nanoseconds are outside [0, 1e9)")
  assert(w:close())
  local st = assert(sys.stat(path))
  assert(st.mtime == 2000 and st.mtime_ns == 123456789, tostring(st.mtime) .. "." .. tostring(st.mtime_ns))
  local late, why = w:set_mtime(3000)
  assert(late == nil and tostring(why) == path .. ": the file is closed", tostring(why))
  assert(assert(sys.stat(path)).mtime == 2000)
end

local function test_chmod_sets_the_bits_stat_reads_back(tmp: string)
  local path = tmp .. "/file"
  assert(Fs.write(path, "contents", 0x1a4))
  local bits = 0x9c0
  local set, trouble = Fs.chmod(path, bits)
  assert(set, tostring(trouble))
  assert((assert(Fs.stat(path)).mode & 0xfff) == bits)
  assert(Fs.chmod(path, 0))
  assert((assert(Fs.stat(path)).mode & 0xfff) == 0)

  Test.raises(function() local _, _ = Fs.chmod(path, -1) end)
  Test.raises(function() local _, _ = Fs.chmod(path, 0x1000) end)
  assert((assert(Fs.stat(path)).mode & 0xfff) == 0)

  local missing, missing_trouble = Fs.chmod(tmp .. "/missing", 0x1a4)
  assert(not missing and missing_trouble.path == tmp .. "/missing" and missing_trouble.errno == sys.ENOENT)
end

local function test_sync_reports_bad_descriptor(tmp: string)
  local path = tmp .. "/file"
  local opened = assert(Fs.open_write(path))
  assert(opened:sync())
  assert(opened:close())

  local failed, failed_why = opened:sync()
  assert(not failed and failed_why.errno == sys.EBADF and failed_why.path == nil, tostring(failed_why))
end

local function test_scratch_is_private_and_removed_when_closed(tmp: string)
  local path: string
  do
    local scratch <close> = assert(Fs.scratch(tmp))
    path = scratch.path
    assert(Fs.dirname(path) == tmp and Fs.basename(path):match("^%.scratch%.%w+$") ~= nil, path)
    assert((assert(Fs.stat(path)).mode & 0x1ff) == 0x1c0, "private to its user")
    assert(Fs.write(path .. "/payload", "x"))
  end
  assert(not assert(Fs.status(path)).exists)
  -- The gate stays: every creator and sweeper must lock one inode.
  assert(table.concat(assert(Fs.list(tmp)), " ") == ".scratch-gate")
end

local function test_scratch_holds_its_owner_lock_while_open(tmp: string)
  local scratch <close> = assert(Fs.scratch(tmp))
  local other = assert(sys.open(scratch.path .. "/owner", sys.O_RDWR))
  local locked, _ = sys.flock(other, "exclusive", 0)
  assert(not locked, "another opener of the owner file must not get its lock")
  local _, _ = sys.close(other)
end

--- A lock wait of 0 asks once and does not wait: a lock held fails at
--- once, where a wait rounded up to the next millisecond would take one.
--- Only the quickest of many is held to it, so a stall cannot fail it.
local function test_a_flock_of_zero_milliseconds_does_not_wait(tmp: string)
  local path = tmp .. "/held"
  assert(Fs.write(path, ""))
  local holder = assert(sys.open(path, sys.O_RDWR))
  local other = assert(sys.open(path, sys.O_RDWR))
  assert(sys.flock(holder, "exclusive", 0))
  local quickest = Clock.ms(1)
  for _ = 1, 200 do
    local began = Clock.monotonic_ns()
    local locked, _ = sys.flock(other, "exclusive", 0)
    local took = Clock.monotonic_ns() - began
    assert(not locked, "the lock is held")
    if took < quickest then quickest = took end
  end
  local _, _ = sys.close(other)
  local _, _ = sys.close(holder)
  assert(quickest < Clock.ms(1) // 2, "the quickest of 200 tries took " .. tostring(quickest) .. " ns")
end

local function test_scratch_is_removed_when_its_block_raises(tmp: string)
  local seen: mut {string} = {}
  Test.raises(function()
    local scratch <close> = assert(Fs.scratch(tmp))
    seen[#seen + 1] = scratch.path
    do
      assert(assert(Fs.status(scratch.path)).exists)
    end
    error("raised inside the block")
  end, "raised inside the block")
  assert(#seen == 1 and not assert(Fs.status(assert(seen[1]))).exists, "the directory outlived the raise")
end

local function test_a_second_close_of_a_scratch_leaves_a_reused_descriptor(tmp: string)
  local scratch = assert(Fs.scratch(tmp))
  local owner = scratch.owner
  scratch:__close()
  local opened: mut {integer} = {}
  local reused: integer?
  for i = 1, 64 do
    local fd = assert(sys.open(tmp .. "/reused" .. tostring(i), sys.O_RDWR | sys.O_CREAT, 0x180))
    opened[#opened + 1] = fd
    if fd == owner then
      reused = fd
      break
    end
  end
  assert(reused ~= nil, "open hands the freed descriptor out again")
  scratch:__close()
  assert(sys.fstat(reused) ~= nil, "a second close must not close the descriptor open reused")
  for _, fd in ipairs(opened) do
    local _, _ = sys.close(fd)
  end
end

local function test_scratch_sweeps_only_a_provably_dead_owner(tmp: string)
  local dead = tmp .. "/.scratch.dead"
  assert(Fs.mkdirs(dead))
  assert(Fs.write(dead .. "/owner", ""))
  assert(Fs.write(dead .. "/payload", "x"))
  local missing = tmp .. "/.scratch.missing"
  assert(Fs.mkdirs(missing))
  local legacy = tmp .. "/.work.2147483646"
  assert(Fs.mkdirs(legacy))
  local first <close> = assert(Fs.scratch(tmp))
  assert(not assert(Fs.status(dead)).exists, "an owner nobody holds is dead")
  assert(assert(Fs.status(missing)).exists, "no owner file says nothing")
  assert(assert(Fs.status(legacy)).exists, "a name that is not ours is left alone")
  local second <close> = assert(Fs.scratch(tmp))
  assert(second.path ~= first.path)
  assert(assert(Fs.status(first.path)).exists, "a live owner is never swept")
end

local function test_scratch_in_a_missing_directory_names_it(tmp: string)
  local missing = tmp .. "/missing"
  local scratch, why = Fs.scratch(missing)
  assert(scratch == nil and tostring(why):find(missing, 1, true) ~= nil, tostring(why))
  assert(not assert(Fs.status(missing)).exists)
end

local function test_remove_tree_removes_everything_but_follows_no_link(tmp: string)
  local outside = tmp .. "/outside"
  assert(Fs.mkdirs(outside))
  assert(Fs.write(outside .. "/keep", "kept"))
  local tree = tmp .. "/tree"
  assert(Fs.mkdirs(tree .. "/a/b"))
  assert(Fs.write(tree .. "/a/b/file", "gone"))
  assert(Fs.write(tree .. "/top", "gone"))
  assert(Fs.symlink(outside, tree .. "/a/link"))
  assert(Fs.remove_tree(tree))
  assert(not assert(Fs.status(tree)).exists)
  assert(assert(Fs.read(outside .. "/keep")) == "kept", "a link was followed")
  -- Already gone is not a failure, and neither is a plain file.
  assert(Fs.remove_tree(tree))
  assert(Fs.remove_tree(outside .. "/keep"))
  assert(not assert(Fs.status(outside .. "/keep")).exists)
end

local function test_remove_tree_of_a_link_removes_the_link_and_walks_a_deep_tree(tmp: string)
  local outside = tmp .. "/outside"
  assert(Fs.mkdirs(outside .. "/inner"))
  assert(Fs.write(outside .. "/inner/keep", "kept"))
  assert(Fs.symlink(outside, tmp .. "/link"))
  assert(Fs.remove_tree(tmp .. "/link"))
  assert(not assert(Fs.status(tmp .. "/link")).exists and assert(Fs.read(outside .. "/inner/keep")) == "kept")
  -- A directory of links to directories, and one of wide and deep names.
  local tree = tmp .. "/deep"
  local path = tree
  for i = 1, 40 do
    path = path .. "/d" .. tostring(i)
  end
  assert(Fs.mkdirs(path))
  for i = 1, 300 do
    assert(Fs.write(tree .. "/f" .. tostring(i), "x"))
    assert(Fs.symlink(outside .. "/inner", tree .. "/l" .. tostring(i)))
  end
  assert(Fs.remove_tree(tree))
  assert(not assert(Fs.status(tree)).exists and assert(Fs.read(outside .. "/inner/keep")) == "kept")
end

local function test_remove_tree_under_a_file_is_gone_and_a_trailing_slash_does_not_follow_a_link(tmp: string)
  assert(Fs.write(tmp .. "/file", "x"))
  assert(Fs.remove_tree(tmp .. "/file/sub"))
  assert(assert(Fs.read(tmp .. "/file")) == "x")
  local outside = tmp .. "/outside"
  assert(Fs.mkdirs(outside .. "/inner"))
  assert(Fs.write(outside .. "/inner/keep", "kept"))
  assert(Fs.symlink(outside, tmp .. "/link"))
  assert(Fs.remove_tree(tmp .. "/link/"))
  assert(not assert(Fs.status(tmp .. "/link")).exists, "the link is removed")
  assert(assert(Fs.read(outside .. "/inner/keep")) == "kept", "a trailing slash followed the link")
  assert(Fs.symlink(outside, tmp .. "/link"))
  assert(Fs.remove_tree(tmp .. "/link///"))
  assert(assert(Fs.read(outside .. "/inner/keep")) == "kept")
  local refused, why = Fs.remove_tree("/")
  assert(not refused and why.errno == sys.EINVAL and why.path == "/")
  local also, _ = Fs.remove_tree("///")
  assert(not also)
end

--- The tree is built and taken down a level at a time from inside it:
--- its deepest path is past macOS's PATH_MAX of 1024, which no call
--- taking a whole path accepts there.
local function test_remove_tree_deeper_than_its_bound_fails_and_leaves_the_tree(tmp: string)
  local levels = 1100
  local deep = tmp .. "/deep"
  local here = assert(sys.getcwd())
  assert(sys.mkdir(deep, 448))
  assert(sys.chdir(deep))
  for _ = 1, levels do
    assert(sys.mkdir("d", 448))
    assert(sys.chdir("d"))
  end
  assert(sys.chdir(here))
  local removed, why = Fs.remove_tree(deep)
  assert(not removed and why.path == deep, "a tree past the bound was removed")
  assert(assert(Fs.status(deep)).exists, "what failed to go is left")
  -- What is left is taken from the bottom for the test's own directory
  -- to be removable.
  assert(sys.chdir(deep))
  for _ = 1, levels do
    assert(sys.chdir("d"))
  end
  for _ = 1, levels do
    assert(sys.chdir(".."))
    assert(sys.rmdir("d"))
  end
  assert(sys.chdir(here))
  assert(Fs.remove_tree(deep))
  assert(not assert(Fs.status(deep)).exists)
  -- No descriptor was left open by the failed walk.
  assert(Fs.mkdirs(tmp .. "/after/a/b"))
  assert(Fs.remove_tree(tmp .. "/after"))
end

--- A regular file comes back in the one read its size asks for. (A file
--- that says nothing true of its size, /proc's, is read in
--- cosmic/fs_proc_test.tl.)
local function test_read_takes_a_file_in_the_one_read_its_size_asks_for(tmp: string)
  local path = tmp .. "/big"
  local data = string.rep("0123456789abcdef", 20000)
  assert(Fs.write(path, data))
  local real_read = sys.read
  local reads: integer = 0
  sys.read = function(fd: integer, count: integer): (string) | (nil, string, integer) -- checked: field_fixed
    reads = reads + 1
    return real_read(fd, count)
  end
  local read, trouble = Fs.read(path)
  local file_reads = reads
  sys.read = real_read -- checked: field_fixed
  assert(read == data, trouble)
  assert(file_reads == 2, "one read for the bytes and one for the end, not " .. tostring(file_reads))
end

--- A name of 255 bytes, the most a file system takes, is written, though no longer name can stand beside it; the
--- temporary file is gone after it. One byte more is refused before anything is written.
local function test_a_name_of_the_most_bytes_is_written(tmp: string)
  local dir = tmp .. "/long"
  assert(Fs.mkdirs(dir))
  local longest = ("n"):rep(255)
  for _, text in ipairs({ "first", "second" }) do
    assert(Fs.write(dir .. "/" .. longest, text))
    assert(assert(Fs.read(dir .. "/" .. longest)) == text)
  end
  local staged = assert(Fs.create(dir .. "/" .. longest))
  assert(staged:write("third"))
  assert(staged:close())
  assert(Fs.write_new(dir .. "/" .. ("m"):rep(255), "new"))
  local kept, held = Fs.write_new(dir .. "/" .. longest, "new")
  assert(kept == nil and held.errno == sys.EEXIST, tostring(held))
  assert(Fs.read(dir .. "/" .. longest) == "third")
  local long, why = Fs.create(dir .. "/" .. ("o"):rep(256))
  assert(long == nil and tostring(why):find("name too long", 1, true) ~= nil, tostring(why))
  local names = assert(Fs.list(dir))
  assert(#names == 2 and names[1] == ("m"):rep(255) and names[2] == longest, table.concat(names, " "))
end

--- A path near the most bytes the system takes is written where its own bytes fit and those of a longer name do not,
--- and one whose last name is too long is refused before anything is written.
local function test_a_path_near_the_most_bytes_is_written(tmp: string)
  local most = if assert(sys.uname()).sysname == "Darwin" then 1023 else 4095 end
  local dir = assert(sys.realpath(tmp))
  -- Room for a name of 256 bytes and its slash is left, 10 bytes short of the most.
  local wanted = most - 10 - 257
  while #dir < wanted do
    local left = wanted - #dir
    dir = dir .. "/" .. ("d"):rep(if left <= 201 then left - 1 else math.min(200, left - 3) end)
  end
  assert(#dir == wanted, tostring(#dir))
  assert(Fs.mkdirs(dir))
  local path = dir .. "/" .. ("n"):rep(255)
  assert(Fs.write(path, "text"))
  assert(Fs.read(path) == "text")
  local long, why = Fs.create(path .. "n")
  assert(long == nil and tostring(why):find("name too long", 1, true) ~= nil, tostring(why))
end

--- `write_new` writes through a temporary neighbor and a move that never replaces: the bytes and
--- mode are those asked, nothing is left beside the file, and a name there
--- (a file or a link) fails EEXIST, untouched.
local function test_write_new_never_replaces_a_name(tmp: string)
  assert(Fs.write_new(tmp .. "/key", "secret", 0x180))
  assert(Fs.read(tmp .. "/key") == "secret")
  assert((assert(sys.stat(tmp .. "/key")).mode & 0x1ff) == 0x180)
  assert(#assert(Fs.list(tmp)) == 1)
  local again, why = Fs.write_new(tmp .. "/key", "other")
  assert(again == nil and why.errno == sys.EEXIST, tostring(why))
  assert(Fs.read(tmp .. "/key") == "secret")
  assert(sys.symlink("key", tmp .. "/ln"))
  local through, link_why = Fs.write_new(tmp .. "/ln", "other")
  assert(through == nil and link_why.errno == sys.EEXIST, tostring(link_why))
  assert(Fs.read(tmp .. "/key") == "secret")
  assert(#assert(Fs.list(tmp)) == 2)
end

--- A write the kernel takes part of goes on from where it stopped.
local function test_write_resumes_a_short_write(tmp: string)
  local path = tmp .. "/short"
  local real_write = sys.write
  sys.write = function(fd: integer, bytes: string, from?: integer, count?: integer): (integer) | (nil, string, integer) -- checked: field_fixed
    return real_write(fd, bytes, from, math.min(count or 3, 3))
  end
  local ok, trouble = Fs.write(path, "abcdefghij")
  sys.write = real_write -- checked: field_fixed
  assert(ok, trouble)
  assert(assert(Fs.read(path)) == "abcdefghij")
end

local function test_copy_tree_keeps_bytes_modes_times_and_links(tmp: string)
  local from = tmp .. "/from"
  assert(Fs.mkdirs(from .. "/sub/empty"))
  local big = ("0123456789abcdef"):rep(200000)
  assert(Fs.write(from .. "/big", big))
  assert(Fs.write(from .. "/sub/run", "#!/bin/sh\n", 0x1ed))
  assert(sys.chmod(from .. "/sub/run", 0x1e8))
  assert(Fs.write(from .. "/sub/secret", "s", 0x180))
  assert(Fs.symlink("../big", from .. "/sub/link"))
  assert(Fs.symlink("nowhere", from .. "/dangling"))
  assert(Fs.set_mtime(from .. "/big", 1000000000, 123456789))
  assert(Fs.set_mtime(from .. "/sub/link", 1500000000, 5))
  -- 2300-01-01, past the last time nanoseconds since the epoch can count.
  assert(sys.utimensat(from .. "/sub/secret", 1000000000, 42, 10413792000, 7))
  assert(sys.chmod(from .. "/sub", 0x16d))
  local to = tmp .. "/to"
  local copied, trouble = Fs.copy_tree(from, to)
  assert(copied, trouble)
  assert(assert(Fs.read(to .. "/big")) == big)
  local big_st = assert(Fs.stat(to .. "/big"))
  assert(big_st.mtime == 1000000000 and big_st.mtime_ns == 123456789,
    tostring(big_st.mtime) .. "." .. tostring(big_st.mtime_ns))
  assert((assert(Fs.stat(to .. "/sub/run")).mode & 0xfff) == 0x1e8)
  local secret = assert(Fs.stat(to .. "/sub/secret"))
  assert((secret.mode & 0xfff) == 0x180)
  -- What the filesystem kept of 2300: itself where it counts seconds
  -- (ext4), its own last time where it counts nanoseconds (APFS).
  local kept = assert(Fs.stat(from .. "/sub/secret"))
  assert(secret.mtime == kept.mtime and secret.mtime_ns == kept.mtime_ns,
    tostring(secret.mtime) .. "." .. tostring(secret.mtime_ns))
  assert(secret.atime == 1000000000 and secret.atime_ns == 42, tostring(secret.atime) .. "." .. tostring(secret.atime_ns))
  assert((assert(Fs.stat(to .. "/sub")).mode & 0xfff) == 0x16d)
  do
    assert(assert(Fs.status(to .. "/sub/empty")).is_dir)
  end
  assert(assert(Fs.readlink(to .. "/sub/link")) == "../big")
  local link_st = assert(sys.lstat(to .. "/sub/link"))
  assert(link_st.mtime == 1500000000 and link_st.mtime_ns == 5,
    tostring(link_st.mtime) .. "." .. tostring(link_st.mtime_ns))
  assert(assert(Fs.readlink(to .. "/dangling")) == "nowhere")
  assert(sys.chmod(from .. "/sub", 0x1ed))
  assert(sys.chmod(to .. "/sub", 0x1ed))
end

--- Names of one file in the tree are names of one file in the copy, a
--- file apart from its source's; a file with one name, beside them, is
--- a file of its own.
local function test_copy_tree_keeps_hard_links_as_links(tmp: string)
  local from = tmp .. "/from"
  assert(Fs.mkdirs(from .. "/sub"))
  assert(Fs.write(from .. "/one", "shared"))
  assert(sys.chmod(from .. "/one", 0x1a4))
  assert(sys.link(from .. "/one", from .. "/sub/two"))
  assert(sys.link(from .. "/one", from .. "/three"))
  assert(Fs.write(from .. "/alone", "alone"))
  local to = tmp .. "/to"
  local copied, trouble = Fs.copy_tree(from, to)
  assert(copied, tostring(trouble))
  local one, two, three = assert(sys.lstat(to .. "/one")), assert(sys.lstat(to .. "/sub/two")),
    assert(sys.lstat(to .. "/three"))
  assert(one.ino == two.ino and one.ino == three.ino and one.nlink == 3, "the names were copied apart")
  assert(one.ino ~= assert(sys.lstat(from .. "/one")).ino, "the copy is the source")
  assert((one.mode & 0xfff) == 0x1a4 and assert(Fs.read(to .. "/three")) == "shared")
  assert(assert(sys.lstat(to .. "/alone")).nlink == 1)
end

--- A copy made by root keeps each entry's owner and group, a symbolic
--- link's own among them; one made by another user is that user's.
local function test_copy_tree_keeps_the_owner_as_root(tmp: string)
  local from = tmp .. "/from"
  assert(Fs.mkdirs(from .. "/sub"))
  assert(Fs.write(from .. "/sub/file", "f"))
  assert(Fs.symlink("file", from .. "/sub/link"))
  -- Root of a user namespace that maps no other id gives none away.
  local root = false
  if sys.geteuid() == 0 then
    local changed, _ = sys.lchown(from .. "/sub", 4242, 4343)
    root = changed == true
  end
  if root then
    for _, path in ipairs({ from .. "/sub/file", from .. "/sub/link" }) do
      assert(sys.lchown(path, 4242, 4343))
    end
  end
  local copied, trouble = Fs.copy_tree(from, tmp .. "/to")
  assert(copied, tostring(trouble))
  for _, name in ipairs({ "/sub", "/sub/file", "/sub/link" }) do
    local st = assert(sys.lstat(tmp .. "/to" .. name))
    if root then
      assert(st.uid == 4242 and st.gid == 4343, name .. " is owned by " .. tostring(st.uid))
    elseif sys.geteuid() ~= 0 then
      assert(st.uid == sys.geteuid(), name .. " is owned by " .. tostring(st.uid))
    end
  end
  if not root then Test.skip("only root can give a copy another owner") end
end

local function test_copy_tree_refuses_an_existing_target(tmp: string)
  assert(Fs.mkdirs(tmp .. "/from"))
  assert(Fs.mkdirs(tmp .. "/to"))
  local copied, trouble = Fs.copy_tree(tmp .. "/from", tmp .. "/to")
  assert(not copied and trouble.errno == sys.EEXIST and trouble.path == tmp .. "/to", tostring(trouble))
  local missing, why = Fs.copy_tree(tmp .. "/absent", tmp .. "/new")
  assert(not missing and why.errno == sys.ENOENT and why.path == tmp .. "/absent", tostring(why))
end

--- A link at the target is refused, never written through, and the
--- failure names the target.
local function test_copy_tree_does_not_write_through_a_link_at_the_target(tmp: string)
  assert(Fs.write(tmp .. "/one", "1"))
  assert(Fs.symlink(tmp .. "/elsewhere", tmp .. "/two"))
  local copied, why = Fs.copy_tree(tmp .. "/one", tmp .. "/two")
  assert(not copied and why.errno == sys.EEXIST and why.path == tmp .. "/two", tostring(why))
  assert(not assert(Fs.status(tmp .. "/elsewhere")).exists)
end

local function test_copy_tree_copies_a_single_file(tmp: string)
  assert(Fs.write(tmp .. "/one", "1", 0x1c0))
  assert(Fs.copy_tree(tmp .. "/one", tmp .. "/two"))
  assert(assert(Fs.read(tmp .. "/two")) == "1")
  assert((assert(Fs.stat(tmp .. "/two")).mode & 0xfff) == 0x1c0)
end

local function test_copy_tree_into_itself_copies_once(tmp: string)
  local from = tmp .. "/a"
  assert(Fs.mkdirs(from .. "/x"))
  assert(Fs.write(from .. "/x/f", "f"))
  local copied, trouble = Fs.copy_tree(from, from .. "/b")
  assert(copied, tostring(trouble))
  assert(assert(Fs.read(from .. "/b/x/f")) == "f")
  assert(not assert(Fs.status(from .. "/b/b")).exists, "the copy was copied again")
end

--- A `to` deeper inside `from` is met by the walk after it is made; the
--- copy passes over it rather than copying itself until a path is too
--- long.
local function test_copy_tree_into_a_deeper_directory_of_itself_copies_once(tmp: string)
  local from = tmp .. "/a"
  assert(Fs.mkdirs(from .. "/x/y"))
  assert(Fs.write(from .. "/x/f", "f"))
  local copied, trouble = Fs.copy_tree(from, from .. "/x/y/copy")
  assert(copied, tostring(trouble))
  assert(assert(Fs.read(from .. "/x/y/copy/x/f")) == "f")
  assert(assert(Fs.status(from .. "/x/y/copy/x/y")).exists)
  assert(not assert(Fs.status(from .. "/x/y/copy/x/y/copy")).exists, "the copy was copied again")
  local sibling, why = Fs.copy_tree(from, from .. "/z")
  assert(sibling, tostring(why))
  assert(not assert(Fs.status(from .. "/z/z")).exists)
  assert(assert(Fs.status(from .. "/z/x/y/copy/x/f")).exists, "an earlier copy is an ordinary directory")
end

--- A named pipe in the tree stops the copy with its path, rather than
--- being read, which would wait for a writer.
local function test_copy_tree_stops_at_a_named_pipe(tmp: string)
  assert(Fs.mkdirs(tmp .. "/from"))
  assert(sys.mkfifo(tmp .. "/from/pipe"))
  local copied, trouble = Fs.copy_tree(tmp .. "/from", tmp .. "/to")
  assert(not copied and tostring(trouble) == tmp .. "/from/pipe: not a file, directory or symbolic link",
    tostring(trouble))
end

local function test_copy_tree_names_why_a_target_cannot_be_made(tmp: string)
  assert(Fs.write(tmp .. "/file", "f"))
  local copied, trouble = Fs.copy_tree(tmp .. "/file", tmp .. "/file/x")
  assert(not copied and trouble.errno == sys.ENOTDIR and trouble.path == tmp .. "/file/x", tostring(trouble))
end

local function test_copy_tree_drops_setuid_and_setgid(tmp: string)
  assert(Fs.write(tmp .. "/run", "#!/bin/sh\n", 0x1ed))
  assert(sys.chmod(tmp .. "/run", 0x9ed))
  assert(Fs.copy_tree(tmp .. "/run", tmp .. "/copy"))
  assert((assert(Fs.stat(tmp .. "/copy")).mode & 0xfff) == 0x1ed)
end

local function test_basename_as_basename_names_it()
  local record Named
    path: string
    want: string
  end
  local cases: {Named} = {
    { path = "a", want = "a" },
    { path = "a/b", want = "b" },
    { path = "a/b/", want = "b" },
    { path = "/a", want = "a" },
    { path = "/", want = "/" },
    { path = "//", want = "/" },
    { path = "", want = "" },
    { path = "a//b//", want = "b" },
    { path = ".", want = "." },
  }
  for _, case in ipairs(cases) do
    assert(Fs.basename(case.path) == case.want,
      case.path .. ": " .. Fs.basename(case.path))
  end
end

local function test_dirname_as_dirname_answers()
  local record Named
    path: string
    want: string
  end
  local cases: {Named} = {
    { path = "a", want = "." },
    { path = "a/b", want = "a" },
    { path = "a/b/", want = "a" },
    { path = "/a", want = "/" },
    { path = "/a/", want = "/" },
    { path = "/", want = "/" },
    { path = "//", want = "/" },
    { path = "", want = "." },
    { path = "a//b", want = "a" },
    { path = "/a/b/c", want = "/a/b" },
    { path = "a/..", want = "a" },
    { path = "//a", want = "/" },
  }
  for _, case in ipairs(cases) do
    assert(Fs.dirname(case.path) == case.want,
      case.path .. ": " .. Fs.dirname(case.path))
  end
end

local function test_within_compares_whole_components()
  assert(Fs.within("a/b", "a/b"))
  assert(Fs.within("a/b/c", "a/b"))
  assert(not Fs.within("a/bc", "a/b"))
  assert(not Fs.within("a", "a/b"))
  assert(Fs.within("/x/y", "/"))
  assert(Fs.within("a/b/c", "a/b/"))
  assert(Fs.within("a/b", "a/b/"))
  assert(not Fs.within("a/bc", "a/b/"))
  assert(not Fs.within("a", ""))
end

local function test_relative_answers_the_rest_or_why_not()
  assert(assert(Fs.relative("a/b/c", "a/b")) == "c")
  assert(assert(Fs.relative("a/b/c/d", "a/b")) == "c/d")
  assert(assert(Fs.relative("a/b", "a/b")) == ".")
  assert(assert(Fs.relative("/x/y", "/")) == "x/y")
  assert(assert(Fs.relative("a/b/c", "a/b/")) == "c")
  local rest, why = Fs.relative("a/bc", "a/b")
  assert(rest == nil and tostring(why) == "a/bc: not within a/b", tostring(why))
end

local function test_path_edges_the_call_sites_rely_on()
  assert(Fs.dirname("///a") == "/" and Fs.basename("///a") == "a")
  assert(Fs.dirname("a/./b") == "a/." and Fs.basename("a/b/.") == ".")
  assert(Fs.within("a/", "a") and Fs.within("a/b", "a//"))
  assert(Fs.within("/b", "//") and not Fs.within("b", "/"))
  assert(assert(Fs.relative("a//b", "a")) == "b")
  assert(assert(Fs.relative("a/b/", "a")) == "b")
  assert(assert(Fs.relative("/", "/")) == ".")
  local outside, _ = Fs.relative("a", "")
  assert(outside == nil)
end

local function test_paths_are_linear_in_runs_of_slashes()
  local slashes = ("/"):rep(200000)
  assert(Fs.basename(slashes .. "a" .. slashes) == "a")
  assert(Fs.dirname(slashes .. "a" .. slashes) == "/")
  assert(Fs.within("a" .. slashes, "a"))
end

local function test_walk_neither_lists_nor_follows_a_link(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/sub"))
  assert(Fs.write(root .. "/sub/f", "f"))
  assert(Fs.write(root .. "/g", "g"))
  assert(Fs.symlink("g", root .. "/to_file"))
  assert(Fs.symlink("sub", root .. "/to_dir"))
  assert(Fs.symlink(".", root .. "/loop"))
  assert(Fs.symlink("missing", root .. "/dangling"))
  local found, trouble = Fs.walk(root)
  assert(found ~= nil, tostring(trouble))
  assert(table.concat(found, " ") == "g sub/f", "as find -type f lists: " .. table.concat(found, " "))
end

local function test_walk_with_follow_takes_a_link_for_what_it_leads_to(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/sub"))
  assert(Fs.mkdirs(tmp .. "/outside"))
  assert(Fs.write(root .. "/sub/f", "f"))
  assert(Fs.write(root .. "/g", "g"))
  assert(Fs.write(tmp .. "/outside/o", "o"))
  assert(Fs.symlink("g", root .. "/to_file"))
  assert(Fs.symlink("sub", root .. "/to_dir"))
  assert(Fs.symlink("../outside", root .. "/away"))
  assert(Fs.symlink("missing", root .. "/dangling"))
  local found, trouble = Fs.walk(root, { follow = true })
  assert(found ~= nil, tostring(trouble))
  local listed = table.concat(found, " ")
  assert(listed == "away/o g sub/f to_dir/f to_file", "as find -L -type f lists: " .. listed)
end

--- `skip` is told what the listing says each entry is, a link before
--- it is followed, so it may refuse one by what it is.
local function test_walk_with_follow_tells_skip_a_link_is_one(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/sub"))
  assert(Fs.write(root .. "/sub/f", "f"))
  assert(Fs.symlink("sub", root .. "/to_dir"))
  local kinds: mut {string} = {}
  local found, trouble = Fs.walk(root, { follow = true, skip = function(entry: string, _name: string, kind: Fs.Kind): boolean
    kinds[#kinds + 1] = entry .. "=" .. kind
    return kind == "link"
  end })
  assert(found ~= nil, tostring(trouble))
  assert(table.concat(found, " ") == "sub/f", table.concat(found, " "))
  table.sort(kinds)
  assert(table.concat(kinds, " ") == "sub/f=file sub=dir to_dir=link", table.concat(kinds, " "))
end

--- A link back to a directory the walk is already inside is not walked
--- again, however far down it is, and the walk still finds the rest.
local function test_walk_with_follow_ends_a_loop_of_links(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/a/b"))
  assert(Fs.write(root .. "/a/b/f", "f"))
  assert(Fs.symlink(".", root .. "/loop"))
  assert(Fs.symlink("../..", root .. "/a/b/up"))
  assert(Fs.symlink("self", root .. "/self"))
  local found, trouble = Fs.walk(root, { follow = true })
  assert(found ~= nil, tostring(trouble))
  assert(table.concat(found, " ") == "a/b/f", table.concat(found, " "))
end

--- A FIFO, a device, or a link to one is never replaced by the rename
--- that `write` and `create` take: as root, `-o /dev/null` once turned
--- /dev/null into a regular file. Each is refused, naming the path, and
--- is left as it was.
local function test_write_refuses_to_replace_a_fifo_or_a_link_to_a_device(tmp: string)
  local pipe = tmp .. "/pipe"
  assert(sys.mkfifo(pipe))
  local wrote, trouble = Fs.write(pipe, "data")
  assert(not wrote and tostring(trouble) == pipe ..
      ": a FIFO, which writing a file here would replace with a regular file", tostring(trouble))
  local made, made_trouble = Fs.create(pipe)
  assert(made == nil and tostring(made_trouble) == tostring(trouble), tostring(made_trouble))
  assert(tostring(Fs.create_refusal(pipe)) == tostring(trouble) and Fs.create_refusal(tmp .. "/none") == nil)
  assert(assert(sys.lstat(pipe)).kind == "fifo", "the FIFO was replaced")
  local link = tmp .. "/null"
  assert(sys.symlink("/dev/null", link))
  local linked, link_trouble = Fs.write(link, "data")
  assert(not linked and tostring(link_trouble) == link ..
      ": a link to a character device, which writing a file here would replace with a regular file; " ..
      "name the character device itself", tostring(link_trouble))
  assert(assert(sys.lstat(link)).kind == "link", "the link was replaced")
  assert(#assert(Fs.list(tmp)) == 2, "a temporary file was left behind")
  -- A link to a regular file is replaced, as ever: a planted link is never followed.
  assert(Fs.write(tmp .. "/real", "real"))
  assert(sys.symlink(tmp .. "/real", tmp .. "/to-real"))
  assert(Fs.write(tmp .. "/to-real", "new"))
  assert(assert(sys.lstat(tmp .. "/to-real")).kind == "file")
  assert(assert(Fs.read(tmp .. "/real")) == "real")
end

--- `output` writes a device, a FIFO or one of the process's own
--- descriptors in place, never a planted link to one, and anything else
--- as `create` does.
local function test_output_writes_a_fifo_in_place(tmp: string)
  local function in_place(path: string): boolean
    local answer, why = Fs.in_place(path)
    assert(answer ~= nil, tostring(why))
    return answer
  end
  local pipe = tmp .. "/pipe"
  assert(sys.mkfifo(pipe))
  assert(sys.symlink(pipe, tmp .. "/link"))
  assert(Fs.write(tmp .. "/file", "f"))
  assert(in_place(pipe) and in_place("/dev/null"))
  for _, name in ipairs({ "/link", "/file", "/missing" }) do
    assert(not in_place(tmp .. name), name)
  end
  -- A reader that waits for no writer, so the open does not wait.
  local reader = assert(sys.open(pipe, sys.O_RDONLY | sys.O_NONBLOCK))
  assert(Fs.write_output(pipe, "hello"))
  assert(assert(sys.read(reader, 16)) == "hello")
  local file = assert(Fs.output(pipe))
  assert(file:write("more"))
  -- A FIFO's sync is no failure.
  assert(file:sync())
  assert(file:close())
  assert(assert(sys.read(reader, 16)) == "more")
  -- Nor is that of a pipe without a name, which macOS refuses in its own way.
  local ends = assert(sys.pipe())
  local unnamed = assert(Fs.open_write("/dev/fd/" .. tostring(ends.writer)))
  assert(unnamed:write("x"))
  assert(unnamed:sync())
  assert(unnamed:close())
  assert(sys.close(ends.writer))
  assert(sys.close(ends.reader))
  -- What went in place stays: an abort only closes, once.
  local dropped = assert(Fs.output(pipe))
  assert(dropped:write("kept"))
  assert(dropped:abort())
  assert(dropped:abort())
  assert(dropped:close())
  assert(assert(sys.read(reader, 16)) == "kept")
  assert(assert(sys.read(reader, 16)) == "", "the aborted file is still open")
  assert(sys.close(reader))
  assert(assert(sys.lstat(pipe)).kind == "fifo")
  -- Anything else is written as `write` writes it.
  assert(Fs.write_output(tmp .. "/file", "new"))
  assert(assert(Fs.read(tmp .. "/file")) == "new")
  local linked, link_trouble = Fs.write_output(tmp .. "/link", "x")
  assert(not linked and tostring(link_trouble):find("a link to a FIFO", 1, true) ~= nil, tostring(link_trouble))
  assert(Fs.write_output("/dev/null", "discarded"))
  -- `/dev/stdout` is the process's own: `create` refuses to replace it.
  local made, made_trouble = Fs.create("/dev/stdout")
  assert(made == nil and tostring(made_trouble):find("own descriptors", 1, true) ~= nil, tostring(made_trouble))
end

--- An output written again keeps the permissions of the file it replaces, unless the caller names a mode.
local function test_output_keeps_the_mode_of_the_file_it_replaces(tmp: string)
  local function mode_of(path: string): integer
    return assert(Fs.stat(path)).mode & 0x1ff
  end
  local private = tmp .. "/private"
  assert(Fs.write(private, "old", 0x180)) -- 0600
  assert(Fs.write_output(private, "new"))
  assert(assert(Fs.read(private)) == "new")
  assert(mode_of(private) == 0x180, ("%o"):format(mode_of(private)))
  -- A link is replaced by a file as private as the one it names.
  assert(sys.symlink(private, tmp .. "/link"))
  assert(Fs.write_output(tmp .. "/link", "by link"))
  assert(assert(sys.lstat(tmp .. "/link")).kind == "file" and mode_of(tmp .. "/link") == 0x180)
  assert(assert(Fs.read(private)) == "new")
  -- A link whose file cannot be looked at is replaced by a file only its writer reads.
  assert(sys.symlink("loop", tmp .. "/loop"))
  assert(Fs.write_output(tmp .. "/loop", "x"))
  assert(assert(sys.lstat(tmp .. "/loop")).kind == "file" and mode_of(tmp .. "/loop") == 0x180)
  -- An executable stays one.
  assert(Fs.write(tmp .. "/program", "old", 0x1c0)) -- 0700
  assert(Fs.write_output(tmp .. "/program", "new"))
  assert(mode_of(tmp .. "/program") == 0x1c0)
  -- A mode given is the file's, and a new file gets the default, as `write` gives it.
  assert(Fs.write_output(tmp .. "/program", "newer", 0x180))
  assert(mode_of(tmp .. "/program") == 0x180)
  assert(Fs.write(tmp .. "/plain", "x"))
  assert(Fs.write_output(tmp .. "/made", "x"))
  assert(mode_of(tmp .. "/made") == mode_of(tmp .. "/plain"))
end

--- Benches. A whole-file read and write of 1 MiB, and a directory of 1000 files listed, walked and stat'd, all in
--- the bench's own directory.
local MIB <const> = 1024 * 1024

--- Writes `count` files of one byte to `dir`/many and returns that directory.
local function many(dir: string, count: integer): string
  local root = dir .. "/many"
  assert(Fs.mkdirs(root))
  for i = 1, count do
    assert(Fs.write(root .. "/f" .. tostring(i), "x"))
  end
  return root
end

local function test_small_writes_to_a_created_file_come_out_in_order(tmp: string)
  local path = tmp .. "/held"
  local wanted: mut {string} = {}
  local file = Fs.create(path)!
  -- Past the pieces held at most, then past the bytes, with a large write and a sync between small ones.
  for i = 1, 2500 do
    local line = ("line %d\n"):format(i)
    wanted[#wanted + 1] = line
    file:write(line)!
  end
  for _, piece in ipairs({ ("a"):rep(40000), ("b"):rep(40000), "", "c", ("d"):rep(200000), "e" }) do
    wanted[#wanted + 1] = piece
    file:write(piece)!
  end
  file:sync()!
  file:write("last")!
  file:close()!
  assert(Fs.read(path)! == table.concat(wanted) .. "last")
end

local function test_a_time_set_after_small_writes_stays(tmp: string)
  local path = tmp .. "/timed"
  local file = Fs.create(path)!
  file:write("small")!
  file:set_mtime(1000000000)!
  file:close()!
  local st = Fs.stat(path)!
  assert(st.mtime == 1000000000, tostring(st.mtime))
end

local function bench_read_1_mib(b: Bench.B)
  local file = b.dir .. "/one"
  assert(Fs.write(file, Rand.new(2026):bytes(MIB)))
  b.bytes = MIB
  b.reset()
  for _ = 1, b.n do
    local _ = Fs.read(file)!
  end
end

local function bench_write_1_mib(b: Bench.B)
  local bytes, file = Rand.new(2026):bytes(MIB), b.dir .. "/out"
  b.bytes = MIB
  b.reset()
  for _ = 1, b.n do
    assert(Fs.write(file, bytes))
  end
end

local function bench_list_1000_files(b: Bench.B)
  local root = many(b.dir, 1000)
  b.reset()
  for _ = 1, b.n do
    local _ = Fs.list(root)!
  end
end

local function bench_walk_1000_files(b: Bench.B)
  local root = many(b.dir, 1000)
  b.reset()
  for _ = 1, b.n do
    local _ = Fs.walk(root)!
  end
end

local function bench_stat_1000_files(b: Bench.B)
  local root = many(b.dir, 1000)
  b.reset()
  for _ = 1, b.n do
    for i = 1, 1000 do
      local _ = Fs.stat(root .. "/f" .. tostring(i))!
    end
  end
end

--- A sweep that finds a link where a scratch directory would be removes the link, never what it points at.
local function test_a_scratch_sweep_removes_a_link_not_its_target(tmp: string)
  local target = tmp .. "/elsewhere"
  assert(Fs.mkdirs(target .. "/kept"))
  assert(Fs.write(target .. "/owner", ""))
  assert(Fs.mkdirs(tmp .. "/parent"))
  assert(Fs.symlink(target, tmp .. "/parent/.scratch.linked"))
  do
    local scratch <close> = assert(Fs.scratch(tmp .. "/parent"))
    assert(scratch.path ~= tmp .. "/parent/.scratch.linked")
  end
  assert(assert(Fs.status(target .. "/kept")).exists and assert(Fs.status(target .. "/owner")).exists,
    "the sweep followed the link")
  assert(table.concat(assert(Fs.list(tmp .. "/parent")), " ") == ".scratch-gate")
end

--- A File's `read` returns what one read gave, then `false` at the end
--- as a [`Stream.Reader`] does, and refuses a count that would read as
--- the end; `write` and `sync` return true.
local function test_a_file_is_written_synced_and_read_in_pieces(tmp: string)
  local path = tmp .. "/file"
  local out <close> = assert(Fs.open_write(path))
  assert(out:write("abc") == true and out:write("") == true and out:write("de") == true)
  assert(out:sync() == true)
  local file <close> = assert(Fs.open_read(path))
  assert(file:read(4) == "abcd" and file:read(4) == "e")
  assert(file:read(4) == false and file:read(4) == false, "the end of the file is not false")
  local ok, why = pcall(function(): boolean
    local _, _ = file:read(0)
    return true
  end)
  assert(not ok and tostring(why):find("count must be at least 1, got 0", 1, true) ~= nil, tostring(why))
  local wrote, trouble = file:write("x")
  assert(wrote == nil and trouble.errno == sys.EBADF, "a file opened to read was written")
end

--- A read, a write and a sync of a closed File fail, and touch no
--- descriptor; a File made from a descriptor owns it.
local function test_a_closed_file_answers_a_failure(tmp: string)
  local ends = assert(sys.pipe())
  local reader, writer = Fs.from_fd(ends.reader), Fs.from_fd(ends.writer)
  assert(writer:write("through") and writer:close())
  assert(reader:read(64) == "through" and reader:read(64) == false)
  assert(reader:close() and reader:close())
  assert(sys.fstat(ends.reader) == nil, "the File left its descriptor open")
  local file = assert(Fs.open_write(tmp .. "/file"))
  assert(file:close())
  local data, read_why = file:read(1)
  assert(data == nil and read_why.errno == sys.EBADF, tostring(read_why))
  local wrote, write_why = file:write("x")
  assert(wrote == nil and write_why.errno == sys.EBADF, tostring(write_why))
  local synced, sync_why = file:sync()
  assert(synced == nil and sync_why.errno == sys.EBADF, tostring(sync_why))
  assert(Fs.stdin.fd == 0 and Fs.stdout.fd == 1 and Fs.stderr.fd == 2)
end

--- A file Fs.open_read or Fs.open_write opens is closed at the end of a
--- `<close>` variable's block, and closes once: a second close, or the
--- block's end after an explicit close, closes no descriptor that
--- reused its number.
local function test_an_opened_file_closes_once_at_the_end_of_its_block(tmp: string)
  local path = tmp .. "/file"
  local seen: integer
  do
    local f <close> = assert(Fs.open_write(path))
    seen = f.fd
    assert(f:write("abc"))
  end
  local _, why = Fs.from_fd(seen):read(1)
  assert(why ~= nil and why.errno == sys.EBADF, "the block's end left the descriptor open")
  local r = assert(Fs.open_read(path))
  assert(r:read(3) == "abc")
  assert(r:close())
  assert(r.fd == -1)
  -- The number is free again: another open may take it, and a second
  -- close must not close that.
  local other <close> = assert(Fs.open_read(path))
  assert(r:close())
  assert(other:read(3) == "abc", "a second close closed another file's descriptor")
  -- Nor does a block's end after an explicit close.
  local kept: Fs.File
  do
    local g <close> = assert(Fs.open_read(path))
    assert(g:close())
    kept = assert(Fs.open_read(path))
  end
  assert(kept:read(3) == "abc", "the block's end closed another file's descriptor")
  assert(kept:close())
  -- A released descriptor is the caller's: closing the File closes nothing.
  local handed = assert(Fs.open_read(path))
  local fd = handed:release()
  assert(handed.fd == -1)
  assert(handed:close())
  assert(Fs.from_fd(fd):read(3) == "abc", "closing a released File closed its descriptor")
  assert(sys.close(fd))
end

--- A string read by position gives what `string.sub` gives, and `read_at` counts from 0 and ends at "".
local function test_positional_string_reads_as_sub_and_from_zero()
  local bytes = Fs.positional_string("hello")
  assert(bytes.size == 5)
  assert(bytes.sub(2, 3) == "el" and bytes.sub(4, 99) == "lo" and bytes.sub(3, 2) == "")
  assert(bytes.read_at(0, 2) == "he" and bytes.read_at(3, 10) == "lo" and bytes.read_at(5, 1) == "")
  assert(bytes.read_at(1, math.maxinteger) == "ello", "a count past the end is cut at it")
  assert(bytes.failed() == nil)
  local before, bwhy = bytes.read_at(-1, 2)
  assert(before == nil and bytes.failed() == bwhy, "no read counts from the end")
  bytes.close()
  local after, why = bytes.read_at(0, 1)
  assert(after == nil and tostring(why):find("closed", 1, true) ~= nil, tostring(why))
  assert(bytes.sub(1, 1) == "" and bytes.failed() == bwhy, "a read after close fails, and the first failure sticks")
end

--- A file read by position gives the bytes of its first `size` bytes, read on or jumped to; a read after
--- close fails, and the first failure sticks.
local function test_positional_file_reads_windows_and_jumps(tmp: string)
  local text = ("0123456789"):rep(300000)
  assert(Fs.write(tmp .. "/f", text))
  local file = assert(Fs.open_read(tmp .. "/f"))
  local bytes = Fs.positional(file.fd, #text - 10, tmp .. "/f")
  assert(bytes.size == #text - 10)
  local at = 1
  while at <= bytes.size do
    local stop = at + 4095
    assert(bytes.sub(at, stop) == text:sub(at, math.min(stop, bytes.size)), "on from " .. tostring(at))
    at = stop + 1
  end
  assert(bytes.sub(bytes.size - 3, bytes.size + 50) == text:sub(bytes.size - 3, bytes.size), "no byte past size")
  assert(bytes.sub(7, 9) == "678" and bytes.sub(2000001, 2000003) == "012", "jumps back and ahead")
  assert(bytes.read_at(10, 3) == "012" and bytes.read_at(bytes.size - 1, 9) == "9" and bytes.read_at(bytes.size, 1) == "")
  local before, bwhy = bytes.read_at(-1, 2)
  assert(before == nil and bytes.failed() == bwhy)
  bytes.close()
  assert(bytes.sub(1, 1) == "" and bytes.failed() == bwhy, "the first failure sticks")
  local after, why = bytes.read_at(0, 1)
  assert(after == nil and tostring(why):find("closed", 1, true) ~= nil, tostring(why))
  assert(file:close())
end

--- `take_at` reads all it asks for from an offset, and a file that ends first is a failure naming it.
local function test_take_at_reads_all_or_fails(tmp: string)
  assert(Fs.write(tmp .. "/f", "abcdef"))
  local file = assert(Fs.open_read(tmp .. "/f"))
  assert(Fs.take_at(file.fd, 3, 2, "f") == "cde")
  local short, why = Fs.take_at(file.fd, 9, 2, tmp .. "/f")
  assert(short == nil and tostring(why):find("ends early", 1, true) ~= nil, tostring(why))
  local text = tostring(why)
  local first = text:find(tmp .. "/f", 1, true)
  assert(first ~= nil, "the failure names the file")
  assert(text:find(tmp .. "/f", first + 1, true) == nil, "and names it once: " .. text)
  assert(file:close())
end

local function bench_create_1000_lines(b: Bench.B)
  local path = b.dir .. "/lines"
  for _ = 1, b.n do
    local file = Fs.create(path)!
    for _ = 1, 1000 do
      file:write("a line of the file\n")!
    end
    file:close()!
  end
end

local function bench_write_a_small_file(b: Bench.B)
  local path = b.dir .. "/small"
  for _ = 1, b.n do
    Fs.write(path, "hello")!
  end
end
