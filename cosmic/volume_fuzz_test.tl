--- A property of [`cosmic.volume`]: a program that makes and changes files in a mounted volume gets the answers, error
--- numbers included, that it gets in a directory of the system. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs
--- (cosmic/fuzz.tl).

local cache_tree = require("internal.cosmic.cache_tree")
local disk_files = require("internal.cosmic.disk_files")
local Fuzz = require("cosmic.fuzz")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local ninep_limiter = require("internal.build.ninep_limiter")
local ninep_client = require("internal.cosmic.ninep_client")
local served_files = require("internal.cosmic.served_files")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local volume_calls = require("internal.cosmic.volume_calls")
local volume_server = require("internal.cosmic.volume_server")
local Fs = require("cosmic.fs")

Test.policy{ loopback = { "127.0.0.1" }, timeout = 60 }

--- The names files are made under. Few, so that calls meet each other's files.
local NAMES <const> = { "a", "b", "c" }

--- Where a kernel's answer to a wrong call is its own, only that it refused is held to be the same.
local NUMBERS <const> = sys.uname()!.sysname == "Linux"

--- A path of up to four parts beneath the root.
local function gen_path(src: Fuzz.Source): string
  local parts: mut {string} = {}
  repeat
    parts[#parts + 1] = if src:int(1, 9) == 1 then Fuzz.pick(src, { "..", ".", "" }) else Fuzz.pick(src, NAMES) end
  until not Fuzz.more(src, #parts, 4)
  if src:int(1, 12) == 1 then parts[#parts + 1] = "" end
  -- One that starts with a slash would leave the root.
  return (table.concat(parts, "/"):gsub("^/+", ""))
end

--- One call: its name, two paths, two numbers.
local function gen_call(src: Fuzz.Source): string
  local call = Fuzz.pick(src, {
    "mkdir", "mkdir", "mkdir", "put", "put", "put", "symlink", "symlink", "rename", "rename", "rename_new", "unlink",
    "rmdir", "remove_tree", "stat", "lstat", "readdir", "readlink", "realpath", "chmod", "utime", "chdir", "access",
    "open", "open", "open", "open_dir", "read", "read", "pread", "write", "write", "seek", "truncate", "fstat", "close",
    "dup", "openat", "fstatat", "mkdirat", "unlinkat", "rmdirat", "renameat", "symlinkat", "readlinkat", "chmodat",
    "open_dir_at", "get", "get", "replace", "replace", "keep",
  })
  return ("%s|%s|%s|%d|%d"):format(call, gen_path(src), gen_path(src), src:int(0, 255),
    if src:int(0, 3) == 0 then src:int(0, 70000) else src:int(0, 40) end)
end

local function gen(src: Fuzz.Source): string
  local calls: mut {string} = {}
  repeat
    calls[#calls + 1] = gen_call(src)
  until not Fuzz.more(src, #calls, 60)
  return table.concat(calls, "\n")
end

--- Whether `path`, from the directory `here`, leads out of `root`, which would have two runs share files.
local function leaves(root: string, here: string, path: string): boolean
  local at = here .. "/" .. path
  for _ = 1, 50 do
    local above, name = at:match("^(.*)/([^/]+)/*$")
    if above == nil or name == nil then return false end
    if name == "." or name == ".." or name == "" then above, name = at, "" end
    -- macOS answers for a file as for a directory.
    if sys.stat(above .. "/") == nil then return false end
    local real, _, _ = sys.realpath(above .. "/")
    if real == nil then return false end
    if real ~= root and not String.starts_with(real, root .. "/") then return true end
    if name == "" then return false end
    local target, _, _ = sys.readlink(real .. "/" .. name)
    if target == nil then return false end
    at = real .. "/" .. target
  end
  return false
end

--- What `fn` said of a call that failed.
local function refusal(errno: integer): string
  return if NUMBERS then "errno " .. tostring(errno) else "refused" end
end

local function effect(done: boolean, why: string?, errno: integer?): string
  return if done and why == nil then "done" else refusal(errno or 0) end
end

local function told_stat(st: sys.Stat?, errno: integer?): string
  if st == nil then return refusal(errno or 0) end
  if st.kind == "dir" then return ("dir %o"):format(st.mode) end
  if st.kind == "link" then return "link " .. tostring(st.size) end
  return ("%s %o %d %d %s"):format(st.kind, st.mode, st.size, st.nlink,
    if st.mtime < 1000 then tostring(st.mtime) .. "." .. tostring(st.mtime_ns) else "now" end)
end

--- What each call of `input` answers in the directory `root`, a line for each, and at the end the whole tree.
local function run(root: string, input: string): {string}
  local told: mut {string} = {}
  local function tell(line: string)
    told[#told + 1] = line
  end
  local held: mut {integer: integer} = {}
  local function slot(n: integer): integer
    return held[n % 3 + 1] or -1
  end
  local function hold(n: integer, fd: integer?, errno: integer?): string
    if fd == nil then return refusal(errno or 0) end
    local at = n % 3 + 1
    local old = held[at]
    if old ~= nil then local _, _, _ = sys.close(old) end
    held[at] = fd
    return "open"
  end
  local function answer(call: string, one: string, two: string, n: integer, m: integer): string
    local path = if n % 2 == 0 then one else root .. "/" .. one end
    local name = one:match("[^/]+") or ""
    local other = two:match("[^/]+") or ""
    local done = false
    local why: string? = nil
    local errno: integer? = nil
    if call == "mkdir" then
      done, why, errno = sys.mkdir(path, 0x1c0 | (n & 0x3f))
    elseif call == "put" then
      local fd, _, fd_errno = sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0x180 | (n & 0x3f))
      if fd == nil then return refusal(fd_errno) end
      local wrote, _, write_errno = sys.write(fd, string.char(65 + n % 26):rep(m))
      local _, _, _ = sys.close(fd)
      return if wrote == nil then refusal(write_errno) else "wrote " .. tostring(wrote) end
    elseif call == "symlink" then
      local target = (if n % 5 == 0 then root .. "/" .. two else two end):gsub("/+$", "")
      done, why, errno = sys.symlink(target, path)
    elseif call == "replace" or call == "keep" then
      local data = ("x"):rep(n * 300)
      local writes = if call == "keep" then Fs.save else Fs.write end
      local wrote, trouble = writes(path, data, 0x180 | (n & 0x3f))
      if wrote == nil then
        -- The temporary file is then in the directory that it cannot replace, and kernels differ in what they look at first.
        local last = one:match("[^/]*$")
        return if last == "" or last == "." or last == ".." then "refused" else refusal(trouble.errno) end
      end
      done = true
    elseif call == "rename" then
      done, why, errno = sys.rename(path, two)
    elseif call == "rename_new" then
      -- macOS moves a link to itself.
      if not NUMBERS and one == two then return "skipped" end
      done, why, errno = sys.rename_new(path, two)
      -- Where the system refuses the call it tries another way, and gives the errno of that.
      if errno ~= nil then errno = sys.EINVAL end
    elseif call == "unlink" then
      done, why, errno = sys.unlink(path)
    elseif call == "rmdir" then
      done, why, errno = sys.rmdir(path)
    elseif call == "remove_tree" then
      if one:find(".", 1, true) ~= nil or name == "" then return "skipped" end
      done, why, errno = sys.remove_tree(path)
    elseif call == "stat" then
      local st, _, st_errno = sys.stat(path)
      return told_stat(st, st_errno)
    elseif call == "lstat" then
      local st, _, st_errno = sys.lstat(path)
      return told_stat(st, st_errno)
    elseif call == "readdir" then
      local names, _, names_errno = sys.readdir(path)
      if names == nil then return refusal(names_errno) end
      local lines: mut {string} = {}
      for entry, kind in pairs(names) do
        lines[#lines + 1] = entry .. " " .. kind
      end
      table.sort(lines)
      return table.concat(lines, ",")
    elseif call == "readlink" then
      local target, _, target_errno = sys.readlink(path)
      return if target == nil then refusal(target_errno) else if target:sub(1, #root) == root then target:sub(#root + 1) else target end end
    elseif call == "realpath" then
      -- macOS takes a file with "/" or "/.." behind it, which it refuses in every other call.
      if not NUMBERS and sys.stat(path) == nil then return "skipped" end
      local real, _, real_errno = sys.realpath(path)
      return if real == nil then refusal(real_errno) else real:sub(#root + 1) end
    elseif call == "chmod" then
      done, why, errno = sys.chmod(path, 0x1c0 | (n & 0x3f))
    elseif call == "utime" then
      -- macOS sets the time of a link that leads to itself.
      if not NUMBERS and path:sub(-1) == "/" and sys.stat(path) == nil then return "skipped" end
      done, why, errno = sys.utimensat(path, nil, nil, m % 1000, n)
    elseif call == "chdir" then
      local moved, _, chdir_errno = sys.chdir(path)
      if not moved then return refusal(chdir_errno) end
      local here = assert(sys.getcwd())
      return here:sub(#root + 1)
    elseif call == "access" then
      done, why, errno = sys.access(path, (n % 2) * 4)
    elseif call == "open" then
      local flags = ({ sys.O_RDONLY, sys.O_WRONLY, sys.O_RDWR, sys.O_RDWR })[n % 4 + 1]!
      if (n & 4) ~= 0 then flags = flags | sys.O_CREAT end
      -- macOS opens a directory that is there where Linux says that none can be made.
      local there, _, _ = sys.stat(path)
      if not NUMBERS and (n & 4) ~= 0 and there ~= nil and there.kind == "dir" then
        return "skipped"
      end
      if (n & 8) ~= 0 and (n & 4) ~= 0 then flags = flags | sys.O_EXCL end
      if (n & 16) ~= 0 and n % 4 ~= 0 then flags = flags | sys.O_TRUNC end
      if (n & 32) ~= 0 then flags = flags | sys.O_APPEND end
      if (n & 64) ~= 0 then flags = flags | sys.O_NOFOLLOW end
      local fd, _, fd_errno = sys.open(path, flags, 0x180)
      return hold(m, fd, fd_errno)
    elseif call == "open_dir" then
      local fd, _, fd_errno = sys.open_dir(root .. "/" .. one)
      return hold(m, fd, fd_errno)
    elseif call == "read" or call == "pread" then
      local got: string? = nil
      local got_errno = 0
      if call == "read" then
        local read, _, read_errno = sys.read(slot(n), m)
        got, got_errno = read, read_errno or 0
      else
        local read, _, read_errno = sys.pread(slot(n), m, n * 100)
        got, got_errno = read, read_errno or 0
      end
      if got == nil then return refusal(got_errno) end
      return tostring(#got) .. " " .. got:sub(1, 3) .. got:sub(-3)
    elseif call == "get" then
      -- A program that reads a whole file, or its beginning.
      local text, unread = Fs.read(path, if n % 2 == 0 then m else nil end)
      if text == nil then return refusal(unread.errno) end
      return "got " .. tostring(#text) .. " " .. text:sub(1, 3) .. text:sub(-3)
    elseif call == "write" then
      local wrote, _, wrote_errno = sys.write(slot(n), string.char(97 + n % 26):rep(m))
      return if wrote == nil then refusal(wrote_errno) else "wrote " .. tostring(wrote) end
    elseif call == "seek" then
      -- Where a directory ends is each file system's own.
      local held_st, _, _ = sys.fstat(slot(n))
      if held_st ~= nil and held_st.kind == "dir" then return "skipped" end
      local at, _, at_errno = sys.lseek(slot(n), if (n & 64) ~= 0 then -m else m end,
        ({ sys.SEEK_SET, sys.SEEK_CUR, sys.SEEK_END })[(n % 5) % 3 + 1]!)
      return if at == nil then refusal(at_errno) else "at " .. tostring(at) end
    elseif call == "truncate" then
      done, why, errno = sys.ftruncate(slot(n), m)
    elseif call == "fstat" then
      local st, _, st_errno = sys.fstat(slot(n))
      return told_stat(st, st_errno)
    elseif call == "close" then
      local fd = slot(n)
      if fd < 0 then return "none" end
      held[n % 3 + 1] = nil
      done, why, errno = sys.close(fd)
    elseif call == "dup" then
      local fd, _, fd_errno = sys.dup(slot(n))
      return hold(m, fd, fd_errno)
    elseif call == "openat" then
      local fd, _, fd_errno = sys.openat(slot(n), name, if (n & 8) ~= 0 then sys.O_RDWR | sys.O_CREAT else sys.O_RDONLY end, 0x180)
      return hold(m, fd, fd_errno)
    elseif call == "open_dir_at" then
      local fd, _, fd_errno = sys.open_dir_at(slot(n), name)
      return hold(m, fd, fd_errno)
    elseif call == "fstatat" then
      local st, _, st_errno = sys.fstatat(slot(n), name)
      return told_stat(st, st_errno)
    elseif call == "mkdirat" then
      done, why, errno = sys.mkdirat(slot(n), name, 0x1c0)
    elseif call == "unlinkat" then
      done, why, errno = sys.unlinkat(slot(n), name)
    elseif call == "rmdirat" then
      done, why, errno = sys.rmdirat(slot(n), name)
    elseif call == "renameat" then
      done, why, errno = sys.renameat(slot(n), name, other)
    elseif call == "symlinkat" then
      done, why, errno = sys.symlinkat(two, slot(n), name)
    elseif call == "readlinkat" then
      local target, _, target_errno = sys.readlinkat(slot(n), name)
      return if target == nil then refusal(target_errno) else if target:sub(1, #root) == root then target:sub(#root + 1) else target end end
    elseif call == "chmodat" then
      done, why, errno = sys.chmodat(slot(n), name, 0x1c0 | (n & 0x3f))
    end
    return effect(done, why, errno)
  end
  assert(sys.chdir(root))
  for line in input:gmatch("[^\n]+") do
    local call, one, two, n, m = line:match("^([^|]*)|([^|]*)|([^|]*)|(%d+)|(%d+)$")
    if call == nil or one == nil or two == nil or n == nil or m == nil then continue end
    local here, _, _ = sys.getcwd()
    local out = here == nil or leaves(root, here, one) or leaves(root, here, two) or leaves(root, root, one) or
      leaves(root, root, two)
    local said = (if out then "left out" else answer(call, one, two, math.tointeger(n) or 0, math.tointeger(m) or 0) end)
    tell(line .. " -> " .. said)
  end
  assert(sys.chdir(root))
  for _, fd in pairs(held) do
    local _, _, _ = sys.close(fd)
  end
  local function tree(path: string, depth: integer)
    local names, _, names_errno = sys.readdir(root .. path)
    if names == nil then
      tell(path .. " " .. refusal(names_errno))
      return
    end
    local sorted: mut {string} = {}
    for name in pairs(names) do
      sorted[#sorted + 1] = name
    end
    table.sort(sorted)
    for _, name in ipairs(sorted) do
      local whole = path .. "/" .. name
      local st, _, st_errno = sys.lstat(root .. whole)
      tell(whole .. " " .. told_stat(st, st_errno))
      if names[name] == "dir" and depth < 40 then tree(whole, depth + 1) end
    end
  end
  tree("", 0)
  return told
end

--- Which directory a run is in, so that none meets another's files.
local runs = 0

--- Runs `input` in a directory of the system and in one that `mount` mounts, and compares what they say.
local function compare(base: string, input: string, mount: function(mounted: string): (function())): boolean, string
  runs = runs + 1
  local real, mounted = ("%s/disk-%06d"):format(base, runs), ("%s/tree-%06d"):format(base, runs)
  assert(sys.mkdir(real, 0x1ed))
  local on_disk = run(real, input)
  assert(sys.chdir(base))
  assert(sys.remove_tree(real))
  local unmount = mount(mounted)
  local in_volume = run(mounted, input)
  assert(sys.chdir(base))
  unmount()
  for i, line in ipairs(on_disk) do
    if line:find("-> done", 1, true) ~= nil then Fuzz.label("changed something") end
    if in_volume[i] ~= line then
      return false, ("disk:   %s\nvolume: %s"):format(line, in_volume[i] or "nothing")
    end
  end
  return #on_disk == #in_volume, "only in the volume: " .. (in_volume[#on_disk + 1] or "")
end

local function fuzz_a_volume_answers_as_a_disk_does(tmp: string): Fuzz.Target
  local base = assert(sys.realpath(tmp))
  return Fuzz.target({
    name = "volume as a disk",
    gen = gen,
    check = function(input: string): boolean, string
      return compare(base, input, function(mounted: string): (function())
        local volume = assert(Volume.memory())
        assert(volume:mount(mounted))
        return function() assert(volume:close()) end
      end)
    end,
    requires = { "changed something" },
  })
end

--- The same for a program that has the volume from another one, over 9P.
local function fuzz_a_served_volume_answers_as_a_disk_does(tmp: string): Fuzz.Target
  local base = assert(sys.realpath(tmp))
  return Fuzz.target({
    name = "served volume as a disk",
    -- Each call is some messages.
    cost = 4,
    gen = gen,
    check = function(input: string): boolean, string
      local same, why = false, ""
      Poll.run(function()
        same, why = compare(base, input, function(mounted: string): (function())
          local volume = assert(Volume.memory())
          -- The sandbox of a test that draws inputs has no socket with a path, which is what volume_server.tl listens at by itself.
          local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
          local served = assert(volume_server.serve(volume.files, listener))
          -- As a program that this one starts has it.
          local away = served_files.at(volume.files.served!)
          assert(volume_calls.mount(away, mounted))
          return function()
            volume_calls.close(away)
            assert(volume_calls.unmount(away))
            served:close()
            assert(listener:close())
            assert(volume:close())
          end
        end)
      end)
      return same, why
    end,
    requires = { "changed something" },
  })
end

--- The same through a cache of the program that mounts it.
local function fuzz_a_cached_volume_answers_as_a_disk_does(tmp: string): Fuzz.Target
  local base = assert(sys.realpath(tmp))
  return Fuzz.target({
    name = "cached volume as a disk",
    cost = 4,
    gen = gen,
    check = function(input: string): boolean, string
      local same, why = false, ""
      Poll.run(function()
        same, why = compare(base, input, function(mounted: string): (function())
          local volume = assert(Volume.memory())
          local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
          local served = assert(volume_server.serve(volume.files, listener))
          local cache = cache_tree.new(ninep_client.disk(listener.address, 0))
          local files = disk_files.new(cache, served_files.of_disk(listener.address, sys.getpid(), ""), true, "")
          assert(volume_calls.mount(files, mounted))
          return function()
            volume_calls.close(files)
            assert(volume_calls.unmount(files))
            cache:close()
            served:close()
            assert(listener:close())
            assert(volume:close())
          end
        end)
      end)
      return same, why
    end,
    requires = { "changed something" },
  })
end

--- The same in a directory of a served volume, for a program that is given only that one. Nothing beside it changes.
local function fuzz_a_part_of_a_served_volume_answers_as_a_disk_does(tmp: string): Fuzz.Target
  local base = assert(sys.realpath(tmp))
  return Fuzz.target({
    name = "part of a served volume as a disk",
    cost = 4,
    gen = gen,
    check = function(input: string): boolean, string
      local same, why = false, ""
      Poll.run(function()
        same, why = compare(base, input, function(mounted: string): (function())
          local volume = assert(Volume.memory())
          local files = volume.files
          assert(files:make("/above", "dir", 0x1ed))
          assert(files:make("/above/part", "dir", 0x1ed))
          assert(files:make("/above/partly", "file", 0x1a4))
          local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
          local served = assert(volume_server.serve(files, listener))
          local between = ninep_limiter.start(listener.address, { { "/beside/none", "/above/part" } })
          local away = served_files.at(served_files.of_disk(between.address, sys.getpid(), files.beside!))
          volume_calls.adopt(away, mounted, mounted, "/above/part")
          return function()
            volume_calls.close(away)
            assert(volume_calls.unmount(away))
            between:close()
            served:close()
            assert(listener:close())
            local left = assert(files.db:one("SELECT group_concat(path, ' ' ORDER BY path) FROM file WHERE path NOT LIKE '/above/part/%'"))
            assert(left:text(1) == "/ /above /above/part /above/partly", left:text(1))
            assert(volume:close())
          end
        end)
      end)
      return same, why
    end,
    requires = { "changed something" },
  })
end
