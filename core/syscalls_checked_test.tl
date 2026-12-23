--- What the checked core's instruments reach of the syscall bindings: a
--- directory entry of unknown type, a path buffer too small, the mount
--- table of an NFS file, and a file system without a move that never
--- replaces. Another core has none of them, so this module requires
--- `checked`.

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")
local Test = require("cosmic.test")

Test.policy{ requires = { "checked" } }

--- An entry whose type the filesystem leaves unknown is asked with an
--- lstat, which reports a link as one too: the checked core's fault
--- point makes each entry in turn unknown.
local function test_readdir_names_an_entry_of_unknown_type_as_lstat_does(tmp: string)
  local d = tmp .. "/d"
  assert(sys.mkdir(d))
  assert(Fs.write(d .. "/file", ""))
  assert(sys.mkdir(d .. "/sub"))
  assert(sys.mkfifo(d .. "/fifo"))
  assert(sys.symlink("file", d .. "/to_file"))
  assert(sys.symlink("sub", d .. "/to_dir"))
  assert(sys.symlink("missing", d .. "/dangling"))
  local want: {string:sys.Kind} = { file = "file", sub = "dir", fifo = "fifo", to_file = "link",
    to_dir = "link", dangling = "link" }
  for skip = 0, 5 do
    testing.fail_at("readdir_d_type", skip)
    local entries = assert(sys.readdir(d))
    assert(not testing.fail_at(), "entry " .. tostring(skip) .. " never reached readdir_d_type")
    for name, kind in pairs(want) do
      assert(entries[name] == kind, "entry " .. tostring(skip) .. " of unknown type: " .. name .. " is " ..
          tostring(entries[name]))
    end
  end
end

--- So does [`sys.linked_names`], which leaves a link out and takes a directory as one.
local function test_linked_names_tells_an_entry_of_unknown_type_as_lstat_does(tmp: string)
  local d = tmp .. "/d"
  assert(sys.mkdir(d))
  assert(Fs.write(d .. "/file", ""))
  assert(sys.link(d .. "/file", d .. "/again"))
  assert(sys.mkdir(d .. "/sub"))
  assert(sys.symlink("sub", d .. "/to_dir"))
  for skip = 0, 3 do
    testing.fail_at("readdir_d_type", skip)
    local found = assert(sys.linked_names(d))
    assert(not testing.fail_at(), "entry " .. tostring(skip) .. " never reached readdir_d_type")
    assert(#found.files == 2 and #found.dirs == 1 and found.dirs[1] == "sub", "entry " .. tostring(skip))
  end
end

--- Where the file system has no move that never replaces, [`sys.rename_new`] links and unlinks: a name that is
--- there is still kept, and the old name is gone after.
local function test_rename_new_without_the_hosts_move(tmp: string)
  assert(Fs.write(tmp .. "/a", "new"))
  assert(Fs.write(tmp .. "/b", "kept"))
  testing.fail_at("rename_new", 0)
  local moved, _, errno = sys.rename_new(tmp .. "/a", tmp .. "/b")
  assert(not testing.fail_at(), "the move never reached rename_new")
  assert(not moved and errno == sys.EEXIST)
  assert(assert(Fs.read(tmp .. "/a")) == "new" and assert(Fs.read(tmp .. "/b")) == "kept")
  testing.fail_at("rename_new", 0)
  assert(sys.rename_new(tmp .. "/a", tmp .. "/c"))
  assert(not testing.fail_at(), "the move never reached rename_new")
  assert(assert(Fs.read(tmp .. "/c")) == "new" and not assert(Fs.status(tmp .. "/a")).exists)
  assert(sys.mkdir(tmp .. "/dir", 448))
  testing.fail_at("rename_new", 0)
  moved, _, errno = sys.rename_new(tmp .. "/dir", tmp .. "/other")
  assert(not testing.fail_at(), "the move never reached rename_new")
  assert(not moved and errno == sys.EPERM, "a directory has no hard links")
end

--- A directory that gives up no name keeps `from`, so the link made at `to` is taken back.
local function test_rename_new_leaves_one_name_where_the_old_one_stays(tmp: string)
  if sys.geteuid() == 0 then Test.skip("root writes every directory") end
  assert(sys.mkdir(tmp .. "/kept", 448))
  assert(Fs.write(tmp .. "/kept/a", "old"))
  assert(sys.chmod(tmp .. "/kept", 320))
  testing.fail_at("rename_new", 0)
  local moved, _, errno = sys.rename_new(tmp .. "/kept/a", tmp .. "/b")
  assert(sys.chmod(tmp .. "/kept", 448))
  assert(not testing.fail_at(), "the move never reached rename_new")
  assert(not moved and errno == sys.EACCES)
  assert(not assert(Fs.status(tmp .. "/b")).exists, "no second name is left")
end

--- The core's own lookup of its path refuses a buffer the path does not
--- fit in, NUL included, rather than returning it cut short. Only the
--- checked core can hand it a buffer that small.
local function test_executable_path_refuses_a_room_it_does_not_fit()
  local path = assert(testing.executable_path(4096))
  assert(path:sub(1, 1) == "/", "the executable's path is absolute")
  assert(testing.executable_path(#path + 1) == path)
  local short = testing.executable_path(#path)
  assert(short == nil, "a path with no room for its NUL came back as " ..
      tostring(short))
  assert(testing.executable_path(1) == nil)
end

--- `flock_kind`'s reading of an NFS file's mount (checked core only,
--- whose instrument reaches it): the lines of its device, the third
--- field, say whether local_lock "flock" or "all" is among the
--- filesystem's own options, after the lone "-"; a mount's own options
--- before it, another device's line, a word that only begins so, and a
--- line that does not parse say nothing.
local function test_flock_kind_reads_an_nfs_mounts_local_lock()
  local sample = table.concat({
    "22 1 8:1 / / rw,relatime shared:1 - ext4 /dev/sda1 rw",
    "30 22 0:40 / /home rw,relatime shared:5 - nfs4 server:/home " ..
      "rw,vers=4.2,rsize=1048576,local_lock=none,addr=10.0.0.1",
    "31 22 0:41 / /mnt/my\\040share rw master:3 shared:7 - nfs server:/a local_lock=flock,rw",
    "32 22 0:42 / /srv rw - nfs server:/srv rw,vers=3,local_lock=all",
    "33 22 0:43 / /opt rw,local_lock=flock - nfs server:/opt rw,local_lock=flocks",
    "a line that does not parse",
    "34 22 0:44 / /mnt/nosep rw shared:9 local_lock=flock",
  }, "\n") .. "\n"
  local want: {string:boolean} = { ["8:1"] = false, ["0:40"] = false, ["0:41"] = true,
    ["0:42"] = true, ["0:43"] = false, ["0:44"] = false, ["0:4"] = false, ["0:420"] = false }
  for device, local_flock in pairs(want) do
    assert(testing.mountinfo_local_flock(sample, device) == local_flock, device)
  end
  assert(not testing.mountinfo_local_flock("", "0:41"))
  assert(testing.mountinfo_local_flock("32 22 0:42 / /srv rw - nfs s:/srv local_lock=all", "0:42"),
    "a last line with no newline")
end
