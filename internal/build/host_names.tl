--- The names a test may require of its host, how a name is read and
--- refused, what a policy implies of them, and the rules a declaration
--- breaks (`check`): the pure half of [`internal.build.host_requires`], which probes
--- them. It reaches nothing of the host, so the build's analyzer reads a
--- policy's `requires` through it without the probes' libraries.
---
--- A name is one of:
---
--- - `sandbox`: this host can run a worker under a policy;
--- - `landlock` or `landlock:N`: Landlock, of ABI version N or later;
--- - `seccomp`: this host can hold a child to a seccomp filter
---   (`spawn`'s `promises`) with no more of the sandbox, which `sandbox`
---   asks for whole;
--- - `userns`: the kernel's settings allow a user namespace;
--- - `nest`: a sandboxed process may build a sandbox of its own: `userns`
---   and, for a root, the capabilities to map the user its child runs as;
--- - `own_proc`: a sandbox gets a procfs of its own;
--- - `proc`: /proc is mounted;
--- - `portable`: this run is a portable artifact, not a native start;
--- - `relaunch`: this program can start itself again, which a native
---   start cannot;
--- - `os:<name>`: the host's operating system is `linux` or `darwin`. A
---   module whose tests mean nothing elsewhere requires it, rather than
---   skipping each test on `sys.uname().sysname`: the policy then says it,
---   so its tests are `na` on another platform with no worker started;
--- - `checked`: this core is the checked (sanitized) build, whose instruments
---   refuse an allocation or fire a fault on demand (core/testing.h);
--- - `all_cores`: this tool carries a core for every release target, not the
---   host's alone (`bin/zig build boot -Dboot-cores=all`), which a test of
---   the portable programs it makes needs;
--- - `pinned_zig`: the zig a check of the core's C starts ([`internal.build.c`]'s
---   `compiler`) is one a test's worker can start: the pinned zig
---   installed in the zig cache, or a COSMIC_ZIG under it, where workers
---   are sandboxed. A seeded boot takes a release core and installs none;
--- - `root`: a test's worker is root: the run's user is, and its workers run
---   unsandboxed;
--- - `processors`: the run has more than one processor, where a copy of
---   the process may be forked ([`internal.build.compile_fanout`]);
--- - `cpu:<feature>[+<feature>...]`: the processor has every feature named,
---   each as [`cosmic.sys`]'s `cpu_features` lists it (`avx512_vnni`,
---   `xcr0_zmm`, `asimd`). No CI leg can promise one, since the hosts a
---   leg runs on differ, so a test module does not require it (the tree
---   checks refuse a name no leg promises); a C function does ([`internal.build.c_functions`]'s `prerequisites`), to be held to
---   entering its body where the processor has it;
--- - `unix_socket`: this host permits creation of a Unix stream socket;
--- - `loopback`: this host permits loopback sockets, a TCP listener and
---   a UDP socket bound to 127.0.0.1. A module that declares loopback
---   addresses ([`Test.policy`]'s `loopback`) requires it without writing
---   it: the runner derives the name from the declared addresses
---   ([`internal.build.test_key`]'s `ask_host`), since the addresses already say
---   the tests reach loopback;
--- - `path:<absolute path>`: a file or directory of the host;
--- - `program:<name>`: a program the PATH finds;
--- - `env:<NAME>`: the run's environment holds the variable NAME, which
---   the module passes to its workers (`env` of [`Test.policy`]). A
---   module that tests what a run of another program prepares for it (a
---   fixture of ci/, whose variables say where its inputs are) requires
---   each variable it reads, so its tests are `na` in a run that is not
---   that one, with no worker started.
---
--- `unprivileged` is no name: it is `root`'s negation, which a test can
--- state by skipping where `root` is present.
---
--- Its class says what an absence means. A `platform` requirement is one
--- only some platforms, or some runs, have (Landlock, /proc and a user
--- namespace are Linux's; a portable artifact is no native start's; an
--- `env:` variable is the run's that sets it): where the platform or the
--- run never has it the outcome is `na`, a test that has nothing to
--- check there; where the platform could and this host refuses it,
--- `skipped`. A `host` requirement (a path, a program, root) is any
--- platform's to have or lack, so its absence is always `skipped`.

local record host_names
  --- The table's names, sorted: `landlock` is also written `landlock:N`,
  --- and `env`, `os`, `path` and `program` only with an argument.
  mut names: mut {string}

  --- The operating systems `os:` accepts, each with the `sysname` [`cosmic.sys`]'s `uname` returns for it.
  systems: {string:string}

  --- The variables the runner sets in each worker's environment itself
  --- ([`internal.build.test_sandbox`]'s `environment`), whatever its own holds:
  --- an `env:` of one says nothing of the run.
  runner_given: {string:boolean}

  --- The keys of `systems`, sorted.
  mut system_names: mut {string}

  --- Whether a requirement is one only some platforms have.
  enum Class
    "platform"
    "host"
  end

  --- What of a declaration `check` reads: the analyzer's `Declared`
  --- as far as it says what the worker is given.
  record Inputs
    --- Whether the profile "system" is joined.
    system?: boolean
    --- The absolute paths granted as host files.
    host?: {string}
    --- The variables passed through, by name.
    env?: {string}
  end

  --- A name taken apart.
  record Spec
    --- Its table entry's name, without an argument: "landlock", "path".
    base: string
    --- What follows the colon, "" where none.
    argument: string
    --- Its table entry's class.
    class: Class
  end

  --- A leg's promises as [`read_promises`] reads them.
  record Promises
    --- The names the table knows.
    names: {string}
    --- The names of a base it does not know, left out.
    unknown: {string}
  end
end

--- A name's shape: its class, and whether it takes an argument, which may
--- be left out for `landlock`.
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

--- Takes `name` apart, or nil and the rule it breaks: a name the table does
--- not have, an argument where it takes none (or none where it needs one),
--- a `landlock:N` whose N is not a positive integer of at most four digits,
--- a `path:` that is not absolute, a `program:` that names a path, an `os:`
--- that is not one of `system_names`, an `env:` whose name is not a
--- variable's (letters, digits and `_`, not first a digit), a `cpu:` that
--- is not features of lower case, digits and `_` joined by `+`.
--- @param name a requirement as written
--- @return its table name and argument, or nil and why it is refused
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
      return nil, string.format("%q: `env:` takes a variable's name: letters, digits and \"_\", not first a digit", name)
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

--- The class of a requirement, or nil where `name` is refused.
--- @param name a requirement as written
--- @return its class, or nil and why it is refused
function host_names.class(name: string): host_names.Class?, string
  local spec, why = host_names.parse(name)
  if spec == nil then return nil, why end
  return spec.class, ""
end

--- The requirements a run's leg promises, as the variable
--- COSMIC_TEST_PROMISES writes them: names separated by commas (a `path:`
--- with a comma in it cannot be promised). An empty text promises
--- nothing. A name whose base is shaped as the table's are (lower case,
--- digits and `_`) but is not one of them is left out and returned apart:
--- a leg may promise a name newer than the cosmic it starts, which no
--- module of that cosmic's tree can require. Any other name [`parse`]
--- refuses, and one written twice, is refused.
--- @param text the variable's value
--- @return the names the table knows and those left out, or nil and the rule one breaks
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

--- The least Landlock ABI version a `landlock` or `landlock:N` asks for.
local function landlock_version(argument: string): integer
  return math.tointeger(tonumber(argument)) or 1
end

--- Whether a leg that promises `promises` promises `name`: the same name,
--- or, of Landlock, a version at least as high as the one asked for.
--- @param promises the names a leg promises ([`read_promises`])
--- @param name a requirement as a module writes it
--- @return whether the leg promises it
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

-- A requirement is written, never inferred from the rest of a policy but for
-- `loopback`: a grant says what a test may do, not what it cannot do without.
-- Many modules that grant the call "nest", or hold the profile "proc", have
-- tests that run where the host gives neither (macOS among them), and a
-- requirement binds the whole module, so one inferred would keep them from
-- running there. A test that alone needs a name goes in a module of its own.

--- Whether `path` is /proc or beneath it, which a grant may name as a
--- directory.
local function in_proc(path: string): boolean
  return path == "/proc" or path:sub(1, 6) == "/proc/"
end

--- Whether a host grant `granted` lets the worker see `path`: the same
--- path, or one beneath a /proc grant (the one directory a grant names).
local function grants(granted: string, path: string): boolean
  return granted == path or (in_proc(granted) and path:sub(1, #granted + 1) == granted .. "/")
end

--- Whether the requirements a policy asks of its host break a rule, and
--- the rule it breaks: a name is one the table does not have (`parse`),
--- is written twice, a `path:` has no `host` grant of the same path (the worker sees
--- what its module grants, not what the runner found), or a `program:` has
--- not the profile "system" and the variable PATH in `env` (the worker runs
--- what its own search list finds), or an `env:` names a variable `env`
--- does not pass (the worker would not see it) or one the runner gives
--- every worker itself (`runner_given`), which no run lacks.
--- @param declared the names a policy's `requires` holds
--- @param inputs the rest of the policy
--- @return true, or false and why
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
