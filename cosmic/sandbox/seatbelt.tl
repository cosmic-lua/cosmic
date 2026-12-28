--- Compiles a [`Sandbox.Policy`] into a macOS Seatbelt profile: default-deny SBPL and a separate table of path
--- parameters.
---
--- Compiling neither restricts a process nor reads the host. [`Seatbelt.resolve`] reads the paths and their kinds.
--- The caller applies the profile and its rlimits: [`Child.start`] applies them before exec (through a process of
--- this program that executes the child's program last), and [`Sandbox.restrict`] applies them to the running
--- process.
--- @tree

local Failure = require("cosmic.failure")
local PlantedLink = require("internal.cosmic.planted_link")
local process = require("internal.cosmic.process")
local rules = require("cosmic.sandbox.policy")
local sys = require("cosmic.sys")

local record Seatbelt
  --- A grant's resolved host path. The caller obtains both fields from
  --- the filesystem, never from an untrusted program's classification.
  record Path
    --- An absolute, canonical path obtained from the host filesystem.
    path: string
    --- Whether the resolved object is a directory. Only a directory receives a recursive subpath rule. Every other
    --- kind receives a literal rule.
    directory: boolean
  end

  --- Host facts supplied to the pure compiler. `paths` is keyed by the
  --- policy's grant paths, before normalization. Missing system-profile
  --- paths do not exist on this host; every explicit grant needs an entry.
  record Options
    --- Each requested path's resolved host path and directory kind.
    paths: {string:Path}
    --- The name of the core that this program runs, past the launcher (which unpacks a core into a cache no profile
    --- grants). Must appear in `paths` like an explicit grant, and is granted `rx`. Required with the policy's
    --- `database`.
    core?: string
    --- The resolved name of the database that core runs on (`core --database <path>`). Must appear in `paths` like an
    --- explicit grant, and is granted only `r`: the core opens it read-only and immutable, which needs no lock,
    --- `-wal` or `-shm`. Required with the policy's `database`.
    database?: string
    --- The resolved path of the pty slave that is the child's controlling
    --- terminal, or nil for none. With it the profile grants the slave and
    --- `/dev/tty`, and `/dev` to list, which no other profile does.
    terminal?: string
    --- The loopback port where the network relay for the policy's `connect` listens ([`Child.start`]). The profile
    --- allows TCP connections only to this port and denies all other network access, including bind and listen.
    --- Seatbelt names a host only as `localhost` or `*`, so the rule is `localhost:PORT`, which covers both 127.0.0.1
    --- and ::1 (the relay holds the port on both). Required with `connect`, and refused without it.
    mut relay_port?: integer
    --- The loopback port where the network relay accepts connections, for the relay's own profile (nil for any
    --- other). Only the relay starter sets it. Under this profile, the relay:
    ---
    --- - May connect to any address and port (Seatbelt cannot name an address by number, so the relay checks the
    ---   grants itself).
    --- - May accept on this loopback port, but cannot bind (its starter binds the listeners and hands them over).
    --- - Reaches no Mach service (it queries the name servers its starter read, not the system DNS configuration).
    --- - Runs no program other than `core` (other paths granted `x` can be mapped as libraries, not executed).
    mut serves_relay?: integer
    --- Whether the core applies the profile itself at boot (a cosmic child, past the start). When true, `core` is
    --- granted `r` instead of `rx` because it is already running. The program then cannot run its core or this
    --- program again unless a policy grant gives it `x`.
    mut booted?: boolean
  end

  --- Text to pass to sandbox_init_with_parameters, values kept outside
  --- the text, and limits the caller must apply separately.
  record Profile
    --- SBPL containing generated parameter names and no path values.
    text: string
    --- Path values and multi-path patterns, passed separately to the Seatbelt API.
    parameters: {string:string}
    --- rlimit names and values to apply before exec or restriction.
    rlimits: {string:integer}
    --- The parameter name for the policy's `tmp` directory (`rwc`), or nil when the policy has no `tmp`. The caller
    --- creates the directory and sets this parameter to its real path before applying the profile. Not in
    --- `parameters`.
    tmp?: string
  end
end

--- The parameter for a policy's `tmp` directory. The directory is created at start, after the profile is compiled, so
--- its path is not known here.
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

--- Refuses unsupported policy fields rather than silently dropping them. Environment and credentials are child setup,
--- not Seatbelt operations, so the caller handles them.
local function unsupported(policy: rules.Policy): string
  local setup = policy.setup or {}
  if #(policy.isolate or {}) > 0 then return "isolate needs namespaces, which macOS has none of" end
  if #rules.loopback(policy) > 0 then return "loopback needs a network namespace of its own" end
  -- Each promise is listed here or refused so none is silently dropped. `setid` needs no rule because Seatbelt has no
  -- operation that separates a mode's setuid or setgid bit, so `fattr`'s file-write-mode already allows them.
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
  if limits ~= nil and limits.tmp_bytes ~= nil then
    return "limits.tmp_bytes needs a /tmp of the sandbox's own"
  end
  if limits ~= nil and limits.memory_bytes ~= nil then
    return "limits.memory_bytes needs a cgroup"
  end
  if limits ~= nil and limits.cpu_percent ~= nil then return "limits.cpu_percent needs a cgroup" end
  for name in pairs(setup.set_env_digests or {}) do
    local set_env = setup.set_env
    if set_env == nil or set_env[name] == nil then
      return "set_env_digests holds a digest, not a value to set"
    end
  end
  return ""
end

--- The write operations [`allow`] grants, listed individually. A cap denies each by name because an explicit
--- operation rule beats a later wildcard rule (on macOS 27, `(deny file-write* P)` after `(allow file-write-data P)`
--- still allowed writes to P).
local WRITES <const> = "file-write-data file-write-create file-write-unlink " ..
  "file-write-mode file-write-owner file-write-times file-write-flags file-write-xattr"

--- Appends to `text` the rules for `letters` at the SBPL path filter `at`. When `fattr` is true, `w` or `c` also
--- allows attribute writes. When `map_only` is true, `x` allows mapping a library but not executing a program.
local function allow(text: mut {string}, fattr: boolean, letters: string, at: string, map_only?: boolean)
  -- A readable file may be mapped executable, matching Landlock on Linux (which does not restrict mapping). A grant
  -- of `r` loads a library, and only `x` runs a program.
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

--- Appends to `text` a deny rule that pins the path of parameter `name` in place. Because `subpath` matches the
--- directory itself and not only its contents, a grant of `c` would otherwise let the directory be removed, moved or
--- replaced. A rename performs file-write-unlink on its source and file-write-create on its target. Both operations
--- are named explicitly because a named allow beats a wildcard deny.
local function pin(text: mut {string}, name: string)
  text[#text + 1] = '(deny file-write-unlink file-write-create (literal (param "' .. name .. '")))'
end

--- Minimum number of files sharing the same letters before [`patterns`] combines them. Below this threshold,
--- individual rules cost only a few milliseconds total.
local PATTERN_LEAST <const> = 32

--- Maximum path bytes in one pattern from [`patterns`]. The system's compiler takes more than linear time in the
--- pattern's length.
local PATTERN_BYTES <const> = 4096

--- Syscall numbers for all System V IPC calls (from sys/syscall.h), stable across macOS versions: semsys, msgsys,
--- shmsys, semctl, semget, semop, msgctl, msgget, msgsnd, msgrcv, shmat, shmctl, shmdt, shmget, msgsnd_nocancel and
--- msgrcv_nocancel. Numbers are used instead of names because an unknown syscall name would fail every start on that
--- macOS version.
local SYSV_CALLS <const> = "251 252 253 254 255 256 258 259 260 261 262 263 264 265 418 419"

--- Returns anchored regular expressions that match only the absolute paths in `files`, grouping many files per
--- pattern. Profile compilation time grows with the square of the number of filters (on a macos-15 runner,
--- 2026-12-23: 40 s for 4000 literal parameters, 0.3 s for the same files in patterns of 100). Every path must be
--- [`plain`].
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

--- Returns whether `path` contains only literal regular expression bytes plus "." and "+", which [`patterns`]
--- escapes. Any other path keeps a literal rule, so thousands of such paths still start slowly.
local function plain(path: string): boolean
  return path:find("[^A-Za-z0-9/_.+@~ -]") == nil
end

--- Compiles a default-deny profile without reading the host. `opts` carries canonical host paths and directory kinds
--- obtained by the enforcement caller. Files use `literal`, directories use `subpath`, and large groups of files with
--- the same letters share anchored `regex` rules. Every path value is passed as a parameter, including profile and
--- socket paths; none is interpolated into SBPL. The "system" profile uses macOS paths even when compiling on another
--- host.
---
--- Starting this program grants `opts.core` (`rx`, or `r` when `opts.booted` is true). When the policy has
--- `database`, `opts.core` and `opts.database` (`r`) are the program itself, and the policy's `database` must be that
--- same file. A policy's `tmp` directory is granted `rwc` through the parameter named by [`Seatbelt.Profile`]'s `tmp`
--- field, which the caller sets. A policy's `connect` uses only the network relay at [`Seatbelt.Options.relay_port`]
--- on the host's loopback. Returns nil and a Failure for an invalid policy, a missing path, an unsupported field, or
--- more parameters than `SEATBELT_PARAMETER_MAX`.
---
--- Apply the returned rlimits separately. This function only prepares the profile. On macOS, [`Child.start`] applies
--- the profile and limits in a process of this program that then executes the child (a cosmic child's core applies
--- its own profile at boot), and [`Sandbox.restrict`] applies them in the calling process.
function Seatbelt.compile(policy: rules.Policy, opts?: Seatbelt.Options): (Seatbelt.Profile) | (nil, Failure)
  local setup = policy.setup or {}
  local verdict = rules.check(policy)
  if not verdict.ok then return nil, Failure.new(verdict.why) end
  local trouble = unsupported(policy)
  if trouble ~= "" then return refuse(trouble) end
  local relay_port = opts and opts.relay_port
  if rules.relayed(policy) then
    if relay_port == nil or math.type(relay_port) ~= "integer" or relay_port < 1 or relay_port > 65535 then
      return refuse("connect or credential needs the port of the network relay that serves it")
    end
  elseif relay_port ~= nil then
    return refuse("a relay's port is given to a policy with no connect or credential")
  end
  local grants: mut {rules.Grant} = {}
  local directories: mut {string:boolean} = {}
  local paths = (opts and opts.paths) or {}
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
    -- `c` controls entries in a directory, so it does nothing on a file, matching Linux. Allowing it on a file would
    -- let the program place a link at that path, which the next start of the policy would resolve and grant.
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
  local options_core = opts and opts.core
  local options_database = opts and opts.database
  -- A policy's `database` is the file its core runs on, which the caller also supplies at start, so both must refer
  -- to the same file.
  if database ~= nil then
    if opts == nil or options_core == nil or options_database == nil then
      return refuse("database needs the core to run and the database it runs on")
    end
    local named, held = opts.paths[database.path], opts.paths[options_database]
    if named == nil or held == nil or named.path ~= held.path then
      return refuse("database " .. string.format("%q", database.path) ..
          " is not the database the core is run on, " .. string.format("%q", options_database))
    end
  end
  if options_core ~= nil then
    trouble = add(options_core, if opts ~= nil and opts.booted == true then "r" else "rx" end)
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
    -- The only Mach right a profile grants, matched by exact name so [`Sandbox.end_marked`] can find its processes.
    parameters["MARK"] = mark
    text[#text + 1] = '(allow mach-lookup (global-name (param "MARK")))'
  end
  local serves = opts and opts.serves_relay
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
  -- Group files eligible for regex patterns by their letters. `u` grants are sockets (rare in a policy), and relay
  -- rules identify the core by its individual path.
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
  local terminal = opts and opts.terminal
  if terminal ~= nil then
    if not absolute(terminal) then return refuse("terminal needs an absolute canonical path") end
    -- Data and ioctl alone: file-write* would let a child without `fattr`
    -- chmod its slave for other users to read, or unlink /dev/tty as root.
    -- tcgetsid and tcgetpgrp succeed on the slave only where granted by its
    -- path, /dev/tty opens only where granted as that literal, and ttyname
    -- and tty list /dev.
    parameters["TTY"] = terminal
    text[#text + 1] = '(allow file-read-data file-write-data file-ioctl (literal (param "TTY")))'
    text[#text + 1] = '(allow file-read-data file-write-data file-ioctl (literal "/dev/tty"))'
    text[#text + 1] = '(allow file-read-data (literal "/dev"))'
  end
  -- Caps are deny rules placed after all allows because the last matching rule wins, so a cap revokes permissions
  -- granted above it. Terminal rules come before caps too, and relay rules match no paths. Because a named operation
  -- rule beats a wildcard (WRITES), each cap denies every write operation [`allow`] grants, followed by file-write*
  -- for any other. Hard links to or from a capped path are refused (verified with sandbox-exec), so a capped inode
  -- cannot be written through an alias.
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
  -- A cap restricts a path by name. With a grant of `c` above it, a program could rename an ancestor directory, write
  -- the capped file at the new path and move it back, or replace the directory. Pin every directory between a cap and
  -- any `c` grant above it so it cannot be removed, renamed or recreated.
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
    -- The relay connects to any host its grants allow, which a profile cannot name, and accepts connections on its
    -- own loopback port. It queries the name servers its starter read, so it needs no configd service.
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
    return refuse("grants: the paths the profile holds, " .. tostring(count) .. ", are past the limit of " ..
        tostring(process.SEATBELT_PARAMETER_MAX) .. "; grant a directory above them instead")
  end
  return { text = table.concat(text, "\n") .. "\n", parameters = parameters, rlimits = rules.rlimits(merged.limits),
    tmp = tmp }
end

--- Returns why a program under `merged` cannot run with the caller's effective `user` and `group` when credentials
--- cannot be changed (as on macOS, where Seatbelt does not change user or group), or "" if it can. The policy's
--- `user` and `group` must match the caller or be omitted, and the caller must not be root because a policy never
--- runs a program as root. Lists only what differs.
function Seatbelt.credentials_unmet(merged: rules.Policy, user: integer, group: integer): string
  local setup = merged.setup or {}
  if user == 0 then
    return "this process is root; a program of a policy never runs as root, and " ..
      "Seatbelt cannot change the user: start as another user"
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

--- Returns the grants `policy` gives on macOS without reading the host: its own grants plus [`Seatbelt.compile`]'s
--- macOS paths for the "system" and "programs" profiles (not Linux paths as [`Sandbox.union`] returns), whether or
--- not they exist on this host. Used to check which paths a policy reaches.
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

--- Resolves the host paths [`Seatbelt.compile`] needs for `policy`: each grant's real path and kind, keyed by the
--- path in `policy`, plus any existing host paths for the "system" and "programs" profiles. Relative grants resolve
--- from `base` when given. `core` and `database` are the executable and database for starting this program, resolved
--- like grants. `terminal` is the pty slave's path, resolved through symlinks for [`Seatbelt.Options.terminal`].
--- Returns nil and a Failure if a grant's path does not exist.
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
  local roots: mut {PlantedLink.Root} = {}
  for _, grant in ipairs(rules.paths(policy)) do
    local real, _ = sys.realpath(from_base(grant.path))
    if real ~= nil then
      local root: PlantedLink.Root = { real = real, writes = grant.letters:find("[wc]") ~= nil }
      roots[#roots + 1] = root
    end
  end
  -- Returns "" when `at` resolves, or the reason it does not. When `walk` is true, walks past the grants' links.
  local function look(name: string, at: string, walk?: boolean): string
    local walked: string? = nil
    if walk == true then
      local reached = PlantedLink.walk(from_base(at), roots)
      if reached.refused ~= "" then return reached.refused .. "; grant the real path" end
      walked = reached.real
      if walked == nil then
        -- The path was missing during the walk. If it exists now, it was not checked.
        local now, trouble = sys.realpath(from_base(at))
        return if now == nil then trouble else "it was not there when it was walked" end
      end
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
  for _, name in ipairs({ core or "", database or "", (policy_database and policy_database.path) or "" }) do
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
