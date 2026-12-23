--- What a worker held by internal.build.test_hold's restriction ("forbid": its
--- module declares no `tool`, `lua` or `nests`) reaches, probed from
--- inside one: this module's own worker. The hold takes `x` off the
--- program's files, which stay readable but run for no one, under any
--- name the worker has for them: /proc/self/exe, the bind its start ran,
--- or the core's name on the host, which a sealed worker is granted.
--- Only Landlock holds so (`requires`). internal/build/test_hold_tool_test.tl,
--- whose module declares `nest` and so is never held this way, tests the
--- hold's parts.

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

--- Nothing beyond what every worker has: a grant of the tool (o/bin)
--- would key it as one that declares `tool`, which is not held so.
Test.policy{
  requires = { "landlock" },
}

--- The paths at which this process's root shows a file that is its core
--- (the device and inode /proc/self/exe leads to, or its name, which holds
--- the hash of its bytes), from its mount table.
local function core_names(): {string}
  local core = assert(sys.stat("/proc/self/exe"))
  local core_name = assert(sys.readlink("/proc/self/exe")):match("/(core%-[^/]+)$")
  local table_text = assert(Fs.read("/proc/self/mountinfo"))
  local out: mut {string} = {}
  for line in table_text:gmatch("[^\n]+") do
    local fields: mut {string} = {}
    for field in line:gmatch("%S+") do
      fields[#fields + 1] = field
    end
    local point = Array.at(fields, 5):gsub("\\(%d%d%d)", function(octal: string): string
      return string.char(math.tointeger(tonumber(octal, 8)) or 0)
    end)
    local there, _ = sys.stat(point)
    if there ~= nil and there.kind == "file" and ((there.dev == core.dev and there.ino == core.ino) or
        (core_name ~= nil and point:match("/(core%-[^/]+)$") == core_name)) then
      out[#out + 1] = point
    end
  end
  return out
end

local function test_a_held_worker_runs_its_core_by_no_name()
  local names: mut {string} = { "/proc/self/exe" }
  for _, name in ipairs(core_names()) do
    names[#names + 1] = name
  end
  local readable = 0
  for _, name in ipairs(names) do
    local fd, _ = sys.open(name, sys.O_RDONLY)
    if fd ~= nil then
      readable = readable + 1
      local _, _ = sys.close(fd)
    end
    local ran, trouble = Child.run({ name, "--version" }, { timeout_ns = Child.FOREVER, stdout = "capture",
      stderr = "stdout" })
    assert(ran == nil and tostring(trouble):find("Permission denied", 1, true) ~= nil,
      name .. " ran: " .. (if ran ~= nil then tostring(ran.stdout) else tostring(trouble) end))
  end
  -- A test that lays out a program reads the core's bytes.
  assert(readable > 0, "no name of the core reads: " .. table.concat(names, " "))
end

--- The program's own name for itself reads, though it runs for no one: a
--- program that hashes its own file is tested as it is run. A root
--- runner's worker runs a copy of the core, which its hold does not name.
local function test_a_held_worker_reads_its_program_by_its_own_name()
  local own = assert(Proc.executable())
  local bytes = assert(Fs.read(own))
  assert(#bytes == assert(sys.stat("/proc/self/exe")).size, own .. " is not the running core")
end

--- The store a held worker attaches is read through the descriptor its
--- start opened, never by its name: the hold grants none, and the store
--- sits beneath no path the hold grants either, the worker's own /tmp
--- among them ([`internal.build.test_sandbox`]'s `held_store`).
local function test_a_held_worker_opens_its_store_by_no_name()
  local opened: mut {string} = {}
  local tried = 0
  for _, path in ipairs(Store.paths()) do
    local there, _ = sys.stat(path)
    if there ~= nil and there.kind == "file" then
      tried = tried + 1
      local fd, trouble = sys.open(path, sys.O_RDONLY)
      if fd ~= nil then
        local _, _ = sys.close(fd)
        opened[#opened + 1] = path
      else
        assert(tostring(trouble):find("Permission denied", 1, true) ~= nil, path .. ": " .. tostring(trouble))
      end
    end
  end
  assert(tried > 0, "no file of the store to open: " .. table.concat(Store.paths(), " "))
  assert(#opened == 0, "the store opens by name: " .. table.concat(opened, " "))
end
