--- The checks and the parts of the hold of a start that [`cosmic.child`]'s `held_to` makes of a policy (its
--- `Sandbox` option): what a start may run and reach, the user it runs as, the cores it shares, the relay it holds,
--- and the scratch directory it is given. Use [`cosmic.child`]. Apart from it only to keep that module smaller.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Proc = require("cosmic.proc")
local type Rules = require("cosmic.sandbox")
local type Seatbelt = require("cosmic.sandbox.seatbelt")

-- The sandbox and relay modules are required where a start holds a child to a policy or serves it a relay (or asks
-- for a terminal on macOS), not here, so a program that starts children with no policy loads none of them.
local sys = require("cosmic.sys")
local type Tls = require("cosmic.tls")
local type TsStatus = require("cosmic.tailscale.node")
local type PageSandbox = require("cosmic.sandbox.page")
local type RelayConfig = require("internal.cosmic.relay_config")
local type raw_process = require("internal.cosmic.process")
local holders = require("internal.cosmic.holders")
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
  --- What spawn is handed to hold the child to it.
  mut sandbox: raw_process.Sandbox
  --- The temporary directory made for the child, "" for none: made by
  --- [`make_tmp`], the last step before the spawn.
  mut tmp: string
  --- Where `tmp` is in a directory of root's own ([`make_tmp`]), a descriptor of that directory; else nil.
  mut tmp_above?: integer
  --- Whether the policy asks for one: not under `isolate` file, whose
  --- /tmp is a tmpfs of the sandbox's own.
  wants_tmp: boolean
  --- Whether TMPDIR stays the one the policy's `set_env` names, in a
  --- directory it grants, and does not name `tmp`'s.
  keeps_tmpdir: boolean
  --- The grants the core of a cosmic child holds itself to at boot, the
  --- policy's without the start's `rx` on that core ([`layer_text`]), by
  --- the names the root binds them at under `isolate` file; nil for a host
  --- program, and under `nest`.
  layer?: mut {raw_process.Grant}
  --- Whether it promises `nest`, which no descriptor to a directory or to a
  --- file open for less than both may be handed to ([`refused_descriptor`]).
  nests: boolean
  --- The directory to start in, as a path the root of `isolate` file
  --- holds; nil to start in the caller's.
  cwd?: string
  --- The user and group the child runs as where this process is root,
  --- which a program of a policy never is ([`mapped_user`]); nil for this
  --- process's own. The directory `tmp` makes is given to them.
  user?: MappedUser
  --- The policy's limits where a cgroup of the child's own holds one
  --- ([`cosmic.child.cgroup`]), which the start makes; nil for no cgroup.
  cgroup_limits?: Rules.Limits
  --- `user`, where the child gives root up for it directly, in no
  --- namespace (spawn's `credentials`); nil where it is mapped into one.
  drop?: MappedUser
  --- The arguments to run with, where they are not the caller's: this
  --- program's relaunch ([`relaunch_of`]).
  argv?: {string}
  --- The descriptors the relaunch hands the child, by its number; nil for none.
  fds?: {integer:integer}
  --- Whether `sandbox` holds the child by Seatbelt, as on macOS, and not
  --- by Landlock and seccomp.
  seatbelt?: boolean
  --- In a web page, what its host is told to hold the child to ([`cosmic.sandbox.page`]); nil elsewhere.
  page?: PageSandbox.Plan
  --- Under Seatbelt, the profile's parameter that names `tmp`'s directory,
  --- which [`make_tmp`] sets; nil without `tmp`.
  tmp_parameter?: string
  --- The policy's `connect` targets, which the network relay serves; nil
  --- for a policy with none, which starts no relay.
  relay?: {string}
  --- The secrets the relay puts in; nil or empty for none.
  credentials?: {RelayConfig.Credential}
  --- The certificate the relay ends the program's TLS to their hosts
  --- with, and its key; given with them.
  mut pair?: Tls.Pair
  --- The status of the start's tailnet node, which its targets were
  --- resolved by and its routes are planned by; nil where it has none.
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

--- The most grants spawn takes (`GRANT_MAX` in core/sandbox.h, which is
--- `UNVEIL_MAX`: under `isolate` file each is a path the root unveils), the
--- temporary directory's included.
local MAX_GRANTS <const> = raw.UNVEIL_MAX

--- Whether `file` is `grant` or beneath it, both absolute. [`cosmic.sandbox.policy`]'s
--- `within` is not used in its place: a start with no policy loads this module
--- and not that one.
function Hold.beneath(file: string, grant: string): boolean
  if grant == "/" or file == grant then return true end
  return file:sub(1, #grant + 1) == grant .. "/"
end
local beneath = Hold.beneath

--- Why a start under `grants` cannot run the `files` a program needs to
--- start ([`Rules.loaders`], the program itself first), or "": a file
--- must be beneath a grant giving `r` and one giving `x`, which may be
--- one. A grant whose path does not exist is skipped, as spawn names
--- it.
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
      ", past the most a start takes, " .. tostring(most) .. "; grant a directory above them instead"
  end
  if require("cosmic.sandbox").nests(merged) and not file then
    return "calls \"nest\" needs isolate \"file\": the root of the program's own is what " ..
      "holds its files once Landlock's hold is given up, since the kernel refuses a mount to " ..
      "a process Landlock holds"
  end
  for _, grant in ipairs(Sandbox.paths(merged)) do
    if grant.from ~= nil and not file then
      return "grant \"" .. grant.path .. "\" has from, which needs isolate \"file\": the host's " ..
        "path is bound at that name in a root of the program's own"
    end
  end
  if (merged.limits or {}).processes ~= nil and not isolates(merged, "proc") and not file then
    return "limits.processes counts the processes of a user namespace of the sandbox's own, " ..
      "which isolate \"proc\" or \"file\" makes: add one"
  end
  if (merged.limits or {}).tmp_bytes ~= nil and not (file and setup.tmp == true) then
    return "limits.tmp_bytes is the size of a /tmp of the sandbox's own, which setup.tmp " ..
      "makes under isolate \"file\": add both"
  end
  for name, _ in pairs(setup.set_env_digests or {}) do
    return "set_env_digests \"" .. name .. "\" holds a digest, not the value to set; the " ..
      "policy cannot start a program"
  end
  return ""
end

--- `path` as a root holding it names it: unchanged where absolute, else
--- beneath `base`, which is absolute.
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

--- Whether `copy`, the core a child starts by, is a copy of this
--- process's own core ([`shared_core`]) that one of `grants` other than
--- `core_grant` gives `x` on by the file it copies; their names are from
--- `base` where it is given. False and why where this process's own core
--- has no real path; a grant whose path has none gives nothing, as spawn
--- skips it.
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

--- `merged` with its relative paths and caps named beneath the real path
--- of `cwd` (this process's own where nil) and merged again, so a cap and
--- a grant named one relative and one absolute hold each other; nil and
--- why where a cap cannot be held. A cap must name a directory or file
--- that is there by its real path, no link on the way: a bind and a rule
--- hold the file a name reaches, not the name. One beneath a grant that
--- gives more ([`Rules.live_caps`]) is held by a read-only bind over that
--- grant's, which needs `file`, the root of the program's own, and which
--- does not stop a connect to a socket there, so it may not cut a `u`.
function Hold.held_caps(merged: Rules.Policy, cwd: string?, file: boolean): Rules.Policy?, string
  local base, base_trouble = sys.realpath(cwd or ".")
  if base == nil then return nil, "cwd " .. (cwd or ".") .. ": " .. base_trouble end
  local joined, why = require("cosmic.sandbox").union(require("cosmic.sandbox").named(merged, base))
  if joined == nil then return nil, tostring(why) end
  -- A cap must be there by its real path, and a grant that reaches past
  -- one by a link would give what it takes back (cosmic.sandbox's
  -- `caps_unreached`, which Sandbox.restrict runs too).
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
        held.over .. ": Landlock cannot take a grant's letters back beneath it, and a read-only " ..
        "bind holds it in a root of the program's own; add isolate \"file\""
    end
  end
  local most = if file then MAX_ISOLATED_GRANTS else MAX_GRANTS end
  local held = #require("cosmic.sandbox").paths(joined) + #live
  if held > most then
    return nil, "grants: the policy holds " .. tostring(held) .. ", its caps' binds included, past " ..
      "the most a start takes, " .. tostring(most) .. "; grant a directory above them instead"
  end
  return joined, ""
end

--- `binds`, the root's binds of `merged`'s grants at the names `placed`,
--- and after them a read-only bind for each cap a grant above gives more
--- than ([`Rules.live_caps`]): over what that grant's bind shows at the
--- cap's name, and noexec where the cap leaves no `x`. The start binds a
--- shorter name before a longer (core/spawn.c), so each covers the grant it
--- lies under and is covered by a grant within the cap, and it holds the
--- directories between, so a program cannot move the cap's bind away from
--- its name. A cap where a grant is named itself needs none: the merge
--- (cosmic/sandbox/policy.tl) cut that grant's letters to the cap's.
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

--- What `isolate` file builds from a policy's grants, resolved against the
--- directory `base`: each grant's host path (its `from`, else itself) bound
--- at its name when that differs, writable where it may be written or
--- created in, and noexec where it is and may not be run; and the sandbox's
--- own /proc; `idmap` says which are mounted idmapped ([`reached_by`]).
--- With `nest`, which has no Landlock to refuse running a file, every grant
--- without `x` is noexec. `held` maps the real path of a file this
--- process holds open, and may have checked, to that descriptor: a grant
--- of that file at its own name is bound from the descriptor, so the root
--- shows what was opened, whatever the path names by the start. `own` holds
--- the grants the start adds for itself, by path: the directories above one
--- may be moved, as no policy names it. Nil and
--- why where a grant cannot be placed.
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

--- Why a `u` grant cannot be held under `isolate` file, or "". Below
--- Landlock ABI 9 nothing tells one unix socket of the root from another
--- (the filter allows AF_UNIX to the program whole, and a read-only bind
--- does not stop a connect), so the root alone holds: it may show no
--- directory of the host, which may hold sockets a host service put
--- there, and no socket but one granted `u`. The sandbox's own /tmp is
--- no grant and holds only what the program makes. A `u` grant beside a
--- directory grant waits on ABI 9, at which Landlock holds it, unless
--- `nest` gives Landlock up, which leaves the root alone to.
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
          "up: the granted socket cannot be told from another socket in the root, and the " ..
          "root holds every socket a granted directory holds. Grant the socket alone (and " ..
          "files), or leave nest out"
      end
      return "a `u` grant under isolate file needs Landlock ABI 9 beside " .. what .. " (" ..
        string.format("%q", grant.path) .. "): this kernel gives ABI " .. tostring(abi) ..
        ", where the granted socket cannot be told from another socket in the root, and " ..
        "the root holds every socket a granted directory holds. Grant the socket alone " ..
        "(and files, and `tmp`), or run a kernel with ABI 9"
    end
  end
  return ""
end

--- Why a grant cannot be held by the root alone, which is all that holds
--- a program's files once `nest` gives up Landlock, or "". The root has a
--- bind that is writable or not and, where it is not given `x`, noexec:
--- it cannot tell writing a file from making or removing one in a
--- directory, nor running a file from reading it, as Landlock's `w` and
--- `c`, `x` and `r` do. So a directory granted one of `w` and `c` without
--- the other, a file granted `c` without `w`, and a grant of `x` without
--- `r` are refused, naming the letters to add.
function Hold.nest_unheld(merged: Rules.Policy, base: string): string
  for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
    local letters = grant.letters
    local what = "grant " .. string.format("%q", grant.path) .. " (" .. letters .. ")"
    local st, _ = sys.stat(named(grant.from or grant.path, base))
    local directory = st ~= nil and st.kind == "dir"
    if lettered(letters, "x") and not lettered(letters, "r") then
      return what .. " runs files it cannot read, which a root cannot hold once \"nest\" gives " ..
        "up Landlock: add `r`"
    elseif lettered(letters, "c") and not lettered(letters, "w") then
      return what .. " creates what it cannot write, which a root cannot hold once \"nest\" gives " ..
        "up Landlock: add `w`"
    elseif directory and lettered(letters, "w") and not lettered(letters, "c") then
      return what .. " writes files but makes and removes none, which a root cannot hold once " ..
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

--- What a process's pid is multiplied by to make a sandbox's serial
--- ([`Sandbox.user_id`]): an odd number, so processes whose pids are
--- near differ in it.
local PID_SPREAD <const> = 2481

--- The sandboxes this process has given a user: the part of the serial
--- that makes two of its own differ.
local sandbox_serial: integer = 0

--- The user this process runs as, which a program of a policy is not to
--- be where it is root: the effective user.
local function effective_user(): integer
  return sys.geteuid()
end

--- The group this process runs as, which a caller that is not root may
--- name as its program's, and which a root caller's namespace maps beside
--- its program's: the effective group.
function Hold.effective_group(): integer
  return sys.getegid()
end
local effective_group = Hold.effective_group

--- The user and group a program runs as where this process is root,
--- which a program of a policy never is: nil with no reason where this
--- process is not root (the program then runs as it does, mapped as itself
--- in a user namespace of its own), and nil and why where `merged` names
--- another `user` or `group` than its own then; where it is root and may,
--- `merged`'s `user` and `group`, or else a user of its own from
--- [`Sandbox.user_id`]'s pool; nil and why where it is root but may not
--- run its program as one -- it needs CAP_SETUID and CAP_SETGID, and, where
--- `namespaced` (the start makes a namespace, which the user is mapped
--- into from outside), CAP_SETFCAP too; and a user namespace that maps the
--- user.
function Hold.mapped_user(merged: Rules.Policy, namespaced: boolean): MappedUser?, string
  local Sandbox = require("cosmic.sandbox")
  local setup = merged.setup or {}
  local platform, _, _ = raw.sandbox_platform()
  local own = effective_user()
  if not platform and own == 0 then
    local merged_user = setup.user
    if merged_user ~= nil then
      return nil, "user " .. tostring(merged_user) .. ": a program runs as a user of the policy's only " ..
        "where it is sandboxed, on Linux"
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
        ": only a root caller chooses the user its program runs as, and this process is user " ..
        tostring(own) .. ", group " .. tostring(group) .. ", which its program runs as: name that or none"
    end
    return nil, ""
  end
  -- A start that makes no namespace gives root up for its user directly,
  -- mapping nothing, so it asks no CAP_SETFCAP, which a container may leave out.
  local mayed, _, _ = raw.may_map_ids(namespaced)
  if not mayed and namespaced then
    return nil, "this process is root, and a program of a policy never runs as root: it runs " ..
      "as a user of its own, mapped into its user namespace from outside, which needs " ..
      "CAP_SETUID, CAP_SETGID and CAP_SETFCAP in effect here (a container may leave out " ..
      "CAP_SETFCAP: add it, start from another user, or use a policy that makes no namespace)"
  elseif not mayed then
    return nil, "this process is root, and a program of a policy never runs as root: it gives " ..
      "root up for a user of its own, which needs CAP_SETUID and CAP_SETGID in effect here: " ..
      "add them, or start from another user"
  end
  local uid_map, _ = Fs.read("/proc/self/uid_map")
  local gid_map, _ = Fs.read("/proc/self/gid_map")
  if uid_map == nil or gid_map == nil then
    return nil, "this process's user and group maps cannot be read, so the user a program " ..
      "of a policy runs as (never root) cannot be chosen: /proc/self/uid_map"
  end
  local user = setup.user
  if user ~= nil then
    local group = setup.group or user
    if not Sandbox.maps_id(uid_map, user) or not Sandbox.maps_id(gid_map, group) then
      return nil, "user " .. tostring(user) .. " and group " .. tostring(group) .. ": this " ..
        "process's user namespace does not map both, so its program cannot run as them"
    end
    if Sandbox.in_pool(uid_map, gid_map, user) or Sandbox.in_pool(uid_map, gid_map, group) then
      return nil, "user " .. tostring(user) .. " and group " .. tostring(group) .. ": one is of the pool a " ..
        "root caller's sandboxes are each given a user from, which a concurrent one may be " ..
        "given: name one outside it"
    end
    return { uid = user, gid = group }, ""
  end
  sandbox_serial = sandbox_serial + 1
  local id, why = Sandbox.user_id(uid_map, gid_map, sys.getpid() * PID_SPREAD + sandbox_serial)
  if id == nil then return nil, tostring(why) end
  return { uid = id, gid = id }, ""
end

--- How a root caller's refusal of a grant it could use as another user
--- ends: a caller that is not root runs its program as itself, with its own
--- access, so a grant of that caller's own files needs no change of mode.
local OR_NOT_ROOT <const> = "; or start the sandbox as a user other than root, whose program " ..
  "runs as that user and reaches what that user may"

--- Whether every directory above `path`, an absolute real path, may be
--- searched by `user`, the user of a root caller's sandbox, as it must to
--- reach it in the host's own tree: "" or the directory that may not.
--- `searched` holds the directories earlier climbs for this user passed,
--- where this one stops, and takes those it passes. A climb that is refused
--- has marked the directories beneath the one it names, so `searched` is of
--- no use after a refusal.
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

--- Which of `merged`'s grants `user`, the user of a root caller's sandbox,
--- can use only as their owner can ([`Sandbox.reach`]): those are mounted idmapped, so that user is the
--- owner, where `file` gives the sandbox a root of its own to mount them
--- in. Nil, and why, where one cannot be used either way, or, without
--- `file`, only as its owner can, which only that mount gives; naming it
--- and what to do. Without `file` every directory above a grant must also
--- be searchable by that user, and so must `base`, the directory the
--- program starts in, and, for `tmp`, TMPDIR's; under it the root is built without walking to a
--- grant. A grant that does not exist is left for the start's own report.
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
    -- stat follows links as realpath does; the real path is read only
    -- where it is said or walked, not for each of thousands of grants.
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
        -- The mount shows the grant's owner as the program's user, and so
        -- cannot show that user's own files as its own too: a user
        -- namespace's map takes each outside id once. They show as the
        -- owner's instead (core/sandbox_root.c's swapped_map), which a
        -- policy's `user` reaches by their mode for everyone (and for the
        -- group, where it is the owner's).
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

--- Where a root caller's programs run this program's core from: a
--- directory of root's, 0755, whose copies of the core are 0555 -- every
--- user may run one, and no one but root may write or swap one. It is in
--- /run, which every user may search and only root may write, as root's
--- own cache (in its home) is not searched and /tmp is written by all.
local SHARED_CORES <const> = "/run/cosmic-sandbox-cores"

--- How long a copy of a core in [`SHARED_CORES`] lives after the last
--- start that ran it: a host's root leaves one for each core it runs
--- this program under, about 25 MB each, which would otherwise last
--- until a reboot clears /run. The age is by the wall clock, so a clock
--- set forward by more than this makes every copy no process runs stale.
local UNUSED_S <const> = 30 * 24 * 3600

--- Removes from `dir` each copy of a core (a regular file named
--- `core-...`) but `keep` that no start dated for thirty days before
--- `now`, in seconds, and that no process `procs` (/proc) shows runs
--- ([`internal.cosmic.holders`]): a child of a root caller's start runs
--- its copy again by path, and Landlock holds its grant to that inode,
--- so a copy a live process runs is kept however old its date, and every
--- copy where `procs` shows no process. A process in a pid namespace
--- `procs` does not show is not seen. It also removes the staged copies
--- of starts that died, by their staged name or the name [`Fs.write`]
--- writes it under first. It is what [`shared_core`] calls under its
--- lock, where every start dates the copy it runs and stages its copy.
--- Nothing else in `dir` is touched -- no link, no
--- directory -- and nothing here fails a start: what cannot be removed
--- stays. Returns the names it removed.
function Hold.retire_copies(dir: string, keep: string, now: integer, procs: string): {string}
  local removed: mut {string} = {}
  --- Whether no process runs the copy at `path`, as far as can be told. Asked anew for each old copy, of which there
  --- are few.
  local function free(path: string): boolean
    local running = holders.programs(procs)
    return running ~= nil and holders.holder_of(path, running) == nil
  end
  local names, _ = Fs.list(dir)
  for _, name in ipairs(names or {}) do
    -- A start stages under the lock this runs under, so a staged name left is a dead start's.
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

--- Whether `st` is a directory of root's that no one else may write.
local function roots_alone(st: sys.Stat?): boolean
  return st ~= nil and st.kind == "dir" and st.uid == 0 and (st.mode & 0x12) == 0
end

--- `core`, this program's core, where the user of a root caller's program
--- may run it: a copy in [`SHARED_CORES`], made once per core under a lock
--- there, so concurrent starts take one copy and none replaces another's.
--- Startup hashes it against the artifact's digest every start, as no
--- stamp is left beside it. Each start dates its copy's modification time,
--- failing where it cannot, and retires the others no start dated for
--- thirty days and no process runs ([`Hold.retire_copies`]), both under
--- the lock, so a copy a start of this version has just dated is not
--- removed before that start runs it. A start of a version before these
--- dates leaves its copy undated, and the moment between its lock's
--- release and its run is open to a pass. The copy's path, or nil and why.
local function shared_core(core: string): string?, string
  local name = core:match("([^/]+)$")
  if name == nil or not name:find("^core%-") then
    return nil, core .. " is not a cached core of this program"
  end
  local parent = Fs.dirname(SHARED_CORES)
  local up, _ = sys.lstat(parent)
  if not roots_alone(up) then
    return nil, parent .. " is not a directory of root's that only root may write, where " ..
      "the copy of this program's core a root caller's program runs is kept"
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
    return nil, SHARED_CORES .. " is not a directory of root's, mode 0755: remove it, and the " ..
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
      failure = copy .. ": dating its use: " .. date_trouble
    end
  end
  local _, _ = sys.close(lock)
  -- mutation: race: only a read, a write or a dating of root's copy that fails reaches it
  if failure ~= "" then return nil, failure end
  return copy, ""
end

--- The descriptor open on each shared copy of the core, by its path: one
--- serves every start, as [`Proc.relaunch`]'s does; a spawn hands a child
--- only the descriptors it names.
local shared_fds: mut {string:integer} = {}

--- The child descriptor a database start is handed its database as, and
--- the variable that names it (core/startup.h).
local DATABASE_SLOT <const>: integer = 253
local DATABASE_FD_NAME <const>: string = "COSMIC_PORTABLE_DATABASE_FD"

--- The database files this process holds open for the starts it hands them
--- to, by real path: one descriptor each, which a start copies when it is
--- made. It is opened again where its path now names another file.
local database_fds: mut {string:integer} = {}

--- A descriptor open on the file at `real`, the real path of a policy's
--- database, for [`Hold.relaunch_of`] to hand the child that runs on it.
--- The child reads this descriptor and never opens the path, so the file
--- [`Hold.database_holds`] hashed through it is the file that runs. Nil and
--- why where the file cannot be opened.
---
--- The descriptor is opened by this process, so a root parent's is open
--- with root's reach, and the child, which runs as the mapped user,
--- reads the file through it whatever the file's mode
--- says of that user: as it reads the artifact and core descriptors a
--- relaunch hands it ([`Hold.relaunch_of`]). The policy's `database` names
--- the file, so the parent hands only what the policy grants. A policy
--- with no `database` that runs this program, itself a core on a
--- database, hands the child that core's own descriptor on the database
--- ([`Proc.relaunch`]), read the same way: the child runs the program the
--- parent runs.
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

--- How a policy's program that is this program starts: by a relaunch of
--- its core ([`Proc.relaunch`]), past the launcher, which would fork and
--- unpack a core into a cache the policy does not give it. `user` is the
--- user a root caller's program runs as, which runs a copy of the core it
--- may run ([`shared_core`]); nil for this process's own. With a
--- `database`, the result is the split shape, the core on that file
--- (`core --database <real path>`), whatever this process runs on, handed
--- (where `hand` is true: the policy names the database's digest) the
--- database as an open descriptor ([`Hold.database_fd`]) that its
--- start reads in place of opening the path again; a core already run against a database
--- relaunches so too, on its own. Nil and "" where this program has no
--- core to start past its own start (a host program), or nil and why.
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
  -- The copy may have been removed and made again since it was opened
  -- (a /run cleared, a hand): the descriptor handed on must be the file
  -- the child runs, which its startup holds it to.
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

--- `found`, a portable relaunch, started by path: no descriptor handed,
--- and none named, so its startup opens the artifact `--artifact` names
--- and the core it runs as itself.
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

--- `found`, a database start, without the descriptor it hands the
--- database, as a `nest` start must be ([`cosmic.child`]: it hands no
--- descriptor, which could be opened again for writing through
--- /proc/self/fd), and the descriptor it handed, or nil for none: its root
--- binds the database read-only from that descriptor ([`Hold.root_of`]),
--- so the path the start opens there is the file this process holds.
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

--- The hexadecimal SHA-256 of what the descriptor `fd` holds, read from
--- offset 0 a chunk at a time, or nil and why.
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

--- Whether the database a policy's program runs on, a `found` database
--- start ([`Hold.relaunch_of`]), is the one `database` names: true where it
--- hashes to the policy's `sha256`, or where the policy holds none;
--- otherwise false and why. Where `found` hands the database as a
--- descriptor the hash is of what that descriptor holds, which the start
--- reads and never opens by path again; so too of `bound`, the descriptor
--- a `nest` start's root binds the database from; else of the file at
--- its path.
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

--- This program's own file's real path ([`Proc.executable`]) where `name`,
--- a policy's program as the caller names it, from `cwd` (this process's
--- own where nil), is it; nil for any other program.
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

--- The path of the first of `grants` that reaches `file`, a real path
--- (the grant is at it or above it, where it is a directory), as the
--- grant names it; "" for none. A relative grant is from `base`, this
--- process's own directory where nil; one with `from` reaches what `from`
--- names. A guard against a policy that grants the file by accident: a
--- hard link, a copy or a bind-mounted view of it elsewhere in a granted
--- directory still reads the program, so it does not hold against a
--- policy author who means to reach it.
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

--- The `processes` limit a start sets, as RLIMIT_NPROC, or nil for none,
--- and why not: the policy's own, or [`DEFAULT_PROCESSES`] under `isolate`,
--- both held by the kernel's count of the processes and threads of the
--- sandbox's user namespace, which only a kernel from Linux 5.17 keeps
--- apart from its creator's (an older one's counts every process of the
--- user the namespace was made by, so a limit would hold the caller's
--- other processes too). The default is dropped where the kernel is
--- older, and a limit the policy names fails there; either is lowered
--- to this process's hard limit if that is lower, but only the default
--- may be: a limit the policy names above it fails.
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

--- Why a policy with `connect` may not have the environment it names, or
--- "": the proxy variables the relay sets are not the policy's to set.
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

--- Whether a program of `merged` may be started on macOS as the policy
--- says: "" or why not ([`Seatbelt.credentials_unmet`], told this process's
--- ids). Seatbelt holds a program but changes no user or group, and the core
--- carries credentials on Linux alone, so the program runs as this process
--- does.
--- TODO: run the program as the policy's `user` and `group`, and drop root,
--- once core/sandbox_root.c carries credentials outside Linux (#2852).
function Hold.seatbelt_credentials(merged: Rules.Policy): string
  return require("cosmic.sandbox.seatbelt").credentials_unmet(merged, effective_user(), effective_group())
end

--- `p` with `extra` grants beside its own, every other field as it is:
--- the policy a profile is compiled from once the start grants its
--- program's start files, unmerged, as [`Seatbelt.compile`] takes it.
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

--- Points the program of `held`, held by Seatbelt, at its relay, which
--- serves at `port` of the host's loopback behind `token`: its profile is
--- compiled again to reach that port, and its environment names it. "" or
--- why not.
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

--- `grants` as the core reads them at boot (core/sandbox_rules.c's
--- `cosmic_boot_layer_apply`): each "<letters> <length>:<path>" and a
--- newline, so a path may hold any byte but NUL.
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

--- Makes a directory in `parent` that stays this process's own, and in it `tmp`, which is given to `user`. The first
--- is held open as `held`'s `tmp_above`. It has its mode from the start, and what is at its name by the time it is
--- opened is not changed unless it is `fresh`. The path of `tmp`, or nil and why, with nothing left but a directory that was
--- moved before it was opened, which no descriptor names yet: by its name only an empty directory is removed.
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

--- Removes what [`Hold.make_tmp`] made: the directory `tmp`, through `above` where it is not nil, and `above`'s own,
--- by the name it has now ([`sys.remove_held`]). `above` is closed.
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

--- The real path of the program a bare name runs, found on this process's
--- PATH, so that what is granted is what runs. Nil and why where none is.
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

--- Makes the temporary directory a policy's `tmp` asks for, as an absolute
--- path whatever TMPDIR is (the child may start in another directory),
--- grants it `rwc` and names it in TMPDIR, unless the policy's own TMPDIR
--- stays (`keeps_tmpdir`); it is the child's user's,
--- where that is not this process's. "" or why not.
--- The links above it are followed before it is made, and none after: its
--- name is the one it is granted, given and removed by.
--- A root caller's program runs as another user: its directory is `tmp` in one
--- that stays root's (0711), which this process holds open and reaches it by
--- until it is removed ([`Hold.remove_tmp`]).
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

--- Why a descriptor the child would get cannot be handed to a held program, or
--- "". A file open for appending is refused under every policy: it lets a
--- program write anywhere in the file, since nothing keeps a program from
--- clearing O_APPEND (fcntl) or from emptying the file (ftruncate).
---
--- A `nest` child is refused more. Landlock, given up there, is what stopped a descriptor
--- reaching past itself: a directory is a way to every file beneath and
--- above it (/proc/self/fd/N/..), and a regular file opened read-only or
--- write-only is reopened through /proc/self/fd/N for what it was not
--- opened for, where its owner (this process's user) may. The root holds no
--- descriptor. So a directory, or a regular file not open for both, is
--- refused, naming it. A pipe is handed, and a program that
--- runs as its owner may open its other end, as under every policy ([`cosmic.child`]'s
--- `fds`). A socket, a device and any descriptor opened with O_PATH are judged by the start itself (core/sandbox_rules.c's `cosmic_whole_descriptor`).
---
--- `slots` is `wire` in [`cosmic.child`]'s: the descriptor each child number copies, and
--- 0 to 2 not in it are this process's own.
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
    -- The descriptors the runtime retains of its own (its artifact and core,
    -- which a relaunch hands on) are refused to every binding that takes a
    -- descriptor, a stat included, by raising; any other raise is rethrown.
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

--- The module the network relay's process runs: the main of a database
--- sealed for it ([`internal.cosmic.relay_main`]), which this module cannot require
--- (it and what it requires start children through this one).
local RELAY_MAIN <const> = "internal.cosmic.relay_main"
Hold.RELAY_MAIN = RELAY_MAIN

--- The same for a policy with a `credential` grant.
local RELAY_CREDENTIAL_MAIN <const> = "internal.cosmic.relay_credential_main"
Hold.RELAY_CREDENTIAL_MAIN = RELAY_CREDENTIAL_MAIN

return Hold
