--- macOS policy enforcement's profile: a [`Sandbox.Policy`] as
--- default-deny SBPL and a separate table of path parameters. Compiling
--- does not restrict a process, nor read the host: [`Seatbelt.resolve`]
--- reads the paths and their kinds, and the caller applies the profile and
--- its rlimits: [`Child.start`] before exec, through a process of this
--- program that executes the child's program last, and
--- [`Sandbox.restrict`] to the running process.
--- @public

local Failure = require("cosmic.failure")
local process = require("internal.cosmic.process")
local rules = require("cosmic.sandbox.policy")
local sys = require("cosmic.sys")

local record Seatbelt
  --- A grant's resolved host path. The caller obtains both fields from
  --- the filesystem, never from an untrusted program's classification.
  record Path
    --- An absolute, canonical path obtained from the host filesystem.
    path: string
    --- Whether the resolved object is a directory: only one receives a
    --- recursive subpath rule; every other kind receives a literal rule.
    directory: boolean
  end

  --- Host facts supplied to the pure compiler. `paths` is keyed by the
  --- policy's grant paths, before normalization. Missing system-profile
  --- paths do not exist on this host; every explicit grant needs an entry.
  record Options
    --- Each requested path's resolved host path and directory kind.
    paths: {string:Path}
    --- The name of the core a start of this program runs (past the
    --- launcher, which unpacks a core into a cache no profile grants), in
    --- `paths` like an explicit grant: granted `rx`. Required with the
    --- policy's `database`.
    core?: string
    --- The name of the database that core runs on (`core --database <path>`),
    --- in `paths` like an explicit grant: granted `r`, and no more, since
    --- the core opens it read-only and immutable, which takes no lock, no
    --- `-wal` and no `-shm`. Required with the policy's `database`, which it
    --- names (resolved).
    database?: string
    --- The resolved path of the pty slave that is the child's controlling
    --- terminal, or nil for none. With it the profile grants the slave and
    --- `/dev/tty`, and `/dev` to list, which no other profile does.
    terminal?: string
    --- The port the network relay that serves the policy's `connect`
    --- listens at on the host's loopback ([`Child.start`]), which the
    --- profile lets the program connect to over TCP and nothing else of the
    --- network: Seatbelt names a host only as `localhost` or `*`, so the rule
    --- is `localhost:PORT`, which holds 127.0.0.1 and ::1 alike (the relay
    --- holds the port on both) and lets it bind and listen nowhere. Required with `connect`; a policy without
    --- `connect` is refused one.
    mut relay_port?: integer
    --- The port of the host's loopback the network relay accepts at, for
    --- the relay's own profile; nil for any other. The relay may connect to
    --- any address and port (Seatbelt cannot name one by number, so the
    --- relay's own checks of the grants decide where it connects),
    --- accept at that port of the loopback and bind
    --- nothing (its starter binds its listeners and hands them over),
    --- reach no Mach service (it asks the name servers its starter read,
    --- not the system's DNS configuration), and run no program but `core`: the rest of what it is granted
    --- `x` it may map as a library and not run. Only the start of the relay
    --- sets it.
    mut serves_relay?: integer
    --- Whether the core applies the profile itself at boot (a cosmic
    --- child, past the start): `core` is then granted `r`, not `rx`, since
    --- the core runs already, and so the program cannot run its core, or
    --- this program, again unless a grant of the policy gives it `x`.
    mut booted?: boolean
  end

  --- Text to pass to sandbox_init_with_parameters, values kept outside
  --- the text, and limits the caller must apply separately.
  record Profile
    --- SBPL containing generated parameter names and no path values.
    text: string
    --- Path values, and patterns of many, passed separately to the
    --- Seatbelt API.
    parameters: {string:string}
    --- rlimit names and values to apply before exec or restriction.
    rlimits: {string:integer}
    --- The name of the parameter of the policy's `tmp` directory, `rwc`,
    --- which the caller sets, to the directory's real path, once it has made
    --- it and before it applies the profile; nil without `tmp`. Not in
    --- `parameters`.
    tmp?: string
  end
end

--- The parameter a policy's `tmp` directory is granted through: the start
--- makes the directory, so its path is known only after the profile.
local TMP_PARAMETER <const> = "TMP"

local refuse <const> = Failure.refuser("seatbelt")

--- The directory holding the absolute `path`, or nil for "/".
local function parent_of(path: string): string?
  if path == "/" then return nil end
  local parent = path:match("^(.*)/[^/]*$") or ""
  return if parent == "" then "/" else parent end
end

--- An absolute, normalized path, not SBPL text. Quotes, parentheses and
--- newlines are safe in parameters; a NUL cannot cross the C API.
local function absolute(path: string): boolean
  if path:sub(1, 1) ~= "/" or path:find("\0", 1, true) ~= nil then return false end
  if path ~= "/" and (path:sub(-1) == "/" or path:find("//", 1, true) ~= nil) then return false end
  for part in path:gmatch("[^/]+") do
    if part == "." or part == ".." then return false end
  end
  return true
end

--- Unsupported policy fields are refused, rather than being silently
--- lost in a profile. Environment and credentials are a child's setup,
--- not Seatbelt operations; their handling remains the caller's.
local function unsupported(policy: rules.Policy): string
  local setup = policy.setup or {}
  if #(policy.isolate or {}) > 0 then return "isolate needs namespaces, which macOS has none of" end
  if #rules.loopback(policy) > 0 then return "loopback needs a network namespace of its own" end
  -- A promise the profile has no rule for would be dropped from it, not
  -- held: each is named here or refused. `setid` needs no rule: Seatbelt
  -- has no operation that tells a mode's setuid or setgid bit apart, so
  -- `fattr`'s file-write-mode allows them already.
  for _, promise in ipairs(rules.calls(policy)) do
    if promise ~= "fork" and promise ~= "jit" and promise ~= "fattr" and promise ~= "setid" then
      return "calls " .. tostring(promise) .. " cannot be held by Seatbelt"
    end
  end
  for _, grant in ipairs(rules.paths(policy)) do
    if grant.from ~= nil then return "grant from needs isolate file" end
  end
  local limits = policy.limits
  if limits ~= nil and limits.processes ~= nil then
    return "limits.processes needs a user namespace of its own"
  end
  for name in pairs(setup.set_env_digests or {}) do
    local set_env = setup.set_env
    if set_env == nil or set_env[name] == nil then
      return "set_env_digests holds a digest, not a value to set"
    end
  end
  return ""
end

--- The write operations [`allow`] names, each by itself: a cap denies
--- each by name, since a rule naming an operation was seen to win over a
--- later one of a wildcard that covers it (on macOS 27, `(deny file-write* P)`
--- after `(allow file-write-data P)` let P be written).
local WRITES <const> = "file-write-data file-write-create file-write-unlink " ..
  "file-write-mode file-write-owner file-write-times file-write-flags file-write-xattr"

--- Appends to `text` the rules `letters` give at `at`, an SBPL path filter;
--- `fattr` adds the attribute writes a `w` or `c` then allows, and `map_only`
--- makes an `x` a library's mapping alone, never a program's run.
local function allow(text: mut {string}, fattr: boolean, letters: string, at: string, map_only?: boolean)
  -- A file read may be mapped executable, as Landlock, which holds no
  -- mapping, lets it be on Linux: so a library is loaded from a grant of
  -- `r`, and only `x` runs a program.
  if letters:find("r", 1, true) then
    text[#text + 1] = "(allow file-read* file-map-executable " .. at .. ")"
  end
  if letters:find("w", 1, true) then
    text[#text + 1] = "(allow file-write-data " .. at .. ")"
  end
  if letters:find("x", 1, true) then
    text[#text + 1] = (if map_only == true then "(allow file-map-executable " else "(allow process-exec file-map-executable " end) ..
      at .. ")"
  end
  if letters:find("c", 1, true) then
    text[#text + 1] = "(allow file-write-create file-write-unlink " .. at .. ")"
  end
  if letters:find("u", 1, true) then
    text[#text + 1] = "(allow network-outbound " .. at .. ")"
  end
  if fattr and (letters:find("w", 1, true) or letters:find("c", 1, true)) ~= nil then
    text[#text + 1] = "(allow file-write-mode file-write-owner file-write-times " ..
      "file-write-flags file-write-xattr " .. at .. ")"
  end
end

--- Appends to `text` a deny that holds the path of parameter `name` where it
--- is: `subpath` matches the directory itself and not only what is in it, so
--- without this a grant of `c` lets the directory be removed, moved or
--- replaced. A rename is a file-write-unlink of its source and a
--- file-write-create of its target. Each is named, since an allow that names
--- an operation beats a deny that does not.
local function pin(text: mut {string}, name: string)
  text[#text + 1] = '(deny file-write-unlink file-write-create (literal (param "' .. name .. '")))'
end

--- How many files must share their letters before [`patterns`] names them
--- together: below it a rule each costs a few milliseconds in all.
local PATTERN_LEAST <const> = 32

--- How many bytes of paths one pattern of [`patterns`] stops growing at:
--- the system's compiler takes longer than in proportion to its length.
local PATTERN_BYTES <const> = 4096

--- The numbers of every System V IPC call (sys/syscall.h), which are
--- the same in every version of macOS so far: semsys, msgsys, shmsys, semctl, semget, semop; msgctl,
--- msgget, msgsnd, msgrcv; shmat, shmctl, shmdt, shmget; msgsnd_nocancel and
--- msgrcv_nocancel. By number, since a name one macOS does not know would fail
--- every start there.
local SYSV_CALLS <const> = "251 252 253 254 255 256 258 259 260 261 262 263 264 265 418 419"

--- `files`, absolute paths, as anchored regular expressions that match them
--- and nothing else, each of many files: the system compiles a profile in
--- time that grows with the square of its filters (on a macos-15 runner,
--- 2026-12-23, 40 s for 4000 literals of a parameter each, 0.3 s for the
--- same files in patterns of 100). Every path must be [`plain`].
local function patterns(files: {string}): {string}
  local out: mut {string} = {}
  local names: mut {string} = {}
  local bytes = 0
  local function close()
    if #names > 0 then out[#out + 1] = "^(" .. table.concat(names, "|") .. ")$" end
    names, bytes = {}, 0
  end
  for _, path in ipairs(files) do
    local name = path:gsub("[.+]", "\\%0")
    if bytes + #name > PATTERN_BYTES then close() end
    names[#names + 1] = name
    bytes = bytes + #name + 1
  end
  close()
  return out
end

--- Whether `path` holds only bytes a regular expression takes as they are,
--- and "." and "+", which [`patterns`] escapes. Any other path keeps a
--- literal rule, so thousands of those still start slowly.
local function plain(path: string): boolean
  return path:find("[^A-Za-z0-9/_.+@~ -]") == nil
end

--- Produces a default-deny profile without reading the host. `options`
--- carries canonical host paths and directory kinds obtained by the
--- enforcement caller. A file uses `literal`, a directory `subpath`, and
--- files past a few of the same letters one anchored `regex` for many.
--- Every path value is a parameter, including profile and socket paths;
--- none is interpolated into SBPL. The "system" profile is macOS's even
--- when compiling on another host. A start of this program names
--- `options.core` (`rx`, or `r` where `options.booted`), and with the policy's `database` that core and
--- `options.database` (`r`) are the program alone, which the policy's own `database` must be. A policy's `tmp` is granted `rwc` through
--- the parameter [`Seatbelt.Profile`]'s `tmp` names, which the caller sets.
--- A policy's `connect` is reached through the network relay alone, at
--- [`Seatbelt.Options.relay_port`] of the host's loopback.
--- Nil and a Failure for an invalid policy, missing path or unsupported field,
--- or for more parameters than a start takes (`SEATBELT_PARAMETER_MAX`).
---
--- The returned rlimits must be applied separately. This is preparation
--- only: on macOS [`Child.start`] applies the profile and the limits in a
--- process of this program that executes the child's program last (a
--- cosmic child's core applies its profile itself at boot), and
--- [`Sandbox.restrict`] in the process that calls it.
function Seatbelt.compile(policy: rules.Policy, options?: Seatbelt.Options): (Seatbelt.Profile) | (nil, Failure)
  local setup = policy.setup or {}
  local verdict = rules.check(policy)
  if not verdict.ok then return nil, Failure.new(verdict.why) end
  local trouble = unsupported(policy)
  if trouble ~= "" then return refuse(trouble) end
  local relay_port = options and options.relay_port
  if #rules.connects(policy) > 0 then
    if relay_port == nil or math.type(relay_port) ~= "integer" or relay_port < 1 or relay_port > 65535 then
      return refuse("connect needs the port of the network relay that serves it")
    end
  elseif relay_port ~= nil then
    return refuse("a relay's port is given to a policy with no connect")
  end
  local grants: mut {rules.Grant} = {}
  local directories: mut {string:boolean} = {}
  local paths = options and options.paths or {}
  local function add(path: string, letters: string): string
    local held = paths[path]
    if held == nil then
      return "grant " .. string.format("%q", path) .. " has no resolved host path"
    end
    if not absolute(held.path) or type(held.directory) ~= "boolean" then
      return "grant " .. string.format("%q", path) .. " needs an absolute canonical host path and its kind"
    end
    local previous = directories[held.path]
    if previous ~= nil and previous ~= held.directory then
      return "one host path has two directory kinds"
    end
    directories[held.path] = held.directory
    -- `c` is of the names in a directory, so on a file it gives nothing, as
    -- on Linux: a rule for it would let the program put a link at the file's
    -- name, which the next start of the policy would resolve and grant.
    local given = if held.directory then letters else (letters:gsub("c", "")) end
    if given ~= "" then grants[#grants + 1] = { path = held.path, letters = given } end
    return ""
  end
  for _, name in ipairs(rules.profiles(policy)) do
    if name == "system" or name == "programs" then
      for _, entry in ipairs(assert(rules.profile_paths(name, "darwin"))) do
        local at = assert(entry[1], "a system path entry names its path")
        local letters = assert(entry[2], "a system path entry names its letters")
        if paths[at] ~= nil then
          trouble = add(at, letters)
          if trouble ~= "" then return refuse(trouble) end
        end
      end
    end
  end
  local database = setup.database
  local options_core = options and options.core
  local options_database = options and options.database
  -- A policy's own `database` is the file its core runs on, which a start
  -- of this program names itself, so the two must be one file.
  if database ~= nil then
    if options == nil or options_core == nil or options_database == nil then
      return refuse("database needs the core to run and the database it runs on")
    end
    local named, held = options.paths[database.path], options.paths[options_database]
    if named == nil or held == nil or named.path ~= held.path then
      return refuse("database " .. string.format("%q", database.path) ..
          " is not the database the core is run on, " .. string.format("%q", options_database))
    end
  end
  if options_core ~= nil then
    trouble = add(options_core, if options ~= nil and options.booted == true then "r" else "rx" end)
    if trouble ~= "" then return refuse(trouble) end
  end
  if options_database ~= nil then
    trouble = add(options_database, "r")
    if trouble ~= "" then return refuse(trouble) end
  end
  for _, grant in ipairs(rules.paths(policy)) do
    trouble = add(grant.path, grant.letters)
    if trouble ~= "" then return refuse(trouble) end
  end
  for _, cap in ipairs(rules.caps(policy)) do
    local held = paths[cap.at_most]
    if held == nil or not absolute(held.path) or type(held.directory) ~= "boolean" then
      return refuse("cap " .. string.format("%q", cap.at_most) .. " has no resolved host path")
    end
    directories[held.path] = held.directory
    grants[#grants + 1] = { at_most = held.path, letters = cap.letters }
  end
  for _, promise in ipairs(rules.calls(policy)) do
    grants[#grants + 1] = { calls = promise }
  end
  for _, name in ipairs(rules.env(policy)) do
    grants[#grants + 1] = { env = name }
  end
  local merged, failure = rules.merge({ grants = grants,
    limits = policy.limits, setup = { set_env = setup.set_env, set_env_digests = setup.set_env_digests, user = setup.user, group = setup.group } })
  if merged == nil then return nil, failure end
  local fattr = false
  -- What every program needs to start, whatever it is granted. Contents
  -- and writes stay denied; only these are allowed:
  --   file-read-metadata: stat of any path. dyld and libc stat each
  --     component of every path they open, from the root down, so a
  --     grant's own path is not enough to reach it. It shows that a path
  --     exists and its size, mode and times, never what it holds.
  --   file-read-data of the root alone: dyld reads "/" itself as a
  --     directory as it starts, and an abort follows a refusal. It lists
  --     the root's entries, and nothing below it.
  --   sysctl-read, but none whose name starts with kern.proc: the
  --     kernel's facts (hw.*, kern.osversion, ...) libSystem reads as it
  --     starts. kern.proc* holds kern.procargs2 (the arguments and
  --     environment of a process), kern.proc.pid and kern.proc.all (every
  --     process and its command). On macOS 15 and 26 runners (2026-12-12)
  --     the deny by prefix refused, by number, kern.procargs2 and
  --     kern.proc.pid of any other process and kern.proc.all, and left a
  --     program its own two by pid. A deny of sysctl* or of process-info*
  --     did not reach them, and a deny of sysctl-read alone refused only
  --     kern.proc.all. An earlier probe (2026-12-08) found a deny by the
  --     prefix "kern." did not refuse kern.procargs2: the behavior test in
  --     cosmic/sandbox_restrict_seatbelt_test.tl holds this one.
  --   process-info*: denied but for the process itself. `(deny default)`
  --     does not refuse process-info, and a deny with `(target others)`
  --     does not reach a process of the same group (Seatbelt's `pgrp`):
  --     without the deny a held program lists every pid
  --     (proc_listallpids) and reads each same-user process's executable
  --     path, working directory and task info (proc_pidpath,
  --     proc_pidinfo). listpids names no target, so a held program lists
  --     no process, its own children included (`children` fails).
  --   syscall-unix: denied for System V IPC, as Linux's filter does without
  --     `nest`. `(deny default)` and `(deny ipc-sysv*)` refuse to use an object,
  --     but not to make one. On macOS 15 (2026-12-23) a held program made
  --     shared memory, semaphores and message queues, which stay when it
  --     ends, and took all 32 segments of shared memory the host has.
  local text: mut {string} = { "(version 1)", "(deny default)",
    "(allow file-read-metadata)", '(allow file-read-data (literal (param "ROOT")))',
    "(allow sysctl-read)", '(deny sysctl-read (sysctl-name-prefix "kern.proc"))',
    "(allow signal (target self))", "(deny process-info*)", "(allow process-info* (target self))",
    "(deny syscall-unix (syscall-number " .. SYSV_CALLS .. "))" }
  for _, promise in ipairs(rules.calls(merged)) do
    if promise == "fork" then text[#text + 1] = "(allow process-fork)" end
    if promise == "jit" then text[#text + 1] = "(allow dynamic-code-generation)" end
    if promise == "fattr" then fattr = true end
  end
  local parameters: mut {string:string} = { ROOT = "/" }
  local mark = setup.mark
  if mark ~= nil then
    -- The one Mach right a profile gives, and by a whole name: what finds
    -- the processes it holds ([`Sandbox.end_marked`]).
    parameters["MARK"] = mark
    text[#text + 1] = '(allow mach-lookup (global-name (param "MARK")))'
  end
  local serves = options and options.serves_relay
  -- The relay runs its core alone, which the start executes under the profile.
  local runs: string?
  if serves ~= nil and options_core ~= nil then
    local core_held = paths[options_core]
    -- mutation: redundant: `add` above refused a core the options name no path for
    if core_held == nil then
      return refuse("core " .. string.format("%q", options_core) .. " has no resolved path")
    end
    runs = core_held.path
  end
  -- The files a pattern may name, by letters. A `u` names a socket, few in
  -- any policy, and the relay's rules tell its core apart by its path.
  local alike: mut {string:mut {string}} = {}
  local letters_met: mut {string} = {}
  for _, grant in ipairs(rules.paths(merged)) do
    if serves == nil and directories[grant.path] == false and not grant.letters:find("u", 1, true) and plain(grant.path) then
      local held: mut {string} = alike[grant.letters] or {}
      if #held == 0 then
        alike[grant.letters] = held
        letters_met[#letters_met + 1] = grant.letters
      end
      held[#held + 1] = grant.path
    end
  end
  -- The files held by a pattern, and how many more there are than patterns.
  local matched: mut {string:boolean} = {}
  local folded, pattern_count = 0, 0
  for _, letters in ipairs(letters_met) do
    local files = alike[letters]
    if files ~= nil and #files >= PATTERN_LEAST then
      for _, path in ipairs(files) do
        matched[path] = true
      end
      local made = patterns(files)
      for _, pattern in ipairs(made) do
        pattern_count = pattern_count + 1
        local name = "FILES_" .. tostring(pattern_count)
        parameters[name] = pattern
        allow(text, fattr, letters, '(regex (param "' .. name .. '"))')
      end
      folded = folded + #files - #made
    end
  end
  local named = 0
  for _, grant in ipairs(rules.paths(merged)) do
    if matched[grant.path] == true then continue end
    named = named + 1
    local name = "PATH_" .. tostring(named)
    parameters[name] = grant.path
    allow(text, fattr, grant.letters, '(' .. (if directories[grant.path] == true then "subpath" else "literal" end) ..
        ' (param "' .. name .. '"))', serves ~= nil and grant.path ~= runs)
    -- One beneath another grant of `c` too, as a mount point of Linux's
    -- `isolate` file is held: a caller that resolves its grants' links
    -- itself hides from [`Seatbelt.resolve`] one left at the name.
    if grant.letters:find("c", 1, true) ~= nil then pin(text, name) end
  end
  local tmp: string?
  if setup.tmp == true then
    tmp = TMP_PARAMETER
    allow(text, fattr, "rwc", '(subpath (param "' .. tmp .. '"))')
    pin(text, tmp)
  end
  local terminal = options and options.terminal
  if terminal ~= nil then
    if not absolute(terminal) then return refuse("terminal needs an absolute canonical path") end
    -- Data and ioctl alone: file-write* would let a child without `fattr`
    -- chmod its slave for other users to read, or unlink /dev/tty as root.
    -- tcgetsid and tcgetpgrp succeed on the slave only where granted by its
    -- path, /dev/tty opens only where granted as that literal, and ttyname
    -- and tty list /dev.
    parameters.TTY = terminal -- checked: map_field
    text[#text + 1] = '(allow file-read-data file-write-data file-ioctl (literal (param "TTY")))'
    text[#text + 1] = '(allow file-read-data file-write-data file-ioctl (literal "/dev/tty"))'
    text[#text + 1] = '(allow file-read-data (literal "/dev"))'
  end
  -- A cap is a deny after every allow, which the last rule to match makes
  -- the verdict: what a grant above gives, a cap takes back beneath it.
  -- The terminal's rules come before it too; the relay's name no path.
  -- A rule that names an operation wins over a wildcard (WRITES), so the
  -- deny names each write [`allow`] gives; file-write* after it holds any
  -- other. A hard link from a capped path or into it is refused (checked
  -- with sandbox-exec), so no alias of a capped inode is written through.
  for i, cap in ipairs(rules.caps(merged)) do
    local name = "CAP_" .. tostring(i)
    parameters[name] = cap.at_most
    local at = '(' .. (if directories[cap.at_most] == true then "subpath" else "literal" end) .. ' (param "' .. name .. '"))'
    text[#text + 1] = "(deny " .. WRITES .. " " .. at .. ")"
    text[#text + 1] = "(deny file-write* " .. at .. ")"
    -- A cap leaves no `u`: no unix socket beneath it is connected to.
    text[#text + 1] = "(deny network-outbound " .. at .. ")"
    if not cap.letters:find("x", 1, true) then
      text[#text + 1] = "(deny process-exec " .. at .. ")"
    end
  end
  -- A cap holds a path by its name. A grant of `c` above it lets a
  -- program move a directory on the way aside, write the capped file at
  -- its new name and move it back, or make a new directory where it was:
  -- so no directory between a cap and a grant of `c` above it is removed
  -- or renamed, nor one made at its name.
  local pinned: mut {string:boolean} = {}
  local pins = 0
  for _, cap in ipairs(rules.caps(merged)) do
    local at = parent_of(cap.at_most)
    while at ~= nil and pinned[at] == nil do
      pinned[at] = true
      local created_in = false
      for _, grant in ipairs(rules.paths(merged)) do
        if grant.path ~= at and rules.within(at, grant.path) and grant.letters:find("c", 1, true) ~= nil then
          created_in = true
        end
      end
      if not created_in then break end
      pins = pins + 1
      local name = "CAP_DIR_" .. tostring(pins)
      parameters[name] = at
      pin(text, name)
      at = parent_of(at)
    end
  end
  if relay_port ~= nil then
    -- `localhost` is ::1 at the port as well: the start holds the port
    -- there too ([`internal.cosmic.relay_start`]'s `loopback_listeners`).
    table.insert(text, '(allow network-outbound (remote tcp "localhost:' .. tostring(relay_port) .. '"))')
  end
  if serves ~= nil then
    if math.type(serves) ~= "integer" or serves < 1 or serves > 65535 then
      return refuse("serves_relay needs the port the relay accepts at")
    end
    -- What the relay connects to is any host its grants open, which a
    -- profile cannot name; and it accepts at its own port of the
    -- loopback. It asks the name servers its starter read, so it needs
    -- no configd service for them.
    text[#text + 1] = '(allow network-outbound (remote ip "*:*"))'
    table.insert(text, '(allow network-inbound (local tcp "localhost:' .. tostring(serves) .. '"))')
  end
  -- Child.start passes `tmp` as one more parameter once it makes the
  -- directory, so it counts against the same limit, as each file of a
  -- pattern does.
  local count = folded + (if tmp ~= nil then 1 else 0 end)
  for _, _ in pairs(parameters) do
    count = count + 1
  end
  if count > process.SEATBELT_PARAMETER_MAX then
    return refuse("grants: the paths the profile holds, " .. tostring(count) .. ", are past the most it takes, " ..
        tostring(process.SEATBELT_PARAMETER_MAX) .. "; grant a directory above them instead")
  end
  return { text = table.concat(text, "\n") .. "\n", parameters = parameters, rlimits = rules.rlimits(merged.limits),
    tmp = tmp }
end

--- Why a program of `merged` cannot start as the policy says where nothing
--- changes its credentials, as on macOS (Seatbelt holds a program but
--- changes no user or group): "" where it can, run as the caller, whose
--- effective `user` and `group` are given. The policy's `user` and `group`
--- must be those or left out, and the caller must not be root, whose program
--- a policy says is never root. Names only what differs.
function Seatbelt.credentials_unmet(merged: rules.Policy, user: integer, group: integer): string
  local setup = merged.setup or {}
  if user == 0 then
    return "this process is root, and a program of a policy never runs as root, which " ..
      "Seatbelt cannot change the user to: start as another user"
  end
  local differs: mut {string} = {}
  local merged_user = setup.user
  if merged_user ~= nil and merged_user ~= user then
    differs[#differs + 1] = "user " .. tostring(merged_user)
  end
  local merged_group = setup.group
  if merged_group ~= nil and merged_group ~= group then
    differs[#differs + 1] = "group " .. tostring(merged_group)
  end
  if #differs == 0 then return "" end
  return table.concat(differs, ", ") .. ": Seatbelt runs a program as this process's own user and " ..
    "group, " .. tostring(user) .. " and " .. tostring(group) .. ", and cannot change them: name those or none"
end

--- The grants `policy` gives on macOS before the host is read: its own
--- and, for the "system" and "programs" profiles, [`Seatbelt.compile`]'s
--- list of macOS's paths (not Linux's, which [`Sandbox.union`] gives),
--- each whether or not this host has it. For a check of which paths a policy reaches.
function Seatbelt.grants(policy: rules.Policy): {rules.Path}
  local out: mut {rules.Path} = {}
  for _, name in ipairs(rules.profiles(policy)) do
    if name == "system" or name == "programs" then
      for _, entry in ipairs(assert(rules.profile_paths(name, "darwin"))) do
        local path = assert(entry[1], "a system path entry names its path")
        local letters = assert(entry[2], "a system path entry names its letters")
        out[#out + 1] = { path = path, letters = letters }
      end
    end
  end
  for _, grant in ipairs(rules.paths(policy)) do
    out[#out + 1] = grant
  end
  return out
end

--- A grant's real path, and whether it gives `w` or `c`.
local record Root
  real: string
  writes: boolean
end

--- Whether the link at `step`, in the directory `dir`, is the system's:
--- root's, in a directory root owns that no one else may write, as
--- core/sandbox_rules.c's [`system_link`] has it on Linux.
local function system_link(step: string, dir: string): boolean
  local link, _ = sys.lstat(step)
  local parent, _ = sys.stat(dir)
  return link ~= nil and parent ~= nil and link.uid == 0 and parent.uid == 0 and parent.mode & 18 == 0
end

--- Walks `at`, an absolute path, a part at a time: "" and the real path it
--- reaches (nil where a part is not there, which the caller's realpath
--- refuses), or why it is refused. A link in a directory beneath one of
--- `roots` (each grant's real path) must not lead out of the outermost
--- grant that gives `w` or `c` above it, since a program a sandbox held
--- there may have planted it; beneath a grant that only reads, a link may
--- lead out of it only where it is the system's. A link beneath no grant
--- is the policy's own name, and followed. As Linux's
--- core/sandbox_rules.c's `cosmic_grant_open` walks a grant. The profile
--- names the real path the walk reached, so a link swapped after it names
--- nothing the profile grants; what a program that holds `w` there does
--- with its own directory after the start is its own.
local function planted_link(at: string, roots: {Root}): (string, string?)
  local here = "/"
  for part in at:gmatch("[^/]+") do
    if part == "." then
      -- Nothing to walk.
    elseif part == ".." then
      local up, trouble = sys.realpath(here .. "/..")
      if up == nil then
        return "the parent of " .. string.format("%q", here) .. ": " .. trouble, nil
      end
      here = up
    else
      local step = if here == "/" then "/" .. part else here .. "/" .. part end
      local stat, _ = sys.lstat(step)
      if stat == nil then return "", nil end
      if stat.kind == "link" then
        local real, _ = sys.realpath(step)
        -- A link nowhere (a loop, a target not there) is the caller's to refuse.
        if real == nil then return "", nil end
        -- The directory as the grants' real paths spell it (APFS folds case).
        local real_dir, _ = sys.realpath(here)
        local dir = real_dir or here
        local writer, granted: string, string = "", ""
        for _, root in ipairs(roots) do
          if rules.within(dir, root.real) then
            if root.writes and (writer == "" or #root.real < #writer) then writer = root.real end
            if granted == "" or #root.real < #granted then granted = root.real end
          end
        end
        local named = string.format("%q", step)
        if writer ~= "" and not rules.within(real, writer) then
          return "reached through the link " .. named .. ", which leads out of a grant that gives w or c (" ..
            string.format("%q", writer) .. "): a program a sandbox held there may have put it there; grant the " ..
            "real path", nil
        end
        if writer == "" and granted ~= "" and not rules.within(real, granted) and not system_link(step, here) then
          return "reached through the link " .. named .. ", which leads out of the grant " ..
            string.format("%q", granted) .. " and is not the system's (root's, in a directory only root " ..
            "writes): a program a sandbox held may have put it there; grant the real path", nil
        end
        here = real
      else
        here = step
      end
    end
  end
  -- The real path in the spelling the disk has, which may differ from the
  -- walk's in case alone: a link swapped in since the walk differs more.
  local real, _ = sys.realpath(here)
  if real == nil then return "", nil end
  if real:lower() ~= here:lower() then
    return string.format("%q", at) .. " changed while it was walked: a link was put on its way", nil
  end
  return "", real
end

--- What [`Seatbelt.compile`] needs of the host for `policy`: each grant's
--- real path and kind, keyed as the policy gives the path, and, for the
--- "system" and "programs" profiles, each path of them this host has. A
--- relative grant is from `base`, where given. `core` and `database` are the file a start of
--- this program runs and the one it runs on, resolved like a grant.
--- `terminal` is the pty slave's path, resolved through links for
--- [`Seatbelt.Options.terminal`]. Nil and a Failure where a grant's path is not there.
function Seatbelt.resolve(policy: rules.Policy, base?: string, core?: string, database?: string,
                          terminal?: string): (Seatbelt.Options) | (nil, Failure)
  local setup = policy.setup or {}
  local paths: mut {string:Seatbelt.Path} = {}
  -- `at` from `base`, or from the working directory, as an absolute path.
  local here, _ = sys.realpath(base or ".")
  local function from_base(at: string): string
    if at:sub(1, 1) == "/" then return at end
    if base ~= nil and base:sub(1, 1) == "/" then return base .. "/" .. at end
    return (here or ".") .. "/" .. at
  end
  -- Each grant's real path, beneath which a link may lead out of it.
  local roots: mut {Root} = {}
  for _, grant in ipairs(rules.paths(policy)) do
    local real, _ = sys.realpath(from_base(grant.path))
    if real ~= nil then
      local root: Root = { real = real, writes = grant.letters:find("[wc]") ~= nil }
      roots[#roots + 1] = root
    end
  end
  -- "" where `at` was resolved, or why not: walked past the grants'
  -- links where `walk` is true.
  local function look(name: string, at: string, walk?: boolean): string
    local walked: string? = nil
    if walk == true then
      local planted, reached = planted_link(from_base(at), roots)
      if planted ~= "" then return planted end
      walked = reached
    end
    local real = walked
    if real == nil then
      local resolved, trouble = sys.realpath(at)
      if resolved == nil then return trouble end
      real = resolved
    end
    local found, why = sys.stat(real)
    if found == nil then return why end
    paths[name] = { path = real, directory = found.kind == "dir" }
    return ""
  end
  for _, name in ipairs(rules.profiles(policy)) do
    if name == "system" or name == "programs" then
      -- A path this host lacks is one its system has none of.
      for _, entry in ipairs(assert(rules.profile_paths(name, "darwin"))) do
        local named = assert(entry[1], "a system path entry names its path")
        local _ = look(named, named)
      end
    end
  end
  for _, grant in ipairs(rules.paths(policy)) do
    local trouble = look(grant.path, from_base(grant.path), true)
    if trouble ~= "" then
      return refuse("grant " .. string.format("%q", grant.path) .. ": " .. trouble)
    end
  end
  -- A cap holds what its path reaches: the deny names that real path.
  for _, cap in ipairs(rules.caps(policy)) do
    local trouble = look(cap.at_most, from_base(cap.at_most), true)
    if trouble ~= "" then
      return refuse("cap " .. string.format("%q", cap.at_most) .. ": " .. trouble .. "; a cap names what is there")
    end
  end
  local policy_database = setup.database
  for _, name in ipairs({ core or "", database or "", policy_database and policy_database.path or "" }) do
    if name ~= "" then
      local trouble = look(name, name, true)
      if trouble ~= "" then return refuse(string.format("%q", name) .. ": " .. trouble) end
    end
  end
  local real_terminal: string?
  if terminal ~= nil then
    local real, trouble = sys.realpath(terminal)
    if real == nil then
      return refuse("terminal " .. string.format("%q", terminal) .. ": " .. trouble)
    end
    real_terminal = real
  end
  return { paths = paths, core = core, database = database,
    terminal = real_terminal }
end

return Seatbelt
