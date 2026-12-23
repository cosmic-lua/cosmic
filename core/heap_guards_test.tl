--- The guard pages of mimalloc's heap (MI_SECURE=5, internal/build/vendor_libs.zig) stand in the page tables on
--- a kernel that can hold them there, and split no mapping (patch/mimalloc/02-guard-pages-split-no-mapping.txt):
--- a process may have 65,530 mappings, and a heap whose every 64 KiB made two ran out of them at about 2 GB.

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ profiles = { "proc" }, requires = { "os:linux", "proc" } }

--- This process's private anonymous mappings that it may read and write, as { start, end }, and how many
--- mappings of any kind it has.
local function mappings(): {{integer}}, integer
  local writable: mut {{integer}} = {}
  local count = 0
  for line in assert(Fs.read("/proc/self/maps")):gmatch("[^\n]+") do
    count = count + 1
    local from, to = line:match("^(%x+)%-(%x+) rw%-p %x+ 00:00 0")
    if from ~= nil and to ~= nil then
      writable[#writable + 1] = { assert(math.tointeger(tonumber(from, 16))), assert(math.tointeger(tonumber(to, 16))) }
    end
  end
  return writable, count
end

--- The bytes of a page of this kernel, as /proc/self/smaps says.
local function page_size(): integer
  local kib = assert(Fs.read("/proc/self/smaps")):match("KernelPageSize:%s+(%d+) kB")
  return assert(math.tointeger(tonumber(kib))) * 1024
end

--- How many pages of `ranges` are guards: bit 58 of a page's entry in /proc/self/pagemap.
local function guards(ranges: {{integer}}): integer
  local found, page = 0, page_size()
  -- The file is root's while the process is not dumpable, as a sandboxed worker is not.
  local dumpable = assert(sys.dumpable())
  assert(sys.dumpable(1))
  local fd = assert(sys.open("/proc/self/pagemap", sys.O_RDONLY))
  for _, range in ipairs(ranges) do
    local at, stop = (range[1]! // page) * 8, (range[2]! // page) * 8
    while at < stop do
      local data = assert(sys.pread(fd, math.min(stop - at, 65536), at))
      if #data == 0 then break end
      for i = 1, #data - 7, 8 do
        if ((string.unpack("<I8", data, i) >> 58) & 1) == 1 then found = found + 1 end
      end
      at = at + #data
    end
  end
  assert(sys.close(fd))
  assert(sys.dumpable(dumpable))
  return found
end

--- Sixty megabytes of small tables, whose guards were about 2,000 mappings.
local function heap(): {{integer}}
  local held: mut {{integer}} = {}
  for i = 1, 700000 do
    held[i] = { i, i }
  end
  return held
end

local function test_a_heap_of_small_blocks_is_guarded_and_takes_few_mappings()
  local release = assert(sys.uname()).release
  local major, minor = release:match("^(%d+)%.(%d+)")
  local version = assert(tonumber(major)) * 1000 + assert(tonumber(minor))
  if version < 6013 then Test.skip("Linux " .. release .. " has no MADV_GUARD_INSTALL") end
  local _, before = mappings()
  local held = heap()
  local writable, after = mappings()
  assert(after - before < 200, "a heap of 700,000 tables took " .. tostring(after - before) .. " mappings")
  -- An older kernel does not say in pagemap which pages are guards.
  if version >= 6015 then
    -- About 1,000 on x86_64, and a quarter of that on aarch64, whose mimalloc pages are four times as large.
    local found = guards(writable)
    assert(found > 100, "of the heap's pages only " .. tostring(found) .. " are guards")
  end
  assert(#held == 700000)
end

--- What was a guard is plain memory once its page is freed: a block that spans many of them is written whole.
local function test_freed_guards_do_not_stand_in_a_later_block()
  for _ = 1, 3 do
    assert(#heap() == 700000)
    collectgarbage("collect")
    local large = ("x"):rep(40 * 1024 * 1024)
    assert(#large == 40 * 1024 * 1024 and large:sub(-1) == "x")
  end
end
