--- [`internal.cosmic.start_files`]: where a start's own files go, for a user with a cache, one without and root.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local StartFiles = require("internal.cosmic.start_files")
local sys = require("cosmic.sys")

Test.policy{ profiles = { "cosmic" } }

--- What [`StartFiles.mkdtemp`] makes under these variables, set for this test alone.
local function made_with(home: string, tmpdir: string): string
  assert(sys.setenv("HOME", home))
  assert(sys.setenv("XDG_CACHE_HOME", ""))
  assert(sys.setenv("TMPDIR", tmpdir))
  return (assert(StartFiles.mkdtemp("probe-")))
end

--- It is the user's own, by its real path, and in the cache, not TMPDIR.
local function test_a_start_keeps_its_files_in_the_cache(tmp: string)
  local real = assert(Fs.absolute(tmp))
  assert(Fs.mkdirs(real .. "/home"))
  assert(Fs.mkdirs(real .. "/tmp"))
  local dir = made_with(real .. "/home", real .. "/tmp")
  local parent = if sys.geteuid() == 0 then "/run/cosmic-sandbox-starts" else real .. "/home/.cache/cosmic/starts" end
  assert(Fs.dirname(dir) == parent, dir)
  local st = assert(Fs.lstat(dir))
  assert(st.kind == "dir" and (st.mode & 4095) == 448 and st.uid == sys.geteuid())
  assert(Fs.remove_tree(dir))
end

--- With no home, and so no cache, it is in TMPDIR.
local function test_a_start_with_no_home_uses_the_temporary_directory(tmp: string)
  if sys.geteuid() == 0 then Test.skip("a root caller's are in /run") end
  local real = assert(Fs.absolute(tmp))
  local dir = made_with("", real)
  assert(Fs.dirname(dir) == real, dir)
  assert(StartFiles.directory() == nil)
end

--- So it is where the cache's directory cannot be written.
local function test_a_start_whose_cache_is_shut_uses_the_temporary_directory(tmp: string)
  if sys.geteuid() == 0 then Test.skip("a root caller's are in /run") end
  local real = assert(Fs.absolute(tmp))
  local shut = real .. "/home/.cache/cosmic/starts"
  assert(Fs.mkdirs(shut))
  assert(Fs.mkdirs(real .. "/tmp"))
  assert(sys.chmod(shut, 320))
  local dir = made_with(real .. "/home", real .. "/tmp")
  assert(Fs.dirname(dir) == real .. "/tmp", dir)
end

--- Two calls make two directories.
local function test_each_call_makes_another()
  local one, two = assert(StartFiles.mkdtemp("probe-")), assert(StartFiles.mkdtemp("probe-"))
  assert(one ~= two)
  assert(Fs.remove_tree(one))
  assert(Fs.remove_tree(two))
end
