--- Policy checks and sandbox setup used by [`cosmic.child`]'s `held_to` for the `Sandbox` option: allowed executables
--- and paths, user, shared cores, relay, and scratch directory. Use [`cosmic.child`]; this module is separate only to
--- keep it smaller.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Proc = require("cosmic.proc")
local type Rules = require("cosmic.sandbox")
local type Seatbelt = require("cosmic.sandbox.seatbelt")

-- Start paths require the sandbox and relay modules only when holding a child to a policy, serving a relay, or asking
-- for a terminal on macOS. A program that starts children with no policy loads none of them.
local sys = require("cosmic.sys")
local type Tls = require("cosmic.tls")
local type TsStatus = require("cosmic.tailscale.node")
local type RelayConfig = require("internal.cosmic.relay_config")
local type raw_process = require("internal.cosmic.process")
local holders = require("internal.cosmic.holders")
local type page_policy = require("internal.cosmic.page_policy")
local raw = require("internal.cosmic.process")

--- The unprivileged user and group a root caller's program runs as.
local record MappedUser
  uid: integer
  gid: integer
end

--- What a policy makes of a start.
local record Held
  --- The file to run.
  path: string
  --- The child's whole environment.
  env: mut {string:string}
  --- The sandbox passed to spawn to hold the child to the policy.
  mut sandbox: raw_process.Sandbox
  --- The temporary directory created for the child by [`make_tmp`] as the last step before spawn, or "" for none.
  mut tmp: string
  --- A descriptor for the root-owned directory holding `tmp` ([`make_tmp`]), or nil.
  mut tmp_above?: integer
  --- Whether the policy requests a temporary directory. False under `isolate` file, where /tmp is the sandbox's own
  --- tmpfs.
  wants_tmp: boolean
  --- Whether TMPDIR keeps the granted directory named in the policy's `set_env` instead of pointing to `tmp`.
  keeps_tmpdir: boolean
  --- The grants a cosmic child's core applies to itself at boot: the policy's grants without the start's `rx` on that
  --- core ([`layer_text`]). Under `isolate` file, paths use the names the root binds them at. Nil for a host program
  --- or under `nest`.
  layer?: mut {raw_process.Grant}
  --- Whether the policy promises `nest`. Under `nest`, the child cannot receive a descriptor for a directory,
  --- or for a file that is not open for both reading and writing ([`refused_descriptor`]).
  nests: boolean
  --- The starting directory as a path inside the `isolate` file root, or nil to use the caller's directory.
  cwd?: string
  --- The user and group the child runs as when this process is root, since a policy program never runs as root
  --- ([`mapped_user`]). Nil to use this process's own user and group. `tmp` is owned by this user and group.
  user?: MappedUser
  --- The policy's limits when the start creates a cgroup for the child ([`cosmic.child.cgroup`]), or nil for no
  --- cgroup.
  cgroup_limits?: Rules.Limits
  --- `user`, when the child drops root directly without a namespace (spawn's `credentials`). Nil when `user` is
  --- mapped inside a namespace.
  drop?: MappedUser
  --- Arguments to run with when they differ from the caller's, used for relaunching this program ([`relaunch_of`]).
  argv?: {string}
  --- Descriptors the relaunch passes to the child, indexed by descriptor number, or nil for none.
  fds?: {integer:integer}
  --- Whether `sandbox` holds the child by Seatbelt, as on macOS, and not
  --- by Landlock and seccomp.
  seatbelt?: boolean
  --- The sandbox plan sent to the host when running in a web page ([`cosmic.sandbox.page`]), or nil elsewhere.
  page?: page_policy.Plan
  --- Under Seatbelt, the profile's parameter that names `tmp`'s directory,
  --- which [`make_tmp`] sets; nil without `tmp`.
  tmp_parameter?: string
  --- The policy's `connect` targets, which the network relay serves; nil
  --- for a policy with none, which starts no relay.
  relay?: {string}
  --- The secrets the relay puts in; nil or empty for none.
  credentials?: {RelayConfig.Credential}
  --- The certificate and key the relay uses to end the program's TLS to their hosts. Given with them.
  mut pair?: Tls.Pair
  --- The status of the start's tailnet node, used to resolve targets and plan routes, or nil if there is no tailnet
  --- node.
  tailnet_status?: TsStatus.Status
  --- Under Seatbelt with a relay, the policy and the host facts its profile
  --- is compiled from once the relay's port is known ([`relay_held`]).
  seatbelt_policy?: Rules.Policy
  seatbelt_options?: Seatbelt.Options
end

local record Hold
  type MappedUser = MappedUser
  type Held = Held
  holds_by_seatbelt: function(): boolean
  holds_by_page: function(): boolean
  RELAY_MAIN: string
  RELAY_CREDENTIAL_MAIN: string
end

--- Maximum grants spawn accepts (`GRANT_MAX` in core/sandbox.h, equal to `UNVEIL_MAX`), including the temporary
--- directory. Under `isolate` file, each grant is a path the root unveils.
local MAX_GRANTS <const> = raw.UNVEIL_MAX

--- Returns whether absolute path `file` equals `grant` or lies beneath it. Does not use `within` from
--- [`cosmic.sandbox.policy`] so a start with no policy avoids loading that module.
function Hold.beneath(file: string, grant: string): boolean
  if grant == "/" or file == grant then return true end
  return file:sub(1, #grant + 1) == grant .. "/"
end
local beneath = Hold.beneath

--- Returns the reason `grants` cannot run the `files` a program needs to start ([`Rules.loaders`], with the program
--- itself first), or "". Each file must lie beneath a grant giving `r` and a grant giving `x` (which may be the same
--- grant). Grants whose paths do not exist are skipped, matching spawn.
function Hold.ungranted(files: {string}, grants: {Rules.Path}, cwd?: string): string
  local reals: mut {{string}} = {}
  for _, grant in ipairs(grants) do
    local at = grant.path
    if cwd ~= nil and at:sub(1, 1) ~= "/" then at = cwd .. "/" .. at end
    local real, _ = sys.realpath(at)
    if real ~= nil then reals[#reals + 1] = { real, grant.letters } end
  end
  for i, file in ipairs(files) do
    local missing: mut {string} = {}
    for _, letter in ipairs({ "r", "x" }) do
      local given = false
      for _, held in ipairs(reals) do
        if beneath(file, held[1]!) and held[2]!:find(letter, 1, true) ~= nil then given = true end
      end
      if not given then missing[#missing + 1] = letter end
    end
    if #missing > 0 then
      local what = if i == 1 then "the program" else "a file the program starts through (an interpreter, or the program its " ..
          "`#!/usr/bin/env` line runs)" end
      return string.format("%s %s is not granted %s: grant it, { path = %q, letters = \"rx\" }, " ..
          "or add the \"programs\" profile for the host's own programs", what, file,
        table.concat(missing, " and "), file)
    end
  end
  return ""
end

--- The most a start under `isolate` file may grant: one of spawn's
--- unveiled paths is the sandbox's own /proc.
local MAX_ISOLATED_GRANTS <const> = MAX_GRANTS - 1

--- Whether `merged`'s `isolate` holds `kind`.
function Hold.isolates(merged: Rules.Policy, kind: Rules.Isolate): boolean
  for _, held in ipairs(merged.isolate or {}) do
    if held == kind then return true end
  end
  return false
end
local isolates = Hold.isolates

--- A policy's fields not yet met, by what each would need.
function Hold.unmet(merged: Rules.Policy): string
  local Sandbox = require("cosmic.sandbox")
  local setup = merged.setup or {}
  local file = isolates(merged, "file")
  local held = #(Sandbox.paths(merged)) + (if setup.tmp == true and not file then 1 else 0 end)
  local most = if file then MAX_ISOLATED_GRANTS else MAX_GRANTS end
  if held > most then
    return "grants: the policy holds " .. tostring(held) ..
      (if file then ", and the sandbox's /proc is one more" else ", tmp's included" end) ..
      ", past the limit of " .. tostring(most) .. "; grant a directory above them instead"
  end
  if require("cosmic.sandbox").nests(merged) and not file then
    return "calls \"nest\" requires isolate \"file\": the program's own root " ..
      "restricts its files once Landlock is dropped, because the kernel refuses mounts in " ..
      "a Landlock-restricted process"
  end
  for _, grant in ipairs(Sandbox.paths(merged)) do
    if grant.from ~= nil and not file then
      return "grant \"" .. grant.path .. "\" has from, which needs isolate \"file\": the host's " ..
        "path is bound at that name in a root of the program's own"
    end
  end
  if (merged.limits or {}).processes ~= nil and not isolates(merged, "proc") and not file then
    return "limits.processes counts the processes in the sandbox's own user namespace, " ..
      "which isolate \"proc\" or \"file\" creates: add one"
  end
  if (merged.limits or {}).tmp_bytes ~= nil and not (file and setup.tmp == true) then
    return "limits.tmp_bytes sets the size of the sandbox's own /tmp, which setup.tmp " ..
      "creates under isolate \"file\": add both"
  end
  for name, _ in pairs(setup.set_env_digests or {}) do
    return "set_env_digests \"" .. name .. "\" holds a digest, not the value to set; the " ..
      "policy cannot start a program"
  end
  return ""
end

--- Resolves `path` against absolute path `base`, returning `path` unchanged when it is already absolute.
function Hold.named(path: string, base: string): string
  if path:sub(1, 1) == "/" then return path end
  if path == "." then return base end
  return base .. (if base:sub(-1) == "/" then "" else "/" end) .. path
end
local named = Hold.named

--- Whether `letters` holds `letter`.
function Hold.lettered(letters: string, letter: string): boolean
  return letters:find(letter, 1, true) ~= nil
end
local lettered = Hold.lettered

--- Returns whether `copy` (the core a child starts with) is a copy of this process's own core ([`shared_core`]), and
--- a grant in `grants` other than `core_grant` gives `x` on that own core, the file the copy was made from. Resolves
--- grant paths against `base` when given. Returns false and a reason if this process's own core has no real path.
--- Grants whose paths have no real path are skipped, as spawn skips them.
function Hold.copies_granted_core(copy: string, grants: {Rules.Path}, core_grant: Rules.Path?, base?: string): boolean, string
  local started, _ = Proc.relaunch()
  if started == nil then return false, "" end
  local own = started.argv[1]
  if own == nil or own == copy then return false, "" end
  local own_real, own_trouble = sys.realpath(own)
  if own_real == nil then return false, own .. ": " .. own_trouble end
  for _, grant in ipairs(grants) do
    if grant ~= core_grant and lettered(grant.letters, "x") then
      local at = grant.from or grant.path
      if base ~= nil and at:sub(1, 1) ~= "/" then at = base .. "/" .. at end
      local real, _ = sys.realpath(at)
      if real ~= nil and (real == own_real or own_real:sub(1, #real + 1) == real .. "/") then
        return true, ""
      end
    end
  end
  return false, ""
end

--- Returns `merged` with its relative paths and caps resolved beneath the real path of `cwd` (or this process's cwd
--- if nil) and re-merged, so relative and absolute grants and caps match. Returns nil and a reason if a cap cannot be
--- enforced. A cap must name an existing file or directory by its real path with no links on the way, because binds
--- and rules apply to the target file, not the name. A cap beneath a broader grant ([`Rules.live_caps`]) is enforced
--- by a read-only bind over that grant. That requires `file` (the program's own root) and does not block socket
--- connects there, so it cannot remove `u`.
function Hold.held_caps(merged: Rules.Policy, cwd: string?, file: boolean): Rules.Policy?, string
  local base, base_trouble = sys.realpath(cwd or ".")
  if base == nil then return nil, "cwd " .. (cwd or ".") .. ": " .. base_trouble end
  local joined, why = require("cosmic.sandbox").union(require("cosmic.sandbox").named(merged, base))
  if joined == nil then return nil, tostring(why) end
  -- A cap must exist at its real path; a grant reaching past it through a link would bypass the cap (checked by
  -- cosmic.sandbox's `caps_unreached`, which Sandbox.restrict also runs).
  local unreached = require("cosmic.sandbox").caps_unreached(joined)
  if unreached ~= nil then return nil, unreached end
  local live = require("cosmic.sandbox").live_caps(joined)
  for _, held in ipairs(live) do
    local cap = held.cap.at_most
    if held.over:find("u", 1, true) ~= nil then
      return nil, "cap \"" .. cap .. "\" is beneath grant \"" .. held.under.path .. "\", which gives u: " ..
        "a read-only bind does not stop a connect to a socket there; grant the paths beside it instead"
    end
    if not file and not require("cosmic.sandbox").on_macos() then
      return nil, "cap \"" .. cap .. "\" is beneath grant \"" .. held.under.path .. "\", which gives " ..
        held.over .. ": Landlock cannot revoke a grant's letters beneath it; a read-only " ..
        "bind enforces it in the program's own root; add isolate \"file\""
    end
  end
  local most = if file then MAX_ISOLATED_GRANTS else MAX_GRANTS end
  local held = #require("cosmic.sandbox").paths(joined) + #live
  if held > most then
    return nil, "grants: the policy holds " .. tostring(held) .. ", its caps' binds included, past " ..
      "the limit of " .. tostring(most) .. "; grant a directory above them instead"
  end
  return joined, ""
end

--- Appends to `binds` (the root's binds for `merged`'s grants at `placed`) a read-only bind for each cap exceeded by
--- a grant above it ([`Rules.live_caps`]). Each cap bind overlays what the grant's bind exposes at the cap's name,
--- with noexec when the cap omits `x`. Spawn binds shorter names before longer ones (core/spawn.c), so each cap bind
--- covers the grant above it and is covered by grants within the cap. It also pins the directories between so a
--- program cannot move the cap's bind away from its name. A cap at the same path as a grant needs no bind because the
--- merge (cosmic/sandbox/policy.tl) already trimmed that grant's letters.
local function with_caps(merged: Rules.Policy, base: string, binds: mut {raw_process.Bind},
                         placed: {string}): mut {raw_process.Bind}
  local Sandbox = require("cosmic.sandbox")
  local live = Sandbox.live_caps(merged, base)
  if #live == 0 then return binds end
  -- A cap that leaves no `x` holds every cap beneath it to none too.
  local unrun: mut {string} = {}
  for _, cap in ipairs(Sandbox.caps(merged)) do
    if not lettered(cap.letters, "x") then
      local at = named(cap.at_most, base)
      unrun[#unrun + 1] = at
    end
  end
  local function runs(at: string, letters: string): boolean
    if not lettered(letters, "x") then return false end
    for _, above in ipairs(unrun) do
      if at:sub(1, #above + 1) == above .. "/" then return false end
    end
    return true
  end
  local granted: mut {string:boolean} = {}
  for _, name in ipairs(placed) do
    granted[name] = true
  end
  for _, held in ipairs(live) do
    local at = named(held.cap.at_most, base)
    if granted[at] == nil then
      local under_at = named(held.under.path, base)
      -- A strict ancestor: what follows its name starts with "/", or is all of `at` beneath "/".
      local suffix = if under_at == "/" then at else at:sub(#under_at + 1) end
      local source = named(held.under.from or held.under.path, base)
      if source == "/" then source = "" end
      local bind: raw_process.Bind = { path = source .. suffix,
        at = if held.under.from ~= nil then at else nil end, writable = false,
        noexec = not runs(at, held.cap.letters), over = true, idmap = false }
      binds[#binds + 1] = bind
    end
  end
  return binds
end

--- Builds the `isolate` file root from `merged`'s grants resolved against `base`, plus the sandbox's own /proc. Each
--- grant binds its host path (`from`, or its own path) at its name when they differ. A bind is writable when writing
--- or creating is allowed, and noexec when it is writable and cannot be run. `idmap` marks which grants are mounted
--- idmapped ([`reached_by`]). Under `nest`, which has no Landlock to block execution, every grant without `x` is
--- noexec. `held` maps the real path of a file this process holds open (and may have checked) to its descriptor; a
--- grant of that file at its own name is bound from that descriptor so the root shows what was opened, whatever the
--- path points to at start time. `own` lists the grants the start adds for itself by path; directories above them may
--- be moved because no policy names them. Returns nil and a reason if a grant cannot be placed.
function Hold.root_of(merged: Rules.Policy, base: string, idmap: {integer: boolean}, nest: boolean,
                      tmp_exec: boolean, held?: {string:integer}, own?: {string:boolean}): raw_process.Unveil?, string
  local setup = merged.setup or {}
  local binds: mut {raw_process.Bind} = {}
  local placed: mut {string} = {}
  local proc = true
  for index, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
    local name = named(grant.path, base)
    if name == "/proc" and grant.from ~= nil then
      return nil, "grant \"/proc\" has from, but /proc is the sandbox's own: grant its " ..
        "contents at another name"
    end
    if setup.tmp == true and (name == "/tmp" or name == "/") then
      return nil, "grant \"" .. grant.path .. "\" is the name of the sandbox's own /tmp, " ..
        "which tmp makes: grant what is beneath it, or leave tmp out, or grant \"/tmp\" " ..
        "itself with no `from`, for its letters"
    end
    if name == "/proc" or name == "/" then proc = false end
    local writable = lettered(grant.letters, "w") or lettered(grant.letters, "c")
    local by: integer? = nil
    if held ~= nil and grant.from == nil and idmap[index] ~= true then by = held[name] end
    binds[#binds + 1] = { path = named(grant.from or grant.path, base),
      at = if grant.from ~= nil then name else nil end, writable = writable,
      noexec = (writable or nest) and not lettered(grant.letters, "x"), idmap = idmap[index] == true, fd = by,
      movable = own ~= nil and own[grant.path] == true }
    placed[#placed + 1] = name
  end
  local held_binds = with_caps(merged, base, binds, placed)
  if proc then held_binds[#held_binds + 1] = { path = "/proc", idmap = false } end
  local tmp: integer?
  if setup.tmp == true then tmp = require("cosmic.sandbox").tmp_bytes(merged.limits) end
  return { binds = held_binds, tmp = tmp, tmp_exec = if tmp_exec then true else nil end }, ""
end

--- Returns why a `u` grant cannot be enforced under `isolate` file, or "". Below Landlock ABI 9, nothing
--- distinguishes one unix socket in the root from another: the filter allows AF_UNIX to the whole program, and a
--- read-only bind does not block connect. The root alone must enforce it, so the root cannot expose any host
--- directory (which may hold host service sockets) or any socket without `u`. The sandbox's own /tmp is not a grant
--- and holds only what the program creates. A `u` grant beside a directory grant waits on ABI 9, where Landlock
--- enforces it, unless `nest` gives up Landlock and leaves enforcement to the root alone.
-- TODO: hold a `u` grant beside a directory grant below ABI 9, once the
-- kernels the suite runs on give Landlock ABI 9 (core/sandbox_rules.c's
-- TODO on the same): the directory may hold a socket the grant does not
-- name, which the filter cannot tell from the granted one.
function Hold.unix_unheld(merged: Rules.Policy, base: string, nest: boolean): string
  local abi, _ = raw.landlock_abi()
  if not nest and (abi == nil or abi >= 9) then return "" end
  for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
    local st, _ = sys.stat(named(grant.from or grant.path, base))
    local kind = if st ~= nil then st.kind else "" end
    if kind == "dir" or (kind == "socket" and not lettered(grant.letters, "u")) then
      local what = if kind == "dir" then "a directory" else "a socket without `u`" end
      if nest then
        return "a `u` grant under isolate file beside " .. what .. " (" ..
          string.format("%q", grant.path) .. ") needs Landlock, which calls \"nest\" gives " ..
          "up: the granted socket cannot be distinguished from other sockets in the root, and the " ..
          "root exposes every socket in a granted directory. Grant the socket alone (and " ..
          "files), or leave nest out"
      end
      return "a `u` grant under isolate file needs Landlock ABI 9 beside " .. what .. " (" ..
        string.format("%q", grant.path) .. "): this kernel gives ABI " .. tostring(abi) ..
        ", where the granted socket cannot be distinguished from other sockets in the root, and " ..
        "the root exposes every socket in a granted directory. Grant the socket alone " ..
        "(and files, and `tmp`), or run a kernel with ABI 9"
    end
  end
  return ""
end

--- Returns why a grant cannot be enforced by the root alone, which is all that constrains a program's files once
--- `nest` gives up Landlock, or "". A root bind is only writable or read-only, and noexec when `x` is omitted. Unlike
--- Landlock's `w` and `c` or `x` and `r`, a bind cannot separate writing a file from creating or removing one in a
--- directory, or running a file from reading it. Refuses a directory with only one of `w` or `c`, a file with `c`
--- without `w`, or any grant with `x` without `r`, naming the letters to add.
function Hold.nest_unheld(merged: Rules.Policy, base: string): string
  for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
    local letters = grant.letters
    local what = "grant " .. string.format("%q", grant.path) .. " (" .. letters .. ")"
    local st, _ = sys.stat(named(grant.from or grant.path, base))
    local directory = st ~= nil and st.kind == "dir"
    if lettered(letters, "x") and not lettered(letters, "r") then
      return what .. " runs files it cannot read, which a root cannot enforce once \"nest\" gives " ..
        "up Landlock: add `r`"
    elseif lettered(letters, "c") and not lettered(letters, "w") then
      return what .. " creates what it cannot write, which a root cannot enforce once \"nest\" gives " ..
        "up Landlock: add `w`"
    elseif directory and lettered(letters, "w") and not lettered(letters, "c") then
      return what .. " writes files but cannot create or remove them, which a root cannot enforce once " ..
        "\"nest\" gives up Landlock: a writable directory is one a program may create in " ..
        "too; add `c`"
    end
  end
  return ""
end

--- Whether a grant of `merged` has `u`.
function Hold.isolated_unix(merged: Rules.Policy): boolean
  for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
    if lettered(grant.letters, "u") then return true end
  end
  return false
end

--- Multiplier for a process's pid when building a sandbox's serial ([`Sandbox.user_id`]). An odd number so processes
--- with nearby pids get distinct serials.
local PID_SPREAD <const> = 2481

--- Count of sandboxes this process has assigned a user, distinguishing serials created by the same process.
local sandbox_serial: integer = 0

--- Returns this process's effective user ID. A policy's program must not run as this user when it is root.
local function effective_user(): integer
  return sys.geteuid()
end

--- Returns this process's effective group ID. A non-root caller may set it as its program's group, and a root
--- caller's namespace maps it beside the program's group.
function Hold.effective_group(): integer
  return sys.getegid()
end
local effective_group = Hold.effective_group

--- Returns the user and group a program runs as when this process is root, because a policy's program never runs as
--- root.
---
--- When this process is not root, it returns nil and a reason if `merged` names a different `user` or `group`.
--- Otherwise it returns nil and no reason, and the program runs as this process, mapped as itself in its own user
--- namespace.
---
--- When this process is root, it returns `merged`'s `user` and `group`, or a user from [`Sandbox.user_id`]'s pool.
--- Switching requires CAP_SETUID, CAP_SETGID, and a user namespace that maps the user. When `namespaced` is true, the
--- start creates a user namespace and maps the user into it from outside, which also requires CAP_SETFCAP. If any of
--- these is missing, it returns nil and a reason.
function Hold.mapped_user(merged: Rules.Policy, namespaced: boolean): MappedUser?, string
  local Sandbox = require("cosmic.sandbox")
  local setup = merged.setup or {}
  local platform, _, _ = raw.sandbox_platform()
  local own = effective_user()
  if not platform and own == 0 then
    local merged_user = setup.user
    if merged_user ~= nil then
      return nil, "user " .. tostring(merged_user) .. ": a policy user applies only " ..
        "where the program is sandboxed, on Linux"
    end
    return nil, ""
  end
  if own ~= 0 then
    local group = effective_group()
    local merged_group = setup.group
    local merged_user = setup.user
    if merged_user ~= nil and (merged_user ~= own or (merged_group ~= nil and merged_group ~= group)) then
      local merged_group2 = setup.group
      return nil, "user " .. tostring(merged_user) .. (if merged_group2 ~= nil then ", group " .. tostring(merged_group2) else "" end) ..
        ": only a root caller can choose the program's user; this process is user " ..
        tostring(own) .. ", group " .. tostring(group) .. ", so its program runs as them: specify them or omit them"
    end
    return nil, ""
  end
  -- A start without a namespace drops root for its user directly and maps nothing, so it does not require
  -- CAP_SETFCAP, which a container may omit.
  local mayed, _, _ = raw.may_map_ids(namespaced)
  if not mayed and namespaced then
    return nil, "this process is root, and a sandboxed program never runs as root: it runs " ..
      "as its own user, mapped into its user namespace from outside, which needs " ..
      "CAP_SETUID, CAP_SETGID and CAP_SETFCAP (a container may drop " ..
      "CAP_SETFCAP: add it, start as another user, or use a policy without namespaces)"
  elseif not mayed then
    return nil, "this process is root, and a sandboxed program never runs as root: it drops " ..
      "root for its own user, which needs CAP_SETUID and CAP_SETGID: " ..
      "add them, or start as another user"
  end
  local uid_map, _ = Fs.read("/proc/self/uid_map")
  local gid_map, _ = Fs.read("/proc/self/gid_map")
  if uid_map == nil or gid_map == nil then
    return nil, "cannot read this process's user and group maps to choose the non-root " ..
      "user for the sandboxed program: /proc/self/uid_map"
  end
  local user = setup.user
  if user ~= nil then
    local group = setup.group or user
    if not Sandbox.maps_id(uid_map, user) or not Sandbox.maps_id(gid_map, group) then
      return nil, "user " .. tostring(user) .. " and group " .. tostring(group) .. ": this " ..
        "process's user namespace does not map both, so its program cannot run as them"
    end
    if Sandbox.in_pool(uid_map, gid_map, user) or Sandbox.in_pool(uid_map, gid_map, group) then
      return nil, "user " .. tostring(user) .. " and group " .. tostring(group) .. ": one is in the ID pool reserved for a " ..
        "root caller's sandboxes, which a concurrent sandbox may " ..
        "use: choose one outside that pool"
    end
    return { uid = user, gid = group }, ""
  end
  sandbox_serial = sandbox_serial + 1
  local id, why = Sandbox.user_id(uid_map, gid_map, sys.getpid() * PID_SPREAD + sandbox_serial)
  if id == nil then return nil, tostring(why) end
  return { uid = id, gid = id }, ""
end

--- Suffix for a root caller's grant-refusal error when running as another user would work. A non-root caller runs its
--- program as itself with its own access, so granting its own files needs no mode change.
local OR_NOT_ROOT <const> = "; or start the sandbox as a user other than root, whose program " ..
  "runs as that user and reaches what that user may"

--- Checks whether `user` (the user of a root caller's sandbox) can search every directory above the absolute real
--- path `path` in the host tree. Returns "" if all are searchable, or the first directory that is not.
---
--- `searched` caches directories that earlier climbs for `user` already cleared; this climb stops when it hits one
--- and adds each directory it clears. A failed climb has already marked the directories below the refused one, so
--- discard `searched` after a refusal.
local function unsearchable_above(path: string, user: MappedUser, searched: mut {string:boolean}): string
  local at = Fs.dirname(path)
  while searched[at] ~= true do
    local st, _ = sys.stat(at)
    local by = if st ~= nil then require("cosmic.sandbox").reach("x", st, user.uid, user.gid).by else "other" end
    if by ~= "other" and by ~= "user" then return at end
    searched[at] = true
    if at == "/" or at == "." then return "" end
    at = Fs.dirname(at)
  end
  return ""
end

--- Returns the indices of grants in `merged` that `user` (the user of a root caller's sandbox) can use only as their
--- owner ([`Sandbox.reach`]). When `file` is true, the sandbox has its own root and idmap-mounts those grants so
--- `user` is their owner.
---
--- Returns nil and a reason naming the grant and how to fix it if a grant cannot be used either way, or if it needs
--- owner access when `file` is false. Without `file`, `user` must also be able to search every directory above each
--- grant, `base` (the starting directory), and TMPDIR when `tmp` is set. With `file`, the sandbox root is built
--- without walking to a grant. Missing grants are left for the start to report.
function Hold.reached_by(merged: Rules.Policy, base: string, file: boolean,
                         user: MappedUser): {integer: boolean}?, string
  local Sandbox = require("cosmic.sandbox")
  local setup = merged.setup or {}
  -- Thousands of grants may share the directories above them.
  local searched: mut {string:boolean} = {}
  if setup.tmp == true and not file then
    local tmpdir = Fs.temp_dir()
    local real, _ = sys.realpath(tmpdir)
    local above = if real ~= nil then unsearchable_above(real .. "/.", user, searched) else "" end
    if above ~= "" then
      return nil, "tmp makes its directory in TMPDIR, " .. string.format("%q", tmpdir) ..
        ", which the user a root caller's program runs as cannot reach: " .. above ..
        " is not searchable by everyone; point TMPDIR at a directory everyone may search, " ..
        "or isolate \"file\", whose /tmp is a tmpfs of the sandbox's own"
    end
  end
  local idmap: mut {integer: boolean} = {}
  for index, grant in ipairs(Sandbox.paths(merged)) do
    local named_at = named(grant.from or grant.path, base)
    -- stat follows symlinks as realpath does. Resolve the real path only when reporting an error or walking parent
    -- directories, not for each of thousands of grants.
    local st, _ = sys.stat(named_at)
    if st ~= nil then
      local reach = Sandbox.reach(grant.letters, st, user.uid, user.gid)
      local function what(): string
        local real, _ = sys.realpath(named_at)
        return "grant " .. string.format("%q", grant.path) .. " (" .. (real or named_at) .. ")"
      end
      if reach.by == "" then
        return nil, what() .. " cannot be used by the user a root caller's program runs as, " ..
          "user " .. tostring(user.uid) .. ": " .. reach.lacks .. "; change its mode so it may"
      elseif reach.by == "owner" then
        if not file then
          return nil, what() .. " is owned by user " .. tostring(st.uid) .. " and not open to the user a " ..
            "root caller's program runs as, user " .. tostring(user.uid) .. ", which is not its owner, so " ..
            "it cannot use it: change its mode, or isolate \"file\", which mounts it so that " ..
            "user owns it" .. OR_NOT_ROOT
        end
        -- The mount maps the grant's owner to the program's user, so it cannot also map that user's own files to
        -- itself: a user namespace maps each outside ID only once. Those files appear as the owner's instead
        -- (core/sandbox_root.c's swapped_map), so a policy's `user` reaches them by their mode for everyone (and for
        -- the group, when it matches the owner's).
        idmap[index] = true
      elseif not file then
        local real, _ = sys.realpath(named_at)
        local above = if real ~= nil then unsearchable_above(real, user, searched) else "" end
        if above ~= "" then
          return nil, what() .. " is beneath the directory " .. above .. ", which the user a " ..
            "root caller's program runs as cannot search: change its mode, or isolate " ..
            "\"file\", which gives the program a root holding only what is granted" .. OR_NOT_ROOT
        end
      end
    end
  end
  if not file then
    local above = unsearchable_above(base .. "/.", user, searched)
    if above ~= "" then
      return nil, "the directory the program starts in, " .. string.format("%q", base) ..
        ", or one above it, " .. above .. ", cannot be searched by the user a root caller's " ..
        "program runs as: pass `cwd` of a directory everyone may search (this process's own is " ..
        "the default), or isolate \"file\""
    end
  end
  return idmap, ""
end

--- Directory where a root caller's programs run copies of this program's core. Root owns the directory (0755) and its
--- copies (0555), so any user can run a copy and only root can write or replace one. It lives in /run (searchable by
--- all, writable only by root) because other users cannot search root's cache under its home directory and everyone
--- can write to /tmp.
local SHARED_CORES <const> = "/run/cosmic-sandbox-cores"

--- How long an unused core copy in [`SHARED_CORES`] is kept after the last start that ran it. Root leaves one copy
--- per core (about 25 MB each), which would otherwise remain until a reboot clears /run. Age uses the wall clock, so
--- setting the clock forward by more than this marks every copy with no running process as stale.
local UNUSED_S <const> = 30 * 24 * 3600

--- Removes stale core copies (regular files named `core-...`, excluding `keep`) and leftover staged files from `dir`,
--- and returns the names removed. A copy is stale if its modification time is more than thirty days before `now` (in
--- seconds) and no process in `procs` (/proc) is running it ([`internal.cosmic.holders`]).
---
--- A child of a root caller's start re-runs its copy by path and Landlock binds its grant to that inode, so a copy
--- with a live process is kept regardless of age. Every copy is also kept when `procs` shows no process. Processes in
--- a PID namespace that `procs` does not show are not seen.
---
--- Also removes staged copies from dead starts, under either their staged name or the temporary name [`Fs.write`]
--- uses first. [`shared_core`] calls this under its lock, where each start updates its copy's modification time and
--- stages new copies. Nothing else in `dir` is touched (no links or directories), and removal errors are ignored so
--- they never fail a start.
function Hold.retire_copies(dir: string, keep: string, now: integer, procs: string): {string}
  local removed: mut {string} = {}
  --- Returns true if no process in `procs` runs the copy at `path`. Checked fresh for each old copy, because there
  --- are few.
  local function free(path: string): boolean
    local running = holders.programs(procs)
    return running ~= nil and holders.holder_of(path, running) == nil
  end
  local names, _ = Fs.list(dir)
  for _, name in ipairs(names or {}) do
    -- Staging happens under the same lock, so any remaining staged file belongs to a dead start.
    local staged = name:find("^%.staged%-%d+$") ~= nil or name:find("^%.staged%-%d+%.writing%.%d+%.%d+$") ~= nil
    local copy = name ~= keep and name:find("^core%-") ~= nil
    if copy or staged then
      local path = dir .. "/" .. name
      local st, _ = sys.lstat(path)
      if st ~= nil and st.kind == "file" and
          (staged or (now - st.mtime > UNUSED_S and free(path))) then
        local gone, _ = sys.unlink(path)
        if gone then removed[#removed + 1] = name end
      end
    end
  end
  return removed
end

--- Returns true if `st` is a directory owned by root that only root can write.
local function roots_alone(st: sys.Stat?): boolean
  return st ~= nil and st.kind == "dir" and st.uid == 0 and (st.mode & 0x12) == 0
end

--- Returns the path to a copy of `core` in [`SHARED_CORES`] that the user of a root caller's program can run, or nil
--- and a reason. Each core is copied once under a lock in [`SHARED_CORES`], so concurrent starts share one copy and
--- never replace another's.
---
--- Startup hashes the copy against the artifact's digest on every start, because no stamp file is kept beside it.
--- Under the lock, each start updates its copy's modification time (failing if it cannot) and retires other copies
--- that have not been dated for thirty days and have no running process ([`Hold.retire_copies`]). Because both happen
--- under the lock, a newly dated copy is not removed before its start runs it. An older version that does not date
--- its copy leaves a window between lock release and launch where a retirement pass can remove it.
local function shared_core(core: string): string?, string
  local name = core:match("([^/]+)$")
  if name == nil or not name:find("^core%-") then
    return nil, core .. " is not a cached core of this program"
  end
  local parent = Fs.dirname(SHARED_CORES)
  local up, _ = sys.lstat(parent)
  if not roots_alone(up) then
    return nil, parent .. " must be a root-owned directory writable only by root; it stores " ..
      "the copy of this program's core that a root caller's sandbox runs"
  end
  local made, made_trouble, made_errno = sys.mkdir(SHARED_CORES, 0x1ed)
  if made then
    local shut, shut_trouble = sys.chmod(SHARED_CORES, 0x1ed)
    if not shut then return nil, SHARED_CORES .. ": " .. shut_trouble end
  elseif made_errno ~= sys.EEXIST then
    return nil, SHARED_CORES .. ": " .. made_trouble
  end
  local st, _ = sys.lstat(SHARED_CORES)
  if st == nil or not roots_alone(st) or (st.mode & 0xfff) ~= 0x1ed then
    return nil, SHARED_CORES .. " must be a root-owned directory with mode 0755: remove it, and the " ..
      "next start makes it again"
  end
  local lock, lock_trouble = sys.open(SHARED_CORES .. "/.lock", sys.O_RDWR | sys.O_CREAT, 0x180)
  if lock == nil then return nil, SHARED_CORES .. "/.lock: " .. lock_trouble end
  local locked, locked_trouble = sys.flock(lock, "exclusive", -1)
  if not locked then
    local _, _ = sys.close(lock)
    return nil, SHARED_CORES .. "/.lock: " .. locked_trouble
  end
  local copy = SHARED_CORES .. "/" .. name
  local failure = ""
  local there, _ = sys.lstat(copy)
  if there == nil or there.kind ~= "file" or there.uid ~= 0 or (there.mode & 0xfff) ~= 0x16d then
    local data, read_trouble = Fs.read(core)
    if data == nil then
      failure = core .. ": " .. tostring(read_trouble)
    else
      local staged = SHARED_CORES .. "/.staged-" .. tostring(sys.getpid())
      local wrote, write_trouble = Fs.write(staged, data, 0x16d)
      local ok, trouble = wrote == true, if wrote then "" else tostring(write_trouble) end
      if ok then
        local changed, change_trouble = sys.chmod(staged, 0x16d)
        if not changed then ok, trouble = false, change_trouble end
      end
      if ok then
        local renamed, rename_trouble = sys.rename(staged, copy)
        if not renamed then ok, trouble = false, rename_trouble end
      end
      if not ok then
        local _, _ = sys.unlink(staged)
        failure = copy .. ": " .. trouble
      end
    end
  end
  if failure == "" then
    local now = Clock.now_ns() // Clock.seconds(1)
    local dated, date_trouble = sys.utimensat(copy, nil, nil, now, 0)
    if dated then
      local _ = Hold.retire_copies(SHARED_CORES, name, now, "/proc")
    else
      -- Undated, another start's pass could remove it before this one runs it.
      failure = copy .. ": updating its timestamp: " .. date_trouble
    end
  end
  local _, _ = sys.close(lock)
  -- mutation: race: only a read, a write or a dating of root's copy that fails reaches it
  if failure ~= "" then return nil, failure end
  return copy, ""
end

--- Open file descriptors for shared core copies, keyed by path. One descriptor serves every start, as in
--- [`Proc.relaunch`], because a spawn hands a child only the descriptors it names.
local shared_fds: mut {string:integer} = {}

--- The child descriptor number for a passed database and the environment variable that names it (core/startup.h).
local DATABASE_SLOT <const>: integer = 253
local DATABASE_FD_NAME <const>: string = "COSMIC_PORTABLE_DATABASE_FD"

--- Open file descriptors for database files passed to child starts, keyed by real path. Each path keeps one
--- descriptor, copied by each start, and is reopened if the path now points to a different file.
local database_fds: mut {string:integer} = {}

--- Returns an open descriptor on `real`, the real path of a policy's database, for [`Hold.relaunch_of`] to pass to
--- the child. Returns nil and a reason if the file cannot be opened. The child reads this descriptor instead of
--- opening the path, so the file hashed by [`Hold.database_holds`] is the file that runs.
---
--- This process opens the descriptor, so a root parent opens it with root's access. The child runs as the mapped user
--- and reads the file through the descriptor regardless of the file's mode for that user, just as it reads the
--- artifact and core descriptors from [`Hold.relaunch_of`]. Because the policy's `database` names the file, the
--- parent passes only what the policy grants. A policy with no `database` that runs this program (a core on a
--- database) passes the core's own database descriptor ([`Proc.relaunch`]) the same way, so the child runs the same
--- program as the parent.
function Hold.database_fd(real: string): integer?, string
  local fd = database_fds[real]
  if fd ~= nil then
    local held, _ = sys.fstat(fd)
    local named_now, _ = sys.lstat(real)
    if held == nil or named_now == nil or held.ino ~= named_now.ino or held.dev ~= named_now.dev then
      local _, _ = sys.close(fd)
      database_fds[real] = nil
      fd = nil
    end
  end
  if fd == nil then
    -- O_NONBLOCK: a FIFO opens without waiting for a writer, and is refused.
    local handle, trouble = sys.open(real, sys.O_RDONLY | sys.O_NONBLOCK)
    if handle == nil then return nil, trouble end
    local looked, _ = sys.fstat(handle)
    if looked == nil or looked.kind ~= "file" then
      local _, _ = sys.close(handle)
      return nil, "it is not a regular file"
    end
    -- The most held at once: one more evicts another, whose start has
    -- long since copied it.
    local count = 0
    for other, other_fd in pairs(database_fds) do
      count = count + 1
      if count >= 16 then
        local _, _ = sys.close(other_fd)
        database_fds[other] = nil
        count = count - 1
      end
    end
    fd = handle
    database_fds[real] = fd
  end
  return fd, ""
end

--- Returns the relaunch configuration for starting this program under a policy, or nil and a reason on failure.
--- Returns nil and "" if this program has no core to relaunch (a host program).
---
--- The child relaunches the core directly ([`Proc.relaunch`]), bypassing the launcher, which would fork and unpack a
--- core into a cache the policy does not grant. `user` is the user a root caller's program runs as (or nil for this
--- process's own user); when set, the child runs a copy of the core it can execute ([`shared_core`]).
---
--- With `database`, the relaunch uses the split shape (`core --database <real path>`) regardless of how this process
--- runs. When `hand` is true (the policy names the database's digest), the database is passed as an open descriptor
--- ([`Hold.database_fd`]) that the child reads instead of opening the path again. A core already running against a
--- database relaunches that way on its own.
function Hold.relaunch_of(user: MappedUser?, database?: string, hand?: boolean): Proc.Relaunch?, string
  local launched, _ = Proc.relaunch()
  if launched == nil then return nil, "" end
  return Hold.relaunch_from(launched, user, database, hand)
end

--- [`Hold.relaunch_of`] for a program whose own start is `start`.
function Hold.relaunch_from(start: Proc.Relaunch, user: MappedUser?, database?: string, hand?: boolean): Proc.Relaunch?, string
  local launched = start
  local portable = launched.env["COSMIC_PORTABLE_CORE_FD"] ~= nil
  if not portable and launched.argv[2] ~= "--database" then return nil, "" end
  if database ~= nil then
    local real, real_trouble = sys.realpath(database)
    if real == nil then return nil, "database " .. database .. ": " .. real_trouble end
    local env: mut {string:string} = {}
    local fds: mut {integer:integer} = {}
    if hand == true then
      local held, held_trouble = Hold.database_fd(real)
      if held == nil then return nil, "database " .. database .. ": " .. held_trouble end
      env[DATABASE_FD_NAME] = tostring(DATABASE_SLOT)
      fds[DATABASE_SLOT] = held
    end
    launched = { argv = { launched.argv[1]!, "--database", real },
      env = env, fds = fds, cwd = launched.cwd }
    portable = false
  end
  if user == nil then return launched, "" end
  local copy, trouble = shared_core(launched.argv[1]!)
  if copy == nil then return nil, trouble end
  if not portable then
    local argv: mut {string} = { copy }
    table.move(launched.argv, 2, #launched.argv, #argv + 1, argv)
    return { argv = argv, env = launched.env, fds = launched.fds, cwd = launched.cwd }, ""
  end
  -- The copy may have been removed and recreated since it was opened (/run was cleared, or someone removed it by
  -- hand). The descriptor handed on must be the file the child runs, which its startup enforces.
  local fd = shared_fds[copy]
  if fd ~= nil then
    local held, _ = sys.fstat(fd)
    local named_now, _ = sys.lstat(copy)
    if held == nil or named_now == nil or held.ino ~= named_now.ino or held.dev ~= named_now.dev then
      local _, _ = sys.close(fd)
      shared_fds[copy] = nil
      fd = nil
    end
  end
  if fd == nil then
    local handle, open_trouble = sys.open(copy, sys.O_RDONLY)
    if handle == nil then return nil, copy .. ": " .. open_trouble end
    fd = handle
    shared_fds[copy] = fd
  end
  local core_fd = math.tointeger(tonumber(launched.env["COSMIC_PORTABLE_CORE_FD"]))
  local fds: mut {integer:integer} = {}
  for number, given in pairs(launched.fds) do
    fds[number] = if number == core_fd then fd else given end
  end
  local argv: mut {string} = { copy }
  table.move(launched.argv, 2, #launched.argv, #argv + 1, argv)
  return { argv = argv, env = launched.env, fds = fds, cwd = launched.cwd }, ""
end

--- The variables by which a portable relaunch names its descriptors.
local HANDED <const>: {string} = { "COSMIC_PORTABLE_ARTIFACT_FD", "COSMIC_PORTABLE_CORE_FD" }

--- Returns `found` (a portable relaunch) started by path, with no descriptors handed or named. Its startup then opens
--- the artifact `--artifact` names and the core it runs as itself.
function Hold.by_path(found: Proc.Relaunch): Proc.Relaunch
  local env: mut {string:string} = {}
  for name, value in pairs(found.env) do
    env[name] = value
  end
  for _, name in ipairs(HANDED) do
    env[name] = nil
  end
  return { argv = found.argv, env = env, fds = {}, cwd = found.cwd }
end

--- Returns a copy of `found` (a database start) without its database descriptor, plus the removed descriptor (or nil
--- if none was set). A `nest` start must hand no descriptor because a child could reopen it for writing through
--- /proc/self/fd ([`cosmic.child`]). Instead, its root binds the database read-only from that descriptor
--- ([`Hold.root_of`]), so the path opened in the child is the file this process holds.
function Hold.without_database_fd(found: Proc.Relaunch): Proc.Relaunch, integer?
  local env: mut {string:string} = {}
  for name, value in pairs(found.env) do
    env[name] = value
  end
  env[DATABASE_FD_NAME] = nil
  local fds: mut {integer:integer} = {}
  for number, fd in pairs(found.fds) do
    if number ~= DATABASE_SLOT then fds[number] = fd end
  end
  return { argv = found.argv, env = env, fds = fds, cwd = found.cwd }, found.fds[DATABASE_SLOT]
end

--- Returns the hexadecimal SHA-256 of what `fd` holds, read from offset 0 in chunks, or nil and an error message.
local function hex_of_descriptor(fd: integer): string?, string
  local made, failure = Hash.hasher("sha256")
  if made == nil then return nil, tostring(failure) end
  local hasher <close> = made
  local offset = 0
  while true do
    local piece, trouble = sys.pread(fd, 1 << 20, offset)
    if piece == nil then return nil, trouble end
    if piece == "" then break end
    hasher:update(piece)
    offset = offset + #piece
  end
  local digest, digest_trouble = hasher:digest()
  if digest == nil then return nil, tostring(digest_trouble) end
  return Codec.hex(digest), ""
end

--- Returns whether the database for `found` (a database start from [`Hold.relaunch_of`]) matches `database`. Returns
--- true when `database` has no `sha256` or when the hash matches; otherwise returns false and a reason. If `found`
--- hands the database as a descriptor, hashes that descriptor (which the start reads without reopening the path).
--- Otherwise hashes `bound` (the descriptor a `nest` start's root binds from), or the file at its path if neither
--- descriptor is set.
function Hold.database_holds(database: Rules.Database, found: Proc.Relaunch, bound?: integer): boolean, string
  local digest = database.sha256
  if digest == nil then return true, "" end
  local path = found.argv[3] or ""
  local fd = found.fds[DATABASE_SLOT] or bound
  local seen: string?
  local why = ""
  if fd ~= nil then
    seen, why = hex_of_descriptor(fd)
  else
    local bytes, read_why = Fs.read(path)
    if bytes == nil then return false, "database " .. tostring(read_why) end
    seen = Hash.hex_sha256(bytes)
  end
  if seen == nil then return false, "database " .. path .. ": " .. why end
  if seen ~= digest then
    return false, "database " .. path .. " is not the one its policy names: " ..
      "its SHA-256 has changed since"
  end
  return true, ""
end

--- Returns this program's real executable path ([`Proc.executable`]) if `name` resolves to it from `cwd` (or this
--- process's working directory when `cwd` is nil), and nil for any other program.
function Hold.this_program(name: string, cwd: string?): string?
  local executable, _ = Proc.executable()
  if executable == nil then return nil end
  local own, _ = sys.realpath(executable)
  if own == nil then return nil end
  local found: string = name
  if not name:find("/", 1, true) then
    local on_path, _ = Proc.find(name)
    if on_path == nil then return nil end
    found = on_path
  elseif cwd ~= nil and name:sub(1, 1) ~= "/" then
    found = cwd .. "/" .. name
  end
  local real, _ = sys.realpath(found)
  if real ~= own then return nil end
  return own
end

--- Returns the path (as named in the grant) of the first entry in `grants` that reaches the real path `file`, or ""
--- if none does. A grant reaches `file` when it points to `file` or an ancestor directory. A relative grant resolves
--- from `base` (or this process's working directory when `base` is nil), and a grant with `from` checks `from`. This
--- guards against granting the file by accident. A hard link, copy, or bind mount in another granted directory still
--- lets the child read the program, so it does not stop a policy author who intends to reach it.
function Hold.reaching(file: string, grants: {Rules.Path}, base: string?): string
  for _, grant in ipairs(grants) do
    local at = grant.from or grant.path
    if base ~= nil and at:sub(1, 1) ~= "/" then at = base .. "/" .. at end
    local real, _ = sys.realpath(at)
    if beneath(file, real or at) then return grant.path end
  end
  return ""
end

--- The kernel's release, as uname(2) reports it, or "" where it fails.
local function kernel_release(): string
  local names, _ = sys.uname()
  return if names ~= nil then names.release else "" end
end

--- What a program started under `isolate` with no `processes` of its
--- own is held to: the count of its whole user namespace.
local DEFAULT_PROCESSES <const> = 4096

--- Returns the `processes` limit (RLIMIT_NPROC) for a start, or nil and a reason on failure. Under `isolate`, this
--- uses the policy's limit or [`DEFAULT_PROCESSES`]. The limit counts processes and threads in the sandbox's user
--- namespace, which only Linux 5.17 or newer separates from the creator's user. Older kernels count all processes of
--- the creating user, which would restrict the caller's other processes too. On older kernels, the default is dropped
--- and an explicit policy limit fails. If this process's hard limit is lower, the default is lowered to match, while
--- an explicit policy limit above the hard limit fails.
function Hold.process_limit(merged: Rules.Policy, isolated: boolean): integer?, string
  local named_limit = (merged.limits or {}).processes
  if not isolated then return nil, "" end
  local release = kernel_release()
  if release ~= "" and not require("cosmic.sandbox").counts_per_namespace(release) then
    if named_limit == nil then return nil, "" end
    return nil, "limits.processes needs a kernel that counts the processes of a user " ..
      "namespace apart from its creator's user, Linux 5.17 or a stable kernel with the fix: " ..
      "this one is " .. release
  end
  local wanted = named_limit or DEFAULT_PROCESSES
  local held, _ = sys.getrlimit(sys.RLIMIT_NPROC)
  if held ~= nil and held.hard < wanted then
    if named_limit ~= nil then
      return nil, "limits.processes " .. tostring(named_limit) .. " is above this process's own hard " ..
        "limit on processes, " .. tostring(held.hard) .. ", which a child cannot raise"
    end
    return held.hard, ""
  end
  return wanted, ""
end

--- Returns an error if a policy with `connect` sets any environment variable reserved for the relay, or "" otherwise.
function Hold.reserved_by_relay(merged: Rules.Policy): string
  local Sandbox = require("cosmic.sandbox")
  local setup = merged.setup or {}
  if not Sandbox.relayed(merged) then return "" end
  local variables: mut {string} = {}
  for _, name in ipairs(Sandbox.env(merged)) do
    variables[#variables + 1] = name
  end
  for _, grant in ipairs(Sandbox.credentials(merged)) do
    variables[#variables + 1] = grant.credential
  end
  for name, _ in pairs(setup.set_env or {}) do
    variables[#variables + 1] = name
  end
  table.sort(variables)
  local reserved = require("internal.cosmic.relay_config").reserved(variables)
  if reserved == "" then return "" end
  return "sandbox: " .. reserved .. " is set by the relay that serves the policy's connect and credential " ..
    "grants (the proxy variables point the program at it), so the policy may not name it in env, set_env or credential"
end

--- Whether this program runs in a web page, whose host holds a child to a policy.
function Hold.holds_by_page(): boolean return require("internal.cosmic.wasm").here end

local function holds_by_seatbelt(): boolean return require("cosmic.sandbox").on_macos() end
Hold.holds_by_seatbelt = holds_by_seatbelt

--- Returns "" if `merged` can start on macOS with this process's user and group, or a reason why not
--- ([`Seatbelt.credentials_unmet`]). Seatbelt restricts a program without changing its user or group, and the core
--- only handles credentials on Linux, so the program runs as this process. TODO: run the program as the policy's
--- `user` and `group`, and drop root, once core/sandbox_root.c carries credentials outside Linux (#2852).
function Hold.seatbelt_credentials(merged: Rules.Policy): string
  return require("cosmic.sandbox.seatbelt").credentials_unmet(merged, effective_user(), effective_group())
end

--- Returns a copy of `p` with `extra` appended to its grants and all other fields unchanged. Used to add a program's
--- start files to an unmerged policy before passing it to [`Seatbelt.compile`].
function Hold.with_grants(p: Rules.Policy, extra: {Rules.Path}): Rules.Policy
  local grants: mut {Rules.Grant} = {}
  for _, grant in ipairs(p.grants or {}) do
    grants[#grants + 1] = grant
  end
  for _, grant in ipairs(extra) do
    grants[#grants + 1] = grant
  end
  return { ...p, grants = grants }
end

--- Points the Seatbelt-sandboxed program in `held` at its relay on host loopback `port` using `token`. Recompiles the
--- Seatbelt profile to allow that port and sets the proxy environment variables. Returns "" on success, or an error
--- message.
function Hold.relay_held(held: Held, port: integer, token: string): string
  local options = assert(held.seatbelt_options)
  options.relay_port = port
  local profile, trouble = require("cosmic.sandbox.seatbelt").compile(assert(held.seatbelt_policy), options)
  if profile == nil then return tostring(trouble) end
  held.sandbox = { ...held.sandbox, seatbelt = { ...assert(held.sandbox.seatbelt), profile = profile.text } }
  for name, value in pairs(require("internal.cosmic.relay_config").proxy_env({}, port, token, held.relay)) do
    held.env[name] = value
  end
  return ""
end

--- Formats `grants` for `cosmic_boot_layer_apply` in core/sandbox_rules.c. Each line is "<letters> <length>:<path>"
--- followed by a newline, so a path may contain any byte except NUL.
function Hold.layer_text(grants: {raw_process.Grant}): string
  local parts: mut {string} = {}
  for _, grant in ipairs(grants) do
    parts[#parts + 1] = grant.access .. " " .. tostring(#grant.path) .. ":" .. grant.path .. "\n"
  end
  return table.concat(parts)
end

--- The name of `tmp` in the directory `above` holds, through the descriptor.
local function tmp_in(above: integer): string
  return "/proc/self/fd/" .. tostring(above) .. "/tmp"
end

--- Whether `above` holds a directory such as [`own_tmp`] makes: this user's, 0711 and empty. "" or why not.
local function fresh(above: integer): string
  local st, unread = sys.fstat(above)
  if st == nil then return unread end
  local names, unlisted = Fs.list("/proc/self/fd/" .. tostring(above))
  if names == nil then return tostring(unlisted) end
  if st.uid ~= sys.geteuid() or #names > 0 then
    return "it is not the directory this process made"
  end
  local mode = st.mode & 0x1ff
  if mode ~= 0x1c9 then
    return ("its mode is %03o and not 711, so it is another directory, or the one above has a default ACL that "):format(mode) ..
      "changes it: point TMPDIR at a directory with none"
  end
  return ""
end

--- Creates an outer directory in `parent` owned by this process, and `tmp` inside it owned by `user`. Holds the outer
--- directory open as `held`'s `tmp_above`. The outer directory has its mode from creation, and what is at its name
--- when opened is not changed unless it is `fresh`. Returns the path of `tmp`, or nil and a reason. On failure,
--- leaves nothing behind except a directory moved before it was opened, which no descriptor names yet. Cleanup by
--- name removes only an empty directory.
local function own_tmp(parent: string, user: MappedUser, held: Held): string?, string
  local bytes, dry = sys.entropy(8)
  if bytes == nil then return nil, dry end
  local name = "cosmic-sandbox-" .. bytes:gsub(".", function(byte: string): string
    return ("%02x"):format(byte:byte()!)
  end)
  local outer = parent .. "/" .. name
  local within, closed = sys.open_dir(if parent == "" then "/" else parent end)
  if within == nil then return nil, parent .. ": " .. closed end
  local _ <close> = Defer.new(function()
    local _, _ = sys.close(within)
  end)
  local umask = sys.umask(0)
  local _ <close> = Defer.new(function()
    local _ = sys.umask(umask)
  end)
  local made, unmade = sys.mkdirat(within, name, 0x1c9)
  if not made then return nil, outer .. ": " .. unmade end
  local above, shut = sys.open_dir_at(within, name)
  local why = if above == nil then shut else fresh(above) end
  local ours = why == ""
  if above ~= nil and ours then
    local inner, uninner = sys.mkdirat(above, "tmp", 0x1c0)
    if inner then
      local given, ungiven = sys.lchown(tmp_in(above), user.uid, user.gid)
      if given then
        held.tmp_above = above
        return outer .. "/tmp", ""
      end
      why = ungiven
      local _, _ = sys.rmdirat(above, "tmp")
    else
      why = uninner
    end
  end
  if ours and above ~= nil then
    local _, _ = sys.remove_held(above, outer)
  else
    local _, _ = sys.rmdirat(within, name)
  end
  if above ~= nil then local _, _ = sys.close(above) end
  return nil, outer .. ": " .. why
end

--- Removes the `tmp` directory created by [`Hold.make_tmp`]. When `above` is not nil, removes `tmp` through `above`,
--- removes `above`'s own directory by its current name ([`sys.remove_held`]), and closes `above`.
function Hold.remove_tmp(tmp: string, above?: integer): (true) | (nil, Failure)
  if above == nil then return Fs.remove_tree(tmp) end
  local emptied, trouble = Fs.remove_tree(tmp_in(above))
  local removed, why, errno = sys.remove_held(above, Fs.dirname(tmp))
  -- One that something else removed meanwhile has no name left.
  local st, _ = sys.fstat(above)
  local gone = st ~= nil and st.nlink == 0
  local _, _ = sys.close(above)
  if emptied == nil then return nil, trouble end
  if not removed and not gone then return nil, Failure.of_errno(errno, why, Fs.dirname(tmp)) end
  return true
end

--- Resolves a bare program name on this process's PATH and returns its real path, so the granted path matches what
--- runs. Returns nil and a Failure if not found.
function Hold.found_program(name: string): (string) | (nil, Failure)
  local on_path, absent = Proc.find(name)
  -- The candidate named in the message, not as the path, so the step a caller adds comes before it.
  if on_path == nil then
    return nil, Failure.within(Failure.of_errno(absent.errno, absent.message), absent.path or name)
  end
  local real, real_trouble, errno = sys.realpath(on_path)
  if real == nil then return nil, Failure.within(Failure.of_errno(errno, real_trouble), on_path) end
  return real
end

--- Creates the temporary directory requested by a policy's `tmp`, grants it `rwc`, and sets TMPDIR unless
--- `keeps_tmpdir` preserves the policy's own TMPDIR. The path is always absolute regardless of TMPDIR because the
--- child may start in another directory. When the child runs as another user, that user owns the directory. Returns
--- "" on success, or an error message.
---
--- Symlinks above the directory are resolved before creation and not after, so the same path is granted, passed to
--- the child, and removed. When a root caller runs a program as another user, `tmp` lives inside a root-owned
--- directory (mode 0711) that this process holds open until [`Hold.remove_tmp`] removes it.
function Hold.make_tmp(held: Held): string
  local parent = Fs.temp_dir()
  local above, above_trouble = sys.realpath(parent)
  if above == nil then return "tmp: " .. parent .. ": " .. above_trouble end
  local within = if above == "/" then "" else above end
  local user = held.user
  local made: string? = nil
  local trouble = ""
  if user ~= nil then
    made, trouble = own_tmp(within, user, held)
  else
    local dir, why = sys.mkdtemp(within .. "/cosmic-sandbox-XXXXXX")
    made, trouble = dir, within .. ": " .. (why or "")
  end
  if made == nil then return "tmp: " .. trouble end
  local real: string = made
  held.tmp = real
  if held.seatbelt == true then
    -- The profile grants the directory through a parameter, left for this.
    local seatbelt = assert(held.sandbox.seatbelt)
    local parameters: mut {string: string} = { [assert(held.tmp_parameter)] = real }
    for name, value in pairs(seatbelt.parameters) do
      if parameters[name] == nil then parameters[name] = value end
    end
    held.sandbox = { ...held.sandbox, seatbelt = { ...seatbelt, parameters = parameters } }
  elseif held.page ~= nil then
    local paths = held.page.paths
    paths[#paths + 1] = { path = real, letters = "rwc" }
  else
    local grants: mut {raw_process.Grant} = {}
    for _, grant in ipairs(assert(held.sandbox.grants)) do
      grants[#grants + 1] = grant
    end
    grants[#grants + 1] = { path = real, access = "rwcn" }
    held.sandbox = { ...held.sandbox, grants = grants }
    local layer = held.layer
    if layer ~= nil then layer[#layer + 1] = { path = real, access = "rwc" } end
  end
  if not held.keeps_tmpdir then held.env["TMPDIR"] = real end
  return ""
end

--- Returns why a descriptor cannot be handed to a held program, or "" if all are allowed. A file opened with O_APPEND
--- is refused under every policy because the child can clear O_APPEND with fcntl or truncate the file with ftruncate
--- and write anywhere in it.
---
--- A `nest` child has stricter rules because it gives up Landlock, which otherwise stops a descriptor from reaching
--- outside itself. A directory descriptor exposes every file below and above it (/proc/self/fd/N/..). A regular file
--- opened read-only or write-only can be reopened through /proc/self/fd/N with the missing access if this process's
--- user has permission. Because the root holds no descriptor, directories and regular files not opened read-write are
--- refused by name. A pipe is allowed, and a program running as its owner may open the other end, as under any policy
--- ([`cosmic.child`]'s `fds`). Sockets, devices, and O_PATH descriptors are checked at start time by
--- `cosmic_whole_descriptor` in core/sandbox_rules.c.
---
--- `slots` matches `wire` in [`cosmic.child`]: it maps each child descriptor number to the descriptor to copy, and
--- numbers 0 to 2 absent from `slots` inherit this process's own.
function Hold.refused_descriptor(slots: {integer:integer}, nests: boolean): string
  local numbers: mut {integer} = {}
  for number, _ in pairs(slots) do
    numbers[#numbers + 1] = number
  end
  for number = 0, 2 do
    if slots[number] == nil then numbers[#numbers + 1] = number end
  end
  table.sort(numbers)
  for _, number in ipairs(numbers) do
    local fd = slots[number] or number
    local what = "descriptor " .. tostring(number) .. (if fd ~= number then " (this process's " .. tostring(fd) .. ")" else "" end)
    -- Every binding that takes a descriptor (including fstat) raises on descriptors the runtime retains for itself
    -- (its artifact and core, which a relaunch hands on). Any other error is raised again.
    local looked, st = pcall(function(): sys.Stat?
      local found, _ = sys.fstat(fd)
      return found
    end)
    if not looked and not tostring(st):find("retained", 1, true) then error(st, 0) end
    if not looked then
      if not nests then continue end
      return what .. " is one this runtime retains of its own (its artifact or core), which " ..
        "calls \"nest\" cannot hand a program: it is a file open for reading alone"
    end
    if st ~= nil and st.kind == "file" then
      local found, _ = sys.fd_status(fd)
      local flags = found or 0
      if (flags & sys.O_APPEND) ~= 0 and (flags & 3) ~= 0 then
        return what .. " is a file open for appending, which a held program may not hold: it could clear O_APPEND, " ..
          "or empty the file; pass a pipe, or run it with HeldRun.run (cosmic.sandbox.held_run), which pumps it"
      elseif nests and (flags & 3) ~= 2 then
        return what .. " is a file not open for reading and writing, which promises " ..
          "\"nest\" cannot hand a program: with Landlock given up, /proc/self/fd/" ..
          string.format("%d", number) .. " reopens it for what it was not opened for wherever its owner may; " ..
          "open it O_RDWR, pass a pipe, or run it with HeldRun.run (cosmic.sandbox.held_run), which pumps it"
      end
    elseif nests and st ~= nil and st.kind == "dir" then
      return what .. " is a directory, which calls \"nest\" cannot hand a program: " ..
        "with Landlock given up, /proc/self/fd/" .. string.format("%d", number) .. " opens every file beneath " ..
        "it and, by .., above it, and the root of its own holds no descriptor"
    end
  end
  return ""
end

--- The module run by the network relay process: the main of a sealed database ([`internal.cosmic.relay_main`]). This
--- module cannot require it because it and its dependencies start children through this module.
local RELAY_MAIN <const> = "internal.cosmic.relay_main"
Hold.RELAY_MAIN = RELAY_MAIN

--- The same for a policy with a `credential` grant.
local RELAY_CREDENTIAL_MAIN <const> = "internal.cosmic.relay_credential_main"
Hold.RELAY_CREDENTIAL_MAIN = RELAY_CREDENTIAL_MAIN

return Hold
