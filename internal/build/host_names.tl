--- The pure half of [`internal.build.host_requires`] (which probes the host). Defines the host requirement names a
--- test may declare, how names are parsed and rejected, what a policy implies, and declaration validation (`check`).
--- Because it does not touch the host, the build analyzer can read a policy's `requires` without pulling in the
--- probing libraries.
---
--- A name is one of:
---
--- - `sandbox`: this host can run a worker under a policy;
--- - `landlock` or `landlock:N`: Landlock, of ABI version N or later;
--- - `seccomp`: this host can restrict a child with a seccomp filter (`spawn`'s `promises`) without the rest of the
---   sandbox that `sandbox` requires;
--- - `userns`: kernel settings allow creating a user namespace;
--- - `nest`: a sandboxed process can build a sandbox of its own: `userns` and, for root, the capabilities to map the
---   user its child runs as;
--- - `own_proc`: a sandbox gets its own procfs;
--- - `proc`: /proc is mounted;
--- - `portable`: this run is a portable artifact, not a native start;
--- - `relaunch`: this program can start itself again, which a native start cannot;
--- - `os:<name>`: the host operating system is `linux` or `darwin`. A module whose tests apply only on that OS
---   requires it instead of skipping each test on `sys.uname().sysname`. The policy records the requirement so its
---   tests are `na` on other platforms without starting a worker;
--- - `checked`: this core is the checked (sanitized) build, whose instruments refuse an allocation or fire a fault on
---   demand (core/testing.h);
--- - `all_cores`: this tool carries a core for every release target, not just the host's
---   (`bin/zig build boot -Dboot-cores=all`), needed by tests of the portable programs it builds;
--- - `pinned_zig`: the zig compiler used to check the core's C ([`internal.build.c`]'s `compiler`) can be started by
---   a test worker: the pinned zig in the zig cache, or a COSMIC_ZIG under it when workers are sandboxed. A seeded
---   boot uses a release core and installs no zig;
--- - `root`: a test worker runs as root (the run's user is root and workers run unsandboxed);
--- - `processors`: the run has more than one processor and can fork a copy of the process
---   ([`internal.build.compile_fanout`]);
--- - `cpu:<feature>[+<feature>...]`: the processor has every listed feature, as named by [`cosmic.sys`]'s
---   `cpu_features` (`avx512_vnni`, `xcr0_zmm`, `asimd`). No CI leg can guarantee a CPU feature because the hosts in
---   a leg differ, so a test module cannot require one (tree checks reject any name no leg promises). A C function
---   can require one ([`internal.build.c_functions`]'s `prerequisites`) so it is checked for entering its body when
---   the processor supports it;
--- - `unix_socket`: this host permits creation of a Unix stream socket;
--- - `loopback`: this host permits loopback sockets, both a TCP listener and a UDP socket bound to 127.0.0.1. A
---   module that declares loopback addresses ([`Test.policy`]'s `loopback`) implies this requirement automatically.
---   The runner derives it from the declared addresses ([`internal.build.test_key`]'s `ask_host`) because those
---   addresses already show the tests use loopback;
--- - `path:<absolute path>`: a file or directory on the host;
--- - `program:<name>`: a program found on PATH;
--- - `env:<NAME>`: the run's environment defines NAME, which the module passes to its workers (`env` of
---   [`Test.policy`]). A module that tests inputs prepared by another program (such as an internal/ci/ fixture whose
---   variables point to its inputs) requires each variable it reads, so its tests are `na` in other runs without
---   starting a worker.
---
--- `unprivileged` is not a name. It is the negation of `root`, which a test can state by skipping when `root` is
--- present.
---
--- A requirement's class says what its absence means. A `platform` requirement exists only on some platforms or runs
--- (Landlock, /proc and a user namespace are Linux features; a portable artifact is not a native start; an `env:`
--- variable exists only in a run that sets it). If the platform or run never has the requirement, the outcome is `na`
--- (a test with nothing to check there). If the platform could have it and this host refuses it, the outcome is
--- `skipped`. A `host` requirement (a path, a program, root) can be present or absent on any platform, so its absence
--- is always `skipped`.

local record host_names
  --- The table's names, sorted. `landlock` is also written `landlock:N`, while `env`, `os`, `path` and `program` are
  --- written only with an argument.
  mut names: mut {string}

  --- The operating systems `os:` accepts, mapped to the `sysname` that [`cosmic.sys`]'s `uname` returns for each.
  systems: {string:string}

  --- The environment variables the runner sets in each worker itself ([`internal.build.test_sandbox`]'s
  --- `environment`), regardless of the runner's own environment. An `env:` requirement for any of these variables
  --- says nothing about the run.
  runner_given: {string:boolean}

  --- The keys of `systems`, sorted.
  mut system_names: mut {string}

  --- Whether a requirement exists only on some platforms.
  enum Class
    "platform"
    "host"
  end

  --- The part of a declaration that `check` reads: the subset of the analyzer's `Declared` that says what the worker
  --- is given.
  record Inputs
    --- Whether the profile "system" is joined.
    system?: boolean
    --- The absolute paths granted as host files.
    host?: {string}
    --- The variables passed through, by name.
    env?: {string}
  end

  --- A parsed requirement name.
  record Spec
    --- The table entry's name without any argument, such as "landlock" or "path".
    base: string
    --- The text after the colon, or "" if there is no argument.
    argument: string
    --- The table entry's class.
    class: Class
  end

  --- A leg's promises as [`read_promises`] reads them.
  record Promises
    --- The names the table knows.
    names: {string}
    --- The names whose base the table does not know, left out.
    unknown: {string}
  end
end

--- A name's shape: its class, whether it takes an argument, and whether that argument is optional (as for
--- `landlock`).
local record Shape
  class: host_names.Class
  argument: boolean
  optional: boolean
end

local shapes: {string:Shape} = {
  unix_socket = { class = "host", argument = false, optional = false },
  loopback = { class = "host", argument = false, optional = false },
  sandbox = { class = "platform", argument = false, optional = false },
  landlock = { class = "platform", argument = true, optional = true },
  seccomp = { class = "platform", argument = false, optional = false },
  userns = { class = "platform", argument = false, optional = false },
  nest = { class = "platform", argument = false, optional = false },
  own_proc = { class = "platform", argument = false, optional = false },
  proc = { class = "platform", argument = false, optional = false },
  portable = { class = "platform", argument = false, optional = false },
  relaunch = { class = "platform", argument = false, optional = false },
  os = { class = "platform", argument = true, optional = false },
  checked = { class = "platform", argument = false, optional = false },
  all_cores = { class = "host", argument = false, optional = false },
  pinned_zig = { class = "host", argument = false, optional = false },
  root = { class = "host", argument = false, optional = false },
  processors = { class = "host", argument = false, optional = false },
  cpu = { class = "host", argument = true, optional = false },
  path = { class = "host", argument = true, optional = false },
  program = { class = "host", argument = true, optional = false },
  env = { class = "platform", argument = true, optional = false },
}

host_names.systems = { linux = "Linux", darwin = "Darwin" }
host_names.runner_given = { PATH = true, HOME = true, TMPDIR = true, TZ = true,
  COSMIC_AUTO_BOOT = true, COSMIC_BUILD_HOME = true }
host_names.system_names = {}
for name in pairs(host_names.systems) do
  host_names.system_names[#host_names.system_names + 1] = name
end
table.sort(host_names.system_names)

host_names.names = {}
for name in pairs(shapes) do
  host_names.names[#host_names.names + 1] = name
end
table.sort(host_names.names)

--- Parses `name`. Returns nil and the rule it breaks if:
---
--- - the name is not in the table;
--- - an argument is given when the name takes none, or omitted when it requires one;
--- - `landlock:N` has an N that is not a positive integer of at most four digits;
--- - `path:` is not an absolute path;
--- - `program:` names a path;
--- - `os:` is not one of `system_names`;
--- - `env:` is not a valid variable name (letters, digits and `_`, not starting with a digit);
--- - `cpu:` is not features of lower-case letters, digits and `_` joined by `+`.
function host_names.parse(name: string): host_names.Spec?, string
  local base, argument = name:match("^([^:]*):(.*)$")
  if base == nil then base, argument = name, nil end
  local entry = shapes[base]
  if entry == nil then
    return nil, string.format("unknown requirement %q: it is one of %s, with `landlock:N`, `env:<NAME>`, `os:<name>`, `path:<absolute path>`, `program:<name>` and `cpu:<feature>`",
      name, table.concat(host_names.names, ", "))
  end
  if argument == nil then
    if entry.argument and not entry.optional then
      return nil, string.format("%q needs an argument: `%s:<%s>`", name, base,
        if base == "path" then "absolute path" elseif base == "os" then table.concat(host_names.system_names, " or ") else "name" end)
    end
    return { base = base, argument = "", class = entry.class }, ""
  end
  if not entry.argument then
    return nil, string.format("%q: `%s` takes no argument", name, base)
  end
  if base == "landlock" then
    if not argument:match("^[1-9]%d?%d?%d?$") then
      return nil, string.format("%q: `landlock:N` takes the least ABI version as a positive integer of at most four digits, from 1", name)
    end
  elseif base == "path" then
    if argument:sub(1, 1) ~= "/" then
      return nil, string.format("%q: `path:` takes an absolute path, one that begins with \"/\"", name)
    end
    if argument:find("\0", 1, true) then
      return nil, string.format("%q: `path:` takes a path with no NUL byte", name)
    end
  elseif base == "os" then
    if host_names.systems[argument] == nil then
      return nil, string.format("%q: `os:` takes one of %s", name, table.concat(host_names.system_names, ", "))
    end
  elseif base == "env" then
    if not argument:match("^[A-Za-z_][A-Za-z0-9_]*$") then
      return nil, string.format("%q: `env:` takes a variable's name: letters, digits and \"_\", not starting with a digit", name)
    end
  elseif base == "cpu" then
    if argument:find("[^a-z0-9_+]") ~= nil or ("+" .. argument .. "+"):find("++", 1, true) ~= nil then
      return nil, string.format("%q: `cpu:` takes features as `cpu_features` names them, lower case, digits and \"_\", joined by \"+\"", name)
    end
  elseif base == "program" then
    if argument == "" or argument:find("/", 1, true) ~= nil or argument:find("\0", 1, true) ~= nil then
      return nil, string.format("%q: `program:` takes the name of a program the PATH finds, with no \"/\" (a file of a known place is `path:`)", name)
    end
  end
  return { base = base, argument = argument, class = entry.class }, ""
end

--- Returns the class of requirement `name`, or nil and an error message if `name` is refused.
function host_names.class(name: string): host_names.Class?, string
  local spec, why = host_names.parse(name)
  if spec == nil then return nil, why end
  return spec.class, ""
end

--- Parses the requirements a run's leg promises from `text`, the value of COSMIC_TEST_PROMISES: comma-separated names
--- (a `path:` containing a comma cannot be promised). An empty `text` promises nothing.
---
--- A name whose base matches the shape of table names (lower-case letters, digits and `_`) but is not in the table is
--- left out and returned separately. A leg may promise a name newer than the cosmic it starts, which no module in
--- that cosmic's tree can require. Any other name that [`parse`] refuses, or any name written twice, is refused.
---
--- Returns the known names and those left out, or nil and the rule a name breaks.
function host_names.read_promises(text: string): host_names.Promises?, string
  local out: mut {string} = {}
  local unknown: mut {string} = {}
  if text == "" then return { names = out, unknown = unknown }, "" end
  local seen: mut {string:boolean} = {}
  for name in (text .. ","):gmatch("([^,]*),") do
    if seen[name] == true then return nil, string.format("%q is promised twice", name) end
    seen[name] = true
    local base = name:match("^([a-z][a-z0-9_]*)") or ""
    local rest = name:sub(#base + 1)
    if base ~= "" and shapes[base] == nil and (rest == "" or rest:sub(1, 1) == ":") then
      unknown[#unknown + 1] = name
    else
      local spec, why = host_names.parse(name)
      if spec == nil then return nil, why end
      out[#out + 1] = name
    end
  end
  return { names = out, unknown = unknown }, ""
end

--- Returns the minimum Landlock ABI version that a `landlock` or `landlock:N` requirement asks for.
local function landlock_version(argument: string): integer
  return math.tointeger(tonumber(argument)) or 1
end

--- Returns true if a leg with `promises` (from [`read_promises`]) promises `name`, a requirement as a module writes
--- it. A match is either the same name or, for Landlock, a version at least as high as the one asked for.
function host_names.promised(promises: {string}, name: string): boolean
  local asked, _ = host_names.parse(name)
  for _, given in ipairs(promises) do
    if given == name then return true end
    local spec, _ = host_names.parse(given)
    if asked ~= nil and spec ~= nil and asked.base == "landlock" and spec.base == "landlock" and
        landlock_version(spec.argument) >= landlock_version(asked.argument) then
      return true
    end
  end
  return false
end

-- Requirements are written explicitly, never inferred from the rest of a policy except `loopback`: a grant says what
-- a test may do, not what it cannot do without. Many modules that grant the call "nest" or hold the profile "proc"
-- have tests that run on hosts providing neither (macOS among them). Because a requirement binds the whole module,
-- inferring one would keep those tests from running there. Put a test that alone needs a requirement in its own
-- module.

--- Returns true if `path` is /proc or beneath it, which a grant may name as a directory.
local function in_proc(path: string): boolean
  return path == "/proc" or path:sub(1, 6) == "/proc/"
end

--- Returns true if a host grant `granted` lets the worker see `path`: either the same path, or a path beneath a /proc
--- grant (the only directory a grant names).
local function grants(granted: string, path: string): boolean
  return granted == path or (in_proc(granted) and path:sub(1, #granted + 1) == granted .. "/")
end

--- Checks that `declared` (the names in a policy's `requires`) follows the rules for `inputs` (the rest of the
--- policy). Returns true if valid, or false and the rule broken if:
---
--- - a name is not in the table (`parse`);
--- - a name is written twice;
--- - a `path:` has no `host` grant for the same path (the worker sees what its module grants, not what the runner
---   found);
--- - a `program:` does not have both the profile "system" and the variable PATH in `env` (the worker runs what its
---   own search list finds);
--- - an `env:` names a variable that `env` does not pass (the worker would not see it);
--- - an `env:` names a variable the runner gives every worker itself (`runner_given`), which no run lacks.
function host_names.check(declared: {string}, inputs: host_names.Inputs): boolean, string
  local seen: mut {string:boolean} = {}
  for _, name in ipairs(declared) do
    local spec, why = host_names.parse(name)
    if spec == nil then return false, "requires: " .. why end
    if seen[name] == true then
      return false, string.format("requires: %q is written twice", name)
    end
    seen[name] = true
    if spec.base == "path" then
      local granted = false
      for _, path in ipairs(inputs.host or {}) do
        if grants(path, spec.argument) then granted = true end
      end
      if not granted then
        local grant = string.format("grants = { { path = %q, letters = \"r\" } }", spec.argument)
        if spec.argument == "/proc" or spec.argument:sub(1, 6) == "/proc/" then
          grant = "profiles = { \"proc\" }"
        end
        return false, string.format("requires: %q needs a host grant of the path, which is what the " ..
            "worker sees of it: %s", name, grant)
      end
    elseif spec.base == "program" then
      local path_named = false
      for _, variable in ipairs(inputs.env or {}) do
        if variable == "PATH" then path_named = true end
      end
      if not (inputs.system == true and path_named) then
        return false, string.format("requires: %q needs the profile \"system\" and env = { \"PATH\" }, " ..
            "so the worker can find and run what the runner found", name)
      end
    elseif spec.base == "env" then
      if host_names.runner_given[spec.argument] == true then
        return false, string.format("requires: %q names a variable the runner gives every worker " ..
            "itself, so no run is without it", name)
      end
      local passed = false
      for _, variable in ipairs(inputs.env or {}) do
        if variable == spec.argument then passed = true end
      end
      if not passed then
        return false, string.format("requires: %q needs env = { %q }, so the worker sees the variable " ..
            "the runner found", name, spec.argument)
      end
    end
  end
  return true, ""
end

return host_names
