--- A sandboxed `cosmic test` worker whose module does not declare `tool` restricts itself before any part of its test
--- loads. Using the restriction from [`Sandbox.restrict`] (core/process.h's `restrict_self`), the worker holds itself
--- to the paths, promises and limits of the policy it was started under ([`internal.build.test_policy`]), with `x`
--- removed from this program (which stays readable) and no grant at the store, which its start placed under no
--- directory the hold grants ([`test_sandbox.held_store`]). The tool's own modules that this program would run are
--- not an input of the test's key, so the test may not run it.
---
--- The runner builds the hold from the worker's policy (`of`) and passes it to the worker as text (`--hold`,
--- [`internal.build.test_worker`]). The worker removes `x` from its own program and restricts itself (`restrict`).
--- The start's hold stays: its filter, namespaces and root still hold the worker. After checking that the worker is
--- in both namespaces, the restriction leaves to the start's hold what only they can tell apart: sockets (held by its
--- own network namespace) and calls that name another process by pid (held by its own pid namespace).
---
--- The worker calls the raw binding, not [`Sandbox.restrict`]: the harness reaches the host through raw bindings and
--- the few library modules that internal/build/harness_epoch.tl's `library` lists, and cosmic.sandbox would bring the
--- relay's and Seatbelt's modules with it.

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
    --- The limits, keyed by the names restriction accepts (`core`, `nofile`, `fsize`, `cpu`).
    rlimits: {string:integer}
    --- Whether the restriction leaves sockets to the start's hold. This is true when the start gave the worker inet
    --- sockets and its own network namespace to hold them (a `loopback` grant). Otherwise, both the start's filter
    --- and the restriction's filter refuse every socket.
    sockets: boolean
    --- The runner's own pid and network namespaces, as /proc/self/ns names them. The worker's namespaces must differ
    --- from these; a start that did not give the worker its own namespaces would leave the restriction nothing to
    --- defer to.
    runner_pids: string
    runner_net: string
  end
end

--- The limit names that restriction accepts, in the order they appear in a hold's text.
local rlimit_names <const>: {string} = { "core", "nofile", "fsize", "cpu" }

--- Returns the hold for a worker started under `policy`. The hold includes the policy's paths under the names the
--- worker sees, the sandbox's own /proc (granted by the start under `isolate` "file"), the policy's promises except
--- `nest` (a worker that promises `nest` is not held this way: [`internal.build.test_key`]'s `hold_of`), and its
--- limits, including no core dump. What only a start can hold (`isolate`, `loopback`, `setup`) is already held by the
--- start. Returns nil and an error message if the policy does not merge.
function test_hold.of(policy: Sandbox.Policy): test_hold.Hold?, string
  -- Required here: only the runner, never a worker, writes a hold.
  local Policies = require("cosmic.sandbox")
  local merged, why = Policies.union(policy)
  if merged == nil then return nil, tostring(why) end
  return test_hold.of_merged(merged), ""
end

--- Returns the hold for a policy already merged by [`Sandbox.union`], as in [`test_hold.of`]. If `own_tmp` is given,
--- it is the scratch directory the worker creates in the sandbox's own /tmp, and the hold grants only `own_tmp` in
--- place of /tmp. The start grants all of /tmp only so the worker can create `own_tmp`, and /tmp also holds other
--- files the start bound there (including the sealed database its core runs on), which the worker reads only through
--- descriptors.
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

--- Encodes `hold` as the text `--hold` carries: one line each for "path <letters>
--- <path>", "promise <promise>", "limit <name> <value>", "runner
--- <namespace>" for each of the runner's, and "sockets" where it leaves
--- them to the start. Returns the text, or nil and an error message if a path contains a newline.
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

--- Decodes `text` (as `encode` writes it for `--hold`) and returns the hold. Returns nil and an error message if
--- decoding fails.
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
      return nil, string.format("--hold: %q is not a valid hold line", line)
    end
  end
  return { paths = paths, promises = promises, rlimits = rlimits, sockets = sockets,
    runner_pids = runner_pids, runner_net = runner_net }, ""
end

--- Returns the paths under `within` that may still be run once `programs` may not. Starting from each path in
--- `within`, it walks every directory above a program in `programs` and includes all entries except those on the path
--- to a program, which are walked the same way so only each program is left out. Programs are matched by their
--- resolved paths, so a link to a program (including /proc/self/exe) is left out too, as is a link on the way that
--- leads above a program. A directory above a program that cannot be listed gives nothing under it, which is the safe
--- way to be wrong.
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
  local function visit(path: string)
    local real, _ = sys.realpath(path)
    if held[path] == true or (real ~= nil and held[real] == true) then
      -- The program, or a link to it.
    elseif above[path] == true then
      local listed, _ = sys.readdir(if path == "" then "/" else path end)
      local names: mut {string} = {}
      for name in pairs(listed or {}) do
        names[#names + 1] = name
      end
      table.sort(names)
      for _, name in ipairs(names) do
        visit(path .. "/" .. name)
      end
    elseif real ~= nil and above[real] == true then
      -- A link to a directory above it.
    else
      allowed[#allowed + 1] = path
    end
  end
  for _, path in ipairs(within) do
    visit(path)
  end
  return allowed
end

--- Returns `paths` with `x` removed from `programs`. Each grant that includes `x` loses it, and the paths under it
--- that may still be run ([`runnable`]) are granted again with that grant's letters.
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

--- Returns this program's files: the program, the core it runs on, and the stamp beside the core that says it was
--- verified (if there is one). This matches [`confine.itself`], except it reads /proc/self/exe instead of calling
--- [`Proc.relaunch`], because [`Proc.relaunch`] keeps a descriptor on the core open for future relaunches and would
--- leave an extra descriptor that the restriction does not account for. `restrict` removes `x` from these files and
--- refuses any remaining grant that would run one.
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

--- Returns the granted paths in `paths` that refer to the same file as `path`. Two paths match if they have the same
--- device and inode, or, for a core, the same filename, which holds the hash of its bytes (a root caller's sealed
--- start runs a copy of the core made for every user, core/startup.c's /run/cosmic-sandbox-cores).
local function same_files(paths: {test_hold.Path}, path: string): {string}
  local out: mut {string} = {}
  local file, _ = sys.stat(path)
  local named, _ = sys.readlink(path)
  local core_name = (named or path):match("/(core%-[^/]+)$")
  for _, grant in ipairs(paths) do
    local there, _ = sys.stat(grant.path)
    if there ~= nil and there.kind == "file" and ((file ~= nil and there.dev == file.dev and there.ino == file.ino) or
        (core_name ~= nil and grant.path:match("/(core%-[^/]+)$") == core_name)) then
      out[#out + 1] = grant.path
    end
  end
  return out
end

--- Returns `paths` with an `r` grant added for `core` (the core this process runs) if no grant names `core` but a
--- read grant names the same core at another path ([`same_files`]). The bytes are already granted, and a test reads
--- them through the name [`Proc.executable`] gives. Returns `paths` unchanged otherwise.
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

--- Returns the reason why the restriction cannot leave sockets and pids to the start's hold, or "" if it can. The
--- check requires this process to be in a different pid namespace from the runner (/proc/self/ns/pid) and, when
--- `hold` leaves sockets to the start, in a different network namespace from the runner with no interface except
--- loopback (/proc/self/ns/net, /proc/self/net/dev).
local function start_unheld(hold: test_hold.Hold): string
  local function own(kind: string, runner: string): string
    if runner == "" then
      return "the hold does not name a " .. kind .. " namespace for the runner"
    end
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

--- Restricts this process and all processes it starts permanently to the hold in `text` (as `encode` writes it for
--- `--hold`), keeping `fds` above 2 open. `x` is removed from this program's files ([`own_files`]), which stay
--- readable because a test that lays out a program reads the running core's bytes. Any grant for a path in `dropped`
--- is omitted regardless of its letters; these are the runner's own reads that only the start needed and that the
--- worker now reads through descriptors it holds. The process must have been started under a policy, with its own pid
--- namespace and, if the hold leaves sockets to the start, its own network namespace too. Returns true on success, or
--- false and an error message on failure.
-- TODO: hold a copy of the program as the program (one a test copies or links elsewhere and runs, or a core it loads
-- without exec) once a ruleset can name a file by its contents. Today a test that copies the program into its own
-- directory runs it undeclared, because the program's files stay readable (`build --host` reads the core's bytes).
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
  -- The core is also granted under its host name, which /proc/self/exe does not give when it points to the bind or
  -- copy the start ran. Any granted file that is the core is one of this program's files too, along with the stamp
  -- beside it.
  for _, path in ipairs(same_files(hold.paths, "/proc/self/exe")) do
    own[#own + 1] = path
    local directory, name = path:match("^(.*)/(core%-[^/]*)$")
    if directory ~= nil and name ~= nil then
      local stamp = directory .. "/.verified-" .. name
      local there, _ = sys.lstat(stamp)
      if there ~= nil and there.kind == "file" then own[#own + 1] = stamp end
    end
  end
  -- A root caller's start runs a copy of the core (/run/cosmic-sandbox-cores) that the hold does not name; it gets
  -- read access if the core it copies has read access.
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
