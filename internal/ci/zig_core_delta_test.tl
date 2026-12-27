local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local ZigCoreDelta = require("internal.ci.zig_core_delta")

--- What a run wrote after its mark, a link among it, is collected with its times and laid over a copy of the entry it was
--- made on, and nothing else is; what an earlier collection left goes.
local function test_what_a_run_wrote_is_laid_over_the_entry(tmp: string)
  local build, delta, entry = tmp .. "/build", tmp .. "/delta", tmp .. "/entry"
  assert(Fs.mkdirs(build .. "/zig-cache/o"))
  assert(Fs.write(build .. "/zig-cache/kept", "kept"))
  assert(Fs.write(build .. "/zig-cache/o/changed", "before"))
  assert(Fs.copy_tree(build, entry))
  assert(Fs.mkdirs(delta .. "/stale"))
  assert(Fs.write(build .. ".restored", ""))
  -- A file system may give the mark and a write just after it one time.
  assert(Clock.sleep(Clock.ms(30)))
  assert(Fs.write(build .. "/zig-cache/o/changed", "after"))
  assert(Fs.write(build .. "/zig-cache/new", "new"))
  assert(Fs.symlink("new", build .. "/zig-cache/link"))
  -- A time set back is no sign of an old file: its status changed now.
  assert(Fs.set_mtime(build .. "/zig-cache/new", 1000000000))
  local got = ZigCoreDelta.collect(build, delta)
  assert(got.files == 3, tostring(got.files) .. " files")
  assert(not assert(Fs.status(delta .. "/zig-cache/kept")).exists and not assert(Fs.status(delta .. "/stale")).exists)
  assert(ZigCoreDelta.apply(entry, delta) == 3)
  assert((assert(Fs.read(entry .. "/zig-cache/kept"))) == "kept" and (assert(Fs.read(entry .. "/zig-cache/o/changed"))) == "after")
  assert((assert(Fs.read(entry .. "/zig-cache/link"))) == "new" and assert(sys.lstat(entry .. "/zig-cache/link")).kind == "link")
  assert(assert(sys.lstat(entry .. "/zig-cache/new")).mtime == 1000000000, "a laid file lost its time")
end

local function test_a_build_with_no_mark_is_refused(tmp: string)
  assert(Fs.mkdirs(tmp .. "/build"))
  local ok, why = pcall(ZigCoreDelta.collect, tmp .. "/build", tmp .. "/delta")
  assert(not ok and tostring(why):find("nothing marks what the run wrote", 1, true) ~= nil, tostring(why))
end
