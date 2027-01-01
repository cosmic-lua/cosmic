--- What a program of [`cosmic.fs.srv`] tells of the changes of its files, as the cache of another one hears it.

local cache_tree = require("internal.cosmic.cache_tree")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local type FileTree = require("internal.cosmic.file_tree")
local Fs = require("cosmic.fs")
local FsSrv = require("cosmic.fs.srv")
local Fuzz = require("cosmic.fuzz")
local Net = require("cosmic.net")
local ninep_client = require("internal.cosmic.ninep_client")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")

-- A worker's filter refuses to watch files unless it can hold a root of its own.
Test.policy{ grants = { { calls = "nest" } }, loopback = { "127.0.0.1" }, timeout = 60 }

local READS <const>: FileTree.How = { reads = true, writes = false, appends = false, empties = false }

--- Calls `does` with a cache of the files of this program.
local function cached(does: function(cache: cache_tree.Cache))
  Poll.run(function()
    local server <close> = assert(FsSrv.listen(Net.tcp("127.0.0.1", 0)))
    local cache = cache_tree.new(ninep_client.disk(server.address, 0))
    does(cache)
    assert(cache.hearing and not cache.deaf)
    cache:close()
  end)
end

--- Waits until `is` holds.
local function soon(is: function(): boolean)
  for _ = 1, 1000 do
    if is() then return end
    assert(Clock.sleep(Clock.ms(3)))
  end
  error("it did not come", 2)
end

--- Returns the bytes of `path`, or nil if it is not there.
local function text(cache: cache_tree.Cache, path: string): string?
  local open <const> = cache:open(path, READS)
  if open == nil then return nil end
  local data = assert(open:read(0, 1 << 20))
  assert(open:close(true))
  return data
end

local function test_changes_of_a_plain_folder_are_told(given: string)
  local tmp = assert(sys.realpath(given))
  assert(Fs.mkdirs(tmp .. "/a/b/c"))
  assert(Fs.write(tmp .. "/a/b/c/f", "one"))
  cached(function(cache: cache_tree.Cache)
    local file = tmp .. "/a/b/c/f"
    assert(text(cache, file) == "one" and assert(cache:look(file)).size == 3)
    assert(cache:look(tmp .. "/a/b/c/new") == nil)
    -- In place, and by a new file.
    assert(Fs.append(file, " more"))
    soon(function(): boolean return text(cache, file) == "one more" end)
    assert(Fs.write(file, "two"))
    soon(function(): boolean return text(cache, file) == "two" end)
    assert(sys.chmod(file, 0x180))
    soon(function(): boolean return (assert(cache:look(file)).mode & 0x1ff) == 0x180 end)
    assert(Fs.write(tmp .. "/a/b/c/new", "n"))
    soon(function(): boolean return cache:look(tmp .. "/a/b/c/new") ~= nil end)
    assert(assert(cache:list(tmp .. "/a/b/c"))["new"] == "file")
    -- A folder on the way.
    assert(Fs.rename(tmp .. "/a", tmp .. "/z"))
    soon(function(): boolean return cache:look(file) == nil end)
    assert(text(cache, tmp .. "/z/b/c/f") == "two")
    assert(Fs.append(tmp .. "/z/b/c/f", "!"))
    soon(function(): boolean return text(cache, tmp .. "/z/b/c/f") == "two!" end)
    assert(Fs.remove_tree(tmp .. "/z/b"))
    soon(function(): boolean return cache:look(tmp .. "/z/b/c") == nil end)
    assert(next(assert(cache:list(tmp .. "/z"))) == nil)
  end)
end

--- A folder that was only on the way to another one is watched as a whole once it is asked for itself.
local function test_a_folder_on_the_way_is_asked_for_later(given: string)
  local tmp = assert(sys.realpath(given))
  assert(Fs.mkdirs(tmp .. "/a/b/c"))
  cached(function(cache: cache_tree.Cache)
    assert(cache:look(tmp .. "/a/b/c") ~= nil)
    for _, folder in ipairs({ tmp .. "/a/b", tmp .. "/a", tmp }) do
      assert(next(assert(cache:list(folder))) ~= nil)
      for _, name in ipairs({ "one", "two" }) do
        assert(Fs.write(folder .. "/" .. name, "x"))
        soon(function(): boolean return assert(cache:list(folder))[name] ~= nil end)
      end
    end
  end)
end

--- What is mounted or bound over a path changes the files there, and a volume tells of its own.
local function test_changes_of_what_is_mounted_are_told(given: string)
  local tmp = assert(sys.realpath(given))
  assert(Fs.mkdirs(tmp .. "/at"))
  assert(Fs.mkdirs(tmp .. "/other"))
  assert(Fs.write(tmp .. "/at/f", "below"))
  assert(Fs.write(tmp .. "/other/f", "bound"))
  cached(function(cache: cache_tree.Cache)
    assert(text(cache, tmp .. "/at/f") == "below")
    local volume <close> = assert(Volume.open(tmp .. "/v.db"))
    assert(volume:mount(tmp .. "/at/v"))
    assert(Fs.write(tmp .. "/at/v/f", "in it"))
    soon(function(): boolean return text(cache, tmp .. "/at/v/f") == "in it" end)
    assert(Fs.write(tmp .. "/at/v/f", "changed"))
    soon(function(): boolean return text(cache, tmp .. "/at/v/f") == "changed" end)
    assert(volume:close())
    assert(Directory.bind(tmp .. "/other", tmp .. "/at"))
    soon(function(): boolean return text(cache, tmp .. "/at/f") == "bound" end)
    assert(Fs.append(tmp .. "/other/f", "!"))
    soon(function(): boolean return text(cache, tmp .. "/at/f") == "bound!" end)
    assert(Directory.unmount(tmp .. "/at"))
    soon(function(): boolean return text(cache, tmp .. "/at/f") == "below" end)
  end)
end

local function names_of<T>(names: {string: T}): {string}
  local all: mut {string} = {}
  for name in pairs(names) do
    all[#all + 1] = name
  end
  return all
end

--- What is at `path` and below it, a line for each name. `look`, `list` and `read` say what is there.
local function written_down(path: string, name: string, look: function(string): (string?, string), list: function(string): {string}, out: mut {string})
  local kind, what = look(path)
  if kind == nil then return end
  out[#out + 1] = name .. " " .. what
  if kind ~= "dir" then return end
  local names: mut {string} = {}
  for _, one in ipairs(list(path)) do
    if one ~= "." and one ~= ".." then names[#names + 1] = one end
  end
  table.sort(names)
  for _, one in ipairs(names) do
    written_down(path .. "/" .. one, name .. "/" .. one, look, list, out)
  end
end

local function through(cache: cache_tree.Cache, path: string): string
  local out: mut {string} = {}
  written_down(path, "", function(at: string): (string?, string)
    local look, _ = cache:look(at)
    if look == nil then return nil, "" end
    return look.kind, ("%s %o %d %d %s"):format(look.kind, look.mode, look.size, look.modified or 0, if look.kind == "file" then text(cache, at) or "gone" else "" end)
  end, function(at: string): {string}
    local names, _ = cache:list(at)
    return names_of(names or {})
  end, out)
  return table.concat(out, "\n")
end

local function on_disk(path: string): string
  local out: mut {string} = {}
  written_down(path, "", function(at: string): (string?, string)
    local st, _ = sys.lstat(at)
    if st == nil then return nil, "" end
    return st.kind, ("%s %o %d %d %s"):format(st.kind, st.mode & 0xfff, st.size, st.mtime * 1000000000 + st.mtime_ns, if st.kind == "file" then Fs.read(at) or "gone" else "" end)
  end, function(at: string): {string}
    local names, _ = sys.readdir(at)
    return names_of(names or {})
  end, out)
  return table.concat(out, "\n")
end

local runs = 0

--- After any changes that a program makes while another one reads through its cache, the cache has what the disk has.
local function fuzz_a_cache_comes_to_what_the_disk_has(tmp: string): Fuzz.Target
  local base = assert(sys.realpath(tmp))
  local function path_of(src: Fuzz.Source): string
    local parts: mut {string} = {}
    repeat
      parts[#parts + 1] = Fuzz.pick(src, { "a", "b", "c" })
    until not Fuzz.more(src, #parts, 3)
    return table.concat(parts, "/")
  end
  return Fuzz.target({
    name = "cache of a plain folder",
    cost = 8,
    gen = function(src: Fuzz.Source): string
      local calls: mut {string} = {}
      repeat
        calls[#calls + 1] = Fuzz.pack({ Fuzz.pick(src, { "mkdir", "mkdir", "put", "put", "replace", "append", "rename", "rename", "remove", "chmod", "see", "see", "wait" }), path_of(src), path_of(src) })
      until not Fuzz.more(src, #calls, 40)
      return Fuzz.pack(calls)
    end,
    check = function(input: string): boolean, string
      runs = runs + 1
      local root = ("%s/run-%d"):format(base, runs)
      assert(sys.mkdir(root, 0x1ed))
      local has, wants = "", ""
      cached(function(cache: cache_tree.Cache)
        local _ = through(cache, root)
        local readers: mut {Poll.Task} = {}
        for i, call in ipairs(Fuzz.unpack(input)) do
          local fields = Fuzz.unpack(call)
          local verb, one, other = fields[1] or "", root .. "/" .. (fields[2] or ""), root .. "/" .. (fields[3] or "")
          if verb == "mkdir" then
            local _, _ = sys.mkdir(one, 0x1ed)
          elseif verb == "put" then
            local fd, _ = sys.open(one, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0x1a4)
            if fd ~= nil then
              assert(sys.write(fd, tostring(i)))
              assert(sys.close(fd))
            end
          elseif verb == "replace" then
            local _, _ = Fs.write(one, "r" .. tostring(i))
          elseif verb == "append" then
            local _, _ = Fs.append(one, "+")
          elseif verb == "rename" then
            local _, _ = sys.rename(one, other)
          elseif verb == "remove" then
            local _, _ = Fs.remove_tree(one)
          elseif verb == "chmod" then
            local _, _ = sys.chmod(one, if i % 2 == 0 then 0x1c0 else 0x1ed end)
          elseif verb == "see" then
            readers[#readers + 1] = Poll.spawn(function() local _ = through(cache, root) end)
          else
            assert(Clock.sleep(Clock.ms(1)))
          end
        end
        for _, reader in ipairs(readers) do
          assert(reader:join())
        end
        wants = on_disk(root)
        for _ = 1, 300 do
          has = through(cache, root)
          if has == wants then break end
          assert(Clock.sleep(Clock.ms(2)))
        end
      end)
      if wants:find("file", 1, true) ~= nil then Fuzz.label("has a file") end
      assert(sys.remove_tree(root))
      return has == wants, "disk:\n" .. wants .. "\ncache:\n" .. has
    end,
    requires = { "has a file" },
  })
end
