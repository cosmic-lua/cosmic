--- How a sandboxed worker of `cosmic test` whose module does not declare
--- `tool` holds itself before anything of its test loads: to the paths,
--- promises and limits of the policy it was started under
--- ([`internal.build.test_policy`]), with `x` taken off this very program (which
--- stays readable) and no grant at the store, which its start placed
--- beneath no directory the hold grants ([`test_sandbox.held_store`]),
--- by the restriction
--- [`Sandbox.restrict`] puts up (core/process.h's `restrict_self`). What the program would run, the tool's own modules,
--- is no input of the test's key, so the test may not run it.
---
--- The runner writes the hold from the worker's policy (`of`) and hands it
--- to the worker as text (`--hold`, [`internal.build.test_worker`]); the worker
--- takes `x` off its own program and restricts itself (`restrict`). The
--- start's hold stays: its filter, its namespaces and its root still hold
--- the worker, so the restriction leaves to them what only they can tell
--- apart -- sockets, which a network namespace of its own holds, and the
--- calls that name another process by pid, which a pid namespace of its
--- own does -- once it has checked that the worker is in both.
---
--- The worker calls the raw binding, not [`Sandbox.restrict`]: the
--- harness reaches the host through raw bindings and the few library
--- modules internal/build/harness_epoch.tl's `library` names, and cosmic.sandbox
--- would bring the relay's and Seatbelt's modules with it.

local type Sandbox = require("cosmic.sandbox")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local process = require("internal.cosmic.process")
local confine = require("internal.build.confine")

local record test_hold
  --- A path a worker reaches, and how: letters of "rwxc".
  record Path
    path: string
    letters: string
  end

  --- What a worker holds itself to.
  record Hold
    paths: {Path}
    --- The promises its filter allows: "fork", "jit", "fattr", "setid".
    promises: {string}
    --- The limits, by the names restriction takes them (`core`, `nofile`, `fsize`, `cpu`).
    rlimits: {string:integer}
    --- Whether it leaves sockets to the start's hold, which it does where
    --- the start gave the worker inet sockets and a network namespace of
    --- its own to hold them (a `loopback` grant): elsewhere the start's
    --- filter refuses every socket, and the restriction's does too.
    sockets: boolean
    --- The runner's own pid and network namespaces, as /proc/self/ns
    --- names them, which the worker's must not be: a start that gave it
    --- none of its own would leave the restriction nothing to defer to.
    runner_pids: string
    runner_net: string
  end
end

--- The names restriction takes limits by, in the order a hold's text has them.
local rlimit_names <const>: {string} = { "core", "nofile", "fsize", "cpu" }

--- What a worker started under `policy` holds itself to: the policy's
--- paths at the names the worker sees them by, the sandbox's own /proc,
--- which the start grants under `isolate` "file", its promises but `nest`
--- (a worker that promises it is not held so: [`internal.build.test_key`]'s
--- `hold_of`), and its limits, no core dump among them. What only a
--- start can hold -- `isolate`, `loopback`, `setup` -- the start has
--- held already.
--- @param policy the worker's policy
--- @return the hold, nil and why where the policy does not merge
--- @return why, where it does not
function test_hold.of(policy: Sandbox.Policy): test_hold.Hold?, string
  -- Required here: only the runner, never a worker, writes a hold.
  local Policies = require("cosmic.sandbox")
  local merged, why = Policies.union(policy)
  if merged == nil then return nil, tostring(why) end
  return test_hold.of_merged(merged), ""
end

--- [`test_hold.of`] of a policy [`Sandbox.union`] has merged already.
--- A worker whose scratch directory is one it makes in the sandbox's own
--- /tmp (`own_tmp`, that directory) is held to it alone in /tmp's place:
--- the start grants /tmp whole only so the worker can make it, and /tmp
--- holds what else the start bound there, the sealed database its core
--- runs on among them, which the worker reads through descriptors alone.
--- @param merged the worker's merged policy
--- @param own_tmp its scratch directory in the sandbox's own /tmp, where it has one
--- @return the hold
function test_hold.of_merged(merged: Sandbox.Policy, own_tmp?: string): test_hold.Hold
  local Policies = require("cosmic.sandbox")
  local paths: mut {test_hold.Path} = {}
  for _, grant in ipairs(Policies.paths(merged)) do
    local path = if own_tmp ~= nil and grant.path == "/tmp" then own_tmp else grant.path end
    paths[#paths + 1] = { path = path, letters = grant.letters }
  end
  for _, kind in ipairs(merged.isolate or {}) do
    if kind == "file" then paths[#paths + 1] = { path = "/proc", letters = "r" } end
  end
  local promises: mut {string} = {}
  for _, call in ipairs(Policies.calls(merged)) do
    if call ~= "nest" then promises[#promises + 1] = call end
  end
  local limits = merged.limits or {}
  local rlimits: mut {string:integer} = { core = 0 }
  local open_files, file_bytes, cpu_seconds = limits.open_files, limits.file_bytes, limits.cpu_seconds
  if open_files ~= nil then rlimits["nofile"] = open_files end
  if file_bytes ~= nil then rlimits["fsize"] = file_bytes end
  if cpu_seconds ~= nil then rlimits["cpu"] = cpu_seconds end
  local runner_pids, _ = sys.readlink("/proc/self/ns/pid")
  local runner_net, _ = sys.readlink("/proc/self/ns/net")
  return { paths = paths, promises = promises, rlimits = rlimits,
    sockets = #Policies.loopback(merged) > 0, runner_pids = runner_pids or "",
    runner_net = runner_net or "" }
end

--- `hold` as the text `--hold` carries: a line each, "path <letters>
--- <path>", "promise <promise>", "limit <name> <value>", "runner
--- <namespace>" for each of the runner's, and "sockets" where it leaves
--- them to the start.
--- @param hold a hold (`of`)
--- @return the text, nil and why where a path holds a newline
--- @return why, where one does
function test_hold.encode(hold: test_hold.Hold): string?, string
  local lines: mut {string} = {}
  if hold.sockets then lines[#lines + 1] = "sockets" end
  for _, namespace in ipairs({ hold.runner_pids, hold.runner_net }) do
    if namespace ~= "" then
      local line = "runner " .. namespace
      lines[#lines + 1] = line
    end
  end
  for _, grant in ipairs(hold.paths) do
    if grant.path:find("\n", 1, true) then
      return nil, string.format("the grant %q holds a newline, which --hold cannot carry", grant.path)
    end
    local line = "path " .. grant.letters .. " " .. grant.path
    lines[#lines + 1] = line
  end
  for _, promise in ipairs(hold.promises) do
    local line = "promise " .. promise
    lines[#lines + 1] = line
  end
  for _, name in ipairs(rlimit_names) do
    local value = hold.rlimits[name]
    if value ~= nil then
      local line = "limit " .. name .. " " .. tostring(value)
      lines[#lines + 1] = line
    end
  end
  return table.concat(lines, "\n"), ""
end

--- The hold `text` holds, as `encode` writes it, or nil and why.
--- @param text what `--hold` carries
--- @return the hold, nil and why where a line is not one `encode` writes
--- @return why, where one is not
function test_hold.decode(text: string): test_hold.Hold?, string
  local paths: mut {test_hold.Path} = {}
  local promises: mut {string} = {}
  local rlimits: mut {string:integer} = {}
  local sockets = false
  local runner_pids, runner_net = "", ""
  local known: mut {string:boolean} = {}
  for _, name in ipairs(rlimit_names) do
    known[name] = true
  end
  for line in text:gmatch("[^\n]+") do
    local letters, path = line:match("^path ([rwxc]+) (/.*)$")
    local promise = line:match("^promise (%a+)$")
    local name, value = line:match("^limit (%a+) (%d+)$")
    local number = math.tointeger(tonumber(value or ""))
    local namespace = line:match("^runner (%a+:%[%d+%])$")
    if line == "sockets" then
      sockets = true
    elseif namespace ~= nil and namespace:sub(1, 4) == "pid:" then
      runner_pids = namespace
    elseif namespace ~= nil and namespace:sub(1, 4) == "net:" then
      runner_net = namespace
    elseif letters ~= nil and path ~= nil then
      paths[#paths + 1] = { path = path, letters = letters }
    elseif promise == "fork" or promise == "jit" or promise == "fattr" or promise == "setid" then
      promises[#promises + 1] = promise
    elseif name ~= nil and number ~= nil and known[name] == true then
      rlimits[name] = number
    else
      return nil, string.format("--hold: %q is no line of a hold", line)
    end
  end
  return { paths = paths, promises = promises, rlimits = rlimits, sockets = sockets,
    runner_pids = runner_pids, runner_net = runner_net }, ""
end

--- The paths beneath `within` that may still be run once `programs` may
--- not: every entry of every directory above one of them, down from each
--- path of `within`, but for the ones on the way to them, and those are
--- walked the same way, so each program alone is left out -- by where it
--- resolves, so a link to it, /proc/self/exe among them, is left out
--- too. A link on the way that leads above one of them is left out as
--- well. A directory above a program that cannot be listed gives nothing
--- beneath it: the safe way to be wrong.
local function runnable(programs: {string}, within: {string}): {string}
  local held: mut {string:boolean} = {}
  local above: mut {string:boolean} = {}
  for _, program in ipairs(programs) do
    local real, _ = sys.realpath(program)
    for _, path in ipairs({ program, real or program }) do
      held[path] = true
      local dir = path:match("^(.*)/[^/]*$")
      while dir ~= nil and dir ~= "" do
        above[dir] = true
        dir = dir:match("^(.*)/[^/]*$")
      end
    end
  end
  local allowed: mut {string} = {}
  local walk: function(dir: string)
  local function visit(path: string) -- checked: not_assigned
    local real, _ = sys.realpath(path)
    if held[path] == true or (real ~= nil and held[real] == true) then
      -- The program, or a link to it.
    elseif above[path] == true then
      walk(path)
    elseif real ~= nil and above[real] == true then
      -- A link to a directory above it.
    else
      allowed[#allowed + 1] = path
    end
  end
  walk = function(dir: string)
    local listed, _ = sys.readdir(if dir == "" then "/" else dir end)
    if listed == nil then return end
    local names: mut {string} = {}
    for name in pairs(listed) do
      names[#names + 1] = name
    end
    table.sort(names)
    for _, name in ipairs(names) do
      visit(dir .. "/" .. name)
    end
  end
  for _, path in ipairs(within) do
    visit(path)
  end
  return allowed
end

--- `paths` with `x` taken off `programs`: each grant that gives `x` loses
--- it, and what beneath it may still be run ([`runnable`]) is granted
--- again with the grant's letters.
--- @param paths a hold's paths
--- @param programs the files no longer to be run
--- @return the paths
function test_hold.without(paths: {test_hold.Path}, programs: {string}): {test_hold.Path}
  local out: mut {test_hold.Path} = {}
  local runs: mut {test_hold.Path} = {}
  for _, grant in ipairs(paths) do
    if grant.letters:find("x", 1, true) ~= nil then
      runs[#runs + 1] = grant
      local letters = grant.letters:gsub("x", "")
      if letters ~= "" then out[#out + 1] = { path = grant.path, letters = letters } end
    else
      out[#out + 1] = grant
    end
  end
  for _, grant in ipairs(runs) do
    for _, path in ipairs(runnable(programs, { grant.path })) do
      out[#out + 1] = { path = path, letters = grant.letters }
    end
  end
  return out
end

--- This very program's files, as [`confine.itself`] finds them but by
--- /proc/self/exe where it asks [`Proc.relaunch`], which keeps a
--- descriptor on the core open for the relaunches to come and so would
--- be one more the restriction does not account for: the program, the
--- core it runs on, and the stamp beside the core that says it was
--- verified, where there is one. `restrict` takes `x` off them and
--- refuses a grant left that would run one.
--- @return the files
function test_hold.own_files(): {string}
  local out: mut {string} = {}
  local program = confine.executable()
  if program ~= nil then out[#out + 1] = program end
  local core, _ = sys.readlink("/proc/self/exe")
  if core == nil or core == program then return out end
  out[#out + 1] = core
  local directory, name = core:match("^(.*)/(core%-[^/]*)$")
  if directory ~= nil and name ~= nil then
    local stamp = directory .. "/.verified-" .. name
    local there, _ = sys.lstat(stamp)
    if there ~= nil and there.kind == "file" then out[#out + 1] = stamp end
  end
  return out
end

--- The granted paths of `paths` that are the file `path` leads to: the
--- same device and inode, or, for a core, the same name, which holds the
--- hash of its bytes (a root caller's sealed start runs a copy of the
--- core made for every user, core/startup.c's /run/cosmic-sandbox-cores).
local function same_files(paths: {test_hold.Path}, path: string): {string}
  local out: mut {string} = {}
  local file, _ = sys.stat(path)
  local named, _ = sys.readlink(path)
  local core_name = (named or path):match("/(core%-[^/]+)$")
  for _, grant in ipairs(paths) do
    local there, _ = sys.stat(grant.path)
    if there ~= nil and there.kind == "file" and (file ~= nil and there.dev == file.dev and there.ino == file.ino or
        core_name ~= nil and grant.path:match("/(core%-[^/]+)$") == core_name) then
      out[#out + 1] = grant.path
    end
  end
  return out
end

--- `paths` with `r` at `core`, the core this process runs, where no grant
--- names it but one that reads is the same core at another path
--- ([`same_files`]): the bytes are granted already, and a test reads them
--- by the name [`Proc.executable`] gives. `paths` as given otherwise.
--- @param paths a hold's paths
--- @param core the path of the running core
--- @return the paths
function test_hold.with_copy(paths: {test_hold.Path}, core: string): {test_hold.Path}
  local same: mut {string:boolean} = {}
  for _, path in ipairs(same_files(paths, core)) do
    same[path] = true
  end
  if same[core] == true then return paths end
  for _, grant in ipairs(paths) do
    if same[grant.path] == true and grant.letters:find("r", 1, true) ~= nil then
      local out: mut {test_hold.Path} = { { path = core, letters = "r" } }
      for _, given in ipairs(paths) do
        out[#out + 1] = given
      end
      return out
    end
  end
  return paths
end

--- Why the start's hold is not one the restriction may leave sockets and
--- pids to, or "": this process is in a pid namespace other than the
--- runner's (/proc/self/ns/pid) and, where it leaves sockets, a network
--- namespace other than the runner's with no interface but loopback
--- (/proc/self/ns/net, /proc/self/net/dev).
local function start_unheld(hold: test_hold.Hold): string
  local function own(kind: string, runner: string): string
    if runner == "" then return "the hold names no " .. kind .. " namespace of the runner's" end
    local mine, why = sys.readlink("/proc/self/ns/" .. kind)
    if mine == nil then return "/proc/self/ns/" .. kind .. ": " .. why end
    if mine == runner then return "this process shares the runner's " .. kind .. " namespace" end
    return ""
  end
  local pids = own("pid", hold.runner_pids)
  if pids ~= "" or not hold.sockets then return pids end
  local net = own("net", hold.runner_net)
  if net ~= "" then return net end
  local dev, dev_why = Fs.read("/proc/self/net/dev")
  if dev == nil then return "/proc/self/net/dev: " .. tostring(dev_why) end
  for name in dev:gmatch("\n%s*([^%s:|]+):") do
    if name ~= "lo" then
      return "this process's network namespace has the interface " .. name .. " beside loopback"
    end
  end
  return ""
end

--- Holds this process, and all it starts, for good to the hold `text`
--- (`encode`), keeping open `fds` above 2. `x` is taken off this
--- program's files ([`own_files`]), which stay readable: a test that lays
--- out a program reads the running core's bytes. A grant at a path of
--- `dropped` is left out whatever its letters: those are the runner's own
--- reads, which only the start needed, and which the worker now reads
--- through descriptors it holds. The process must be one a policy
--- started, with a pid namespace of its own and, where the hold leaves
--- sockets to the start, a network namespace too.
--- @param text the hold, as `--hold` carries it
--- @param fds the descriptors above 2 it keeps
--- @param dropped the paths no longer granted
--- @return true, or false and why
--- @return why, where it fails
-- TODO: let internal/build/confine_tool_test.tl declare `nests` alone,
-- dropping the `tool` it declares only to start what it confines,
-- once a confined process is given only what its worker has, `confine`
-- narrowing its worker's inputs rather than adding to them: today
-- `itself` is given to the process it confines, and a worker without
-- the program fails the start EACCES.
-- TODO: hold a copy of the program as the program -- one a test copies
-- or links elsewhere and runs, or a core it loads some other way than
-- by exec -- once a ruleset can name a file by its contents: today a
-- test that copies the program into its own directory runs it
-- undeclared, as the program's files stay readable (`build --host`
-- reads the core's bytes).
function test_hold.restrict(text: string, fds: {integer}, dropped?: {string}): boolean, string
  local hold, why = test_hold.decode(text)
  if hold == nil then return false, why end
  local unheld = start_unheld(hold)
  if unheld ~= "" then
    return false, "the start does not hold what the restriction leaves to it: " .. unheld
  end
  local own: mut {string} = {}
  for _, path in ipairs(test_hold.own_files()) do
    own[#own + 1] = path
  end
  -- The core is also granted at the name it has on the host, which
  -- /proc/self/exe does not give where it names the bind or the copy the
  -- start ran: a granted file that is the core is one of this program's
  -- files too, as is the stamp beside it.
  for _, path in ipairs(same_files(hold.paths, "/proc/self/exe")) do
    own[#own + 1] = path
    local directory, name = path:match("^(.*)/(core%-[^/]*)$")
    if directory ~= nil and name ~= nil then
      local stamp = directory .. "/.verified-" .. name
      local there, _ = sys.lstat(stamp)
      if there ~= nil and there.kind == "file" then own[#own + 1] = stamp end
    end
  end
  -- A root caller's start runs a copy of the core (/run/cosmic-sandbox-cores),
  -- which the hold does not name; it reads as the core it copies does.
  local core, _ = sys.readlink("/proc/self/exe")
  local paths = if core == nil then hold.paths else test_hold.with_copy(hold.paths, core) end
  local gone: mut {string:boolean} = {}
  for _, path in ipairs(dropped or {}) do
    gone[path] = true
  end
  local grants: mut {process.Grant} = {}
  for _, grant in ipairs(test_hold.without(paths, own)) do
    -- A grant left that runs one of this program's files would let the
    -- test run the tool: refuse it rather than hold the worker short.
    if grant.letters:find("x", 1, true) ~= nil then
      for _, file in ipairs(own) do
        if Fs.within(file, grant.path) then
          return false, "the grant " .. grant.path .. " would still run " .. file
        end
      end
    end
    if gone[grant.path] ~= true then
      grants[#grants + 1] = { path = grant.path, access = grant.letters }
    end
  end
  local done, trouble = process.restrict_self({ grants = grants, promises = hold.promises,
    rlimits = hold.rlimits, sockets = hold.sockets, pids = true }, fds)
  if not done then return false, trouble end
  return true, ""
end

return test_hold
