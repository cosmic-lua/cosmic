--- Test support shared by cosmic/child_lua_test.tl, cosmic/child_lua_strays_test.tl and cosmic/child_tool_test.tl.
--- Provides helpers to run this program again past its launcher with a Lua chunk, chunk prefixes for building chunks,
--- and the host pid of a child's process.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

local record child_lua_fixture
  --- Chunk prefix that loads cosmic.fs as `Fs`.
  mut FS: string
  --- Chunk prefix for a chunk that starts a descendant. Defines `again(chunk, opts)`, which starts this program again
  --- like `lua` to run `chunk`. `again` passes the chunk process's environment, and takes only the options
  --- `process_group` and `ends_with_parent`. A chunk that leaves a descendant running exits with [`sys.exit`] to bypass the garbage
  --- collector, because finalizing the handle ends the descendant. That leaves the descendant running like a shell's
  --- `&`.
  mut AGAIN: string
end

child_lua_fixture.FS = 'local Fs = require("cosmic.fs") '

child_lua_fixture.AGAIN = [[
local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Proc = require("cosmic.proc")
local function again(chunk: string, opts?: Child.Options): Child.Handle
  local relaunch = assert(Proc.relaunch())
  local argv: mut {string} = {}
  for _, word in ipairs(relaunch.argv) do argv[#argv + 1] = word end
  argv[#argv + 1] = "-e"
  argv[#argv + 1] = chunk
  local env: mut {string:string} = Env.all()
  for name, value in pairs(relaunch.env) do env[name] = value end
  local given: Child.Options = opts or { timeout_ns = Child.FOREVER }
  local handle = assert(Child.start(argv, { timeout_ns = Child.FOREVER, env = env, fds = relaunch.fds, process_group = given.process_group, ends_with_parent = given.ends_with_parent }))
  return handle
end
]]

--- Returns argv and options (via [`Test.cosmic`]) for [`Child.run`] or [`Child.start`] to run this program again past
--- its launcher, executing the Teal chunk `chunk` with `args` as `...`. Tests start this child instead of relying on
--- the system's shell.
function child_lua_fixture.lua(chunk: string, args?: {string}, opts?: Child.Options): Test.Start
  local words: mut {string} = { "-e", chunk }
  for _, word in ipairs(args or {}) do
    words[#words + 1] = word
  end
  return Test.cosmic(words, opts)
end

--- Returns a chunk statement that sleeps for `ms` milliseconds.
function child_lua_fixture.sleeping(ms: integer): string
  return 'local _, _ = require("cosmic.clock").sleep(require("cosmic.clock").ms(' .. tostring(ms) .. ')) '
end

--- Returns the pid, in this process's pid namespace, of the process identified by `pid` inside the pid namespace of
--- `within` (a live child of this process). Returns `pid` unchanged unless `within` was started in its own pid
--- namespace (a `policy` with `isolate`). In that case, it matches the process by the last number in its NSpid and
--- returns nil if no process matches. A process started without its own pid namespace shares the worker's namespace,
--- sandboxed or not.
function child_lua_fixture.host_pid(within: integer, pid: integer): integer?
  local own, _ = sys.readlink("/proc/self/ns/pid")
  local theirs, _ = sys.readlink("/proc/" .. tostring(within) .. "/ns/pid")
  if theirs == nil or theirs == own then return pid end
  local names = assert(Fs.list("/proc"))
  for _, name in ipairs(names) do
    local number = math.tointeger(tonumber(name:match("^%d+$")))
    local seen: string? = nil
    if number ~= nil then
      local link, _ = sys.readlink("/proc/" .. name .. "/ns/pid")
      seen = link
    end
    if seen == theirs then
      local read, _ = Fs.read("/proc/" .. name .. "/status")
      local status = read or ""
      local nspid = status:match("\nNSpid:([^\n]*)") or ""
      if tonumber(nspid:match("(%d+)%s*$")) == pid then return number end
    end
  end
  return nil
end

return child_lua_fixture
