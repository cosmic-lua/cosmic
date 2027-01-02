--- What a policy makes of a start of [`cosmic.child`], on Linux, on macOS and in a web page: the program, the sandbox,
--- the environment and the user.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local type RelayConfig = require("internal.cosmic.relay_config")
local type Rules = require("cosmic.sandbox")
local type TsStatus = require("cosmic.tailscale.node")
local sys = require("cosmic.sys")
local type raw_process = require("internal.cosmic.process")
local raw = require("internal.cosmic.process")
local Hold = require("cosmic.child.hold")
local type Held = Hold.Held
local type MappedUser = Hold.MappedUser
--- The most grants spawn takes, as cosmic/child/hold.tl counts them.
local MAX_GRANTS <const> = raw.UNVEIL_MAX
local beneath = Hold.beneath
local by_path = Hold.by_path
local without_database_fd = Hold.without_database_fd
local database_holds = Hold.database_holds
local effective_group = Hold.effective_group
local copies_granted_core = Hold.copies_granted_core
local isolated_unix = Hold.isolated_unix
local isolates = Hold.isolates
local lettered = Hold.lettered
local mapped_user = Hold.mapped_user
local named = Hold.named
local nest_unheld = Hold.nest_unheld
local process_limit = Hold.process_limit
local reached_by = Hold.reached_by
local reaching = Hold.reaching
local relaunch_of = Hold.relaunch_of
local reserved_by_relay = Hold.reserved_by_relay
local root_of = Hold.root_of
local seatbelt_credentials = Hold.seatbelt_credentials
local this_program = Hold.this_program
local ungranted = Hold.ungranted
local unix_unheld = Hold.unix_unheld
local unmet = Hold.unmet
local held_caps = Hold.held_caps
local with_grants = Hold.with_grants
local ChildOptions = require("cosmic.child.options")
local ChildWiring = require("cosmic.child.wiring")
local type Options = ChildOptions.Options
local type Pty = ChildWiring.Pty

--- A path placed in a root, and whether it shows the host's file. Nil for the root's own empty /tmp, which holds only
--- what is placed or linked beneath it.
local record Placed
  at: string
  host: boolean?
end

--- What [`tailnet_merged`] makes.
local record Resolved
  --- The policy, its tailnet targets resolved.
  merged: Rules.Policy
  --- The status of `opts.tailnet`'s node used to resolve the targets. Nil when the start has no node or makes no
  --- connections.
  status?: TsStatus.Status
end

--- Prepares the relaunch `given` for [`held_to`] under `nest`, or returns `given` unchanged when `nest` is false. A
--- core on a database starts without descriptors so `nest` can run it. The root binds the core and database read-only
--- (no `w` or `c`), and when the child creates its own user namespace the kernel locks those binds
--- (MNT_LOCK_READONLY, MNT_LOCKED). The database is bound from the descriptor the start would have passed (this
--- process's own on a relaunch) or from one opened here ([`Hold.database_fd`]), never by reopening the path, so the
--- child gets the exact file this process holds and hashed. A portable artifact normally passes its artifact and core
--- as descriptors, which [`Hold.refused_descriptor`] must refuse because a read-only descriptor can be reopened for
--- writing through /proc/self/fd by its owner. Under `nest`, no descriptors are passed; startup opens the artifact by
--- path and the core by itself (core/startup.c's [`by_path`]) inside the root, which binds both read-only and locks
--- them like a database. `bound` is the database's descriptor, and `merged` is `policy` with the grant for an
--- artifact opened by path. Returns nil and a Failure if the relaunch cannot be prepared.
local record NestRelaunch
  found: Proc.Relaunch?
  bound: integer?
  merged: Rules.Policy
end

--- Resolves the program that [`held_to`] runs for `argv`, or the relaunch's core when `relaunch` is given. A bare
--- name is looked up on this process's PATH and runs by its real path, so the granted path matches what runs. A name
--- with a slash runs as written (keeping a virtual environment's interpreter link prefix), while grants apply to the
--- real path that the kernel opens. Under `isolate` file, a name with a slash runs as written when the root shows the
--- same file there ([`root_shows`]), and otherwise runs by its real path. `link_name` and `link_real` hold the slash
--- name and its real path when they differ under `isolate` file. Returns nil and a Failure if the program cannot be
--- found.
local record Program
  path: string
  link_name: string?
  link_real: string
end

local record ChildPlan
  type Held = Held
  type Options = Options
  type Pty = Pty
end

--- Returns nil and a [`Failure`] for a refused sandbox plan (`sandbox: why`), where `why` comes from a policy check.
local function unplanned(why: string): nil, Failure
  return nil, Failure.new("sandbox: " .. why)
end

--- The [`Failure`] for a policy that no host can start (`sandbox: policy: why`), where `why` says which field
--- conflicts with the others ([`Hold.unmet`]). It matches the format of an unresolved policy so a caller can tell a
--- policy fault from a host fault. Why a start with routes and no relay fails: nothing asks for them.
local UNRELAYED_ROUTES <const> = "routes are given, but the policy grants no connect, so no relay asks for them: " ..
  "grant each routed target"
--- The same for a start with [`Child.Options.ask_connect`].
local UNRELAYED_ASK <const> = "ask_connect is given, but the policy grants no connect, so no relay asks: grant a target"

local function unfit(why: string): nil, Failure
  return nil, Failure.new("sandbox: policy: " .. why)
end

--- Returns whether a start may grant `rx` to `file` (a file a host program needs to start) when no grant covers it.
--- Only a regular file that the policy cannot change or replace qualifies. A file covered by a `w` or `c` grant could
--- be rewritten after start and then executed, so it needs its own `x` grant. The same applies to a file at a path
--- remapped by a `from` grant. A file under /tmp where `tmp` creates the sandbox's own /tmp needs no special rule: it
--- is bound over that tmpfs and the rule applies only to its inode, so a new file at that name gets no `x`.
local function startable(file: string, grants: {Rules.Path}, cwd?: string): boolean
  local st, _ = sys.stat(file)
  if st == nil or st.kind ~= "file" then return false end
  for _, grant in ipairs(grants) do
    local at = grant.path
    if cwd ~= nil and at:sub(1, 1) ~= "/" then at = cwd .. "/" .. at end
    if grant.from ~= nil then
      if beneath(file, at) then return false end
    elseif lettered(grant.letters, "w") or lettered(grant.letters, "c") then
      local real, _ = sys.realpath(at)
      if beneath(file, real or at) then return false end
    end
  end
  return true
end

--- Returns whether a root of `grants` includes the directory `base`. It does when a grant is at `base`, beneath it
--- (which makes its parent directories), or above it.
local function holds_place(grants: {Rules.Path}, base: string): boolean
  for _, grant in ipairs(grants) do
    local name = named(grant.path, base)
    -- A grant without `from` is placed at its resolved path.
    if grant.from == nil then
      local real, _ = sys.realpath(name)
      if real ~= nil then name = real end
    end
    if beneath(base, name) or beneath(name, base) then return true end
  end
  return false
end

--- Returns what `p` sets up for its program: its `setup`, or none.
function ChildPlan.setup_of(p: Rules.Policy): Rules.Setup
  return p.setup or {}
end

--- The maximum number of links followed in a path, matching the kernel's MAXSYMLINKS.
local MAX_LINKS <const> = 40

--- The places a root makes no link at: its own /tmp, /proc and
--- /dev links into /proc (the core's `unmirrored`, which also skips
--- every place beneath /proc).
local OWN_PLACES <const>: {string:boolean} = { ["/tmp"] = true, ["/dev/fd"] = true,
  ["/dev/stdin"] = true, ["/dev/stdout"] = true, ["/dev/stderr"] = true, ["/proc"] = true }

--- Whether `bind` is the root's own /proc, a procfs made there and not
--- the host's (core/sandbox_root.c's `place_proc`).
function ChildPlan.own_proc(bind: raw_process.Bind): boolean
  return bind.path == "/proc" and bind.at == nil
end

--- Returns the links that `root` makes, mapping each link path to its target, matching the core's [`host_links`].
--- `resolved` maps each bind's path to its real path. Each link along a bind's path is made at its host path,
--- pointing to its resolved target, so the path resolves as on the host. The walk stops at a link the root does not
--- mirror (one of the root's own places, one in procfs, or one that a bind's `at` is at or beneath) or after 40
--- links. When it stops, the path followed so far is linked to the bind's real path. Returns nil if a link along the
--- way does not resolve, which fails the start.
local function host_links(root: raw_process.Unveil, resolved: {string:string}): {string:string}?
  local function holds_an_at(place: string): boolean
    for _, bind in ipairs(root.binds) do
      if bind.at ~= nil and beneath(bind.at, place) then return true end
    end
    return false
  end
  local links: mut {string:string} = {}
  for _, bind in ipairs(root.binds) do
    local real = resolved[bind.path]
    if bind.at == nil and real ~= nil then
      local current = bind.path
      local whole = true
      for _ = 1, MAX_LINKS do
        local place: string? = nil
        local prefix = ""
        for part in current:gmatch("[^/]+") do
          prefix = prefix .. "/" .. part
          local st, _ = sys.lstat(prefix)
          if st ~= nil and st.kind == "link" then
            place = prefix
            break
          end
        end
        if place == nil then
          whole = current ~= real
          break
        end
        if OWN_PLACES[place] == true or place:sub(1, 6) == "/proc/" or holds_an_at(place) then
          break
        end
        local led, _ = sys.realpath(place)
        if led == nil then return nil end
        if links[place] == nil then links[place] = led end
        local rest = current:sub(#place + 1)
        current = (if led == "/" and rest ~= "" then "" else led end) .. rest
      end
      if whole and links[current] == nil then links[current] = real end
    end
  end
  return links
end

--- Returns whether `root` shows the host file `real` at `name`, so a program reached through a link (such as a
--- virtual environment's interpreter) can run by its link name. Every link along the way must be either the host's
--- (in a bind at its real path) or one the root makes ([`host_links`]). A bind at another path, the sandbox's own
--- /proc, or a path missing from the root does not show the host file. Under the root's own /tmp, only paths bound or
--- linked beneath it show the host's files.
local function root_shows(root: raw_process.Unveil, name: string, real: string): boolean
  local placed: mut {Placed} = { { at = "/proc", host = false } }
  if root.tmp ~= nil then placed[#placed + 1] = { at = "/tmp", host = nil } end
  local resolved: mut {string:string} = {}
  for _, bind in ipairs(root.binds) do
    if bind.at ~= nil then
      placed[#placed + 1] = { at = bind.at, host = false }
    elseif not ChildPlan.own_proc(bind) then
      local bound, _ = sys.realpath(bind.path)
      if bound == nil then return false end
      placed[#placed + 1] = { at = bound, host = true }
      resolved[bind.path] = bound
    end
  end
  local links = host_links(root, resolved)
  if links == nil then return false end
  -- Returns the `host` status of the longest placed path containing `at`. When two entries have the same path, the
  -- later one wins because the root mounts it over the earlier one.
  local function shown(at: string): boolean?
    local longest = -1
    local host: boolean?
    for _, place in ipairs(placed) do
      if beneath(at, place.at) and #place.at >= longest then
        longest, host = #place.at, place.host
      end
    end
    return host
  end
  -- Returns whether any placed path or link is strictly beneath `at`, meaning the root creates `at` as a directory.
  local function above(at: string): boolean
    for _, place in ipairs(placed) do
      if place.at ~= at and beneath(place.at, at) then return true end
    end
    for link, _ in pairs(links) do
      if link ~= at and beneath(link, at) then return true end
    end
    return false
  end
  local rest: mut {string} = {}
  for part in name:gmatch("[^/]+") do
    rest[#rest + 1] = part
  end
  local at = ""
  local followed = 0
  while #rest > 0 do
    local part = assert(table.remove(rest, 1), "a part is left")
    if part == ".." then
      at = at:match("^(.*)/[^/]*$") or ""
    elseif part ~= "." then
      local here = at .. "/" .. part
      local host = shown(here)
      if host == false then return false end
      local points: string?
      if host == true then
        local st, _ = sys.lstat(here)
        if st == nil then return false end
        if st.kind == "link" then
          local read, _ = sys.readlink(here)
          if read == nil then return false end
          points = read
        end
      elseif links[here] ~= nil and not above(here) then
        -- A path with a placed path beneath it becomes a directory in the root, so no link is made there
        -- (core/sandbox_root.c's make_link).
        points = links[here]
      elseif not above(here) then
        return false
      end
      if points ~= nil then
        followed = followed + 1
        if followed > MAX_LINKS then return false end
        local spliced: mut {string} = {}
        for piece in points:gmatch("[^/]+") do
          spliced[#spliced + 1] = piece
        end
        for _, left in ipairs(rest) do
          spliced[#spliced + 1] = left
        end
        rest = spliced
        if points:sub(1, 1) == "/" then at = "" end
      else
        at = here
      end
    end
  end
  return (if at == "" then "/" else at end) == real
end

--- Returns the core relaunch from [`relaunch_of`] when the policy's program is this program or runs on a `database`,
--- false for any other program, or nil and a Failure. For a `database`, this program's own file must be outside the
--- child's reach because it holds modules the database leaves out. `user` is passed to [`relaunch_of`], `base` is the
--- directory grants are relative to, and `reach` lists the host's grants that must not reach this program's own file
--- (Landlock's profiles differ from Seatbelt's).
local function core_of(argv: {string}, opts: Options, merged: Rules.Policy, user: MappedUser?,
                       base: string?, reach: {Rules.Path}): (Proc.Relaunch | false) | (nil, Failure)
  local setup = merged.setup or {}
  local named_database = setup.database
  local database = if named_database ~= nil then named_database.path else nil end
  local program: string?
  if database ~= nil then
    program = this_program(argv[1]!, opts.cwd)
    if program == nil then
      return unplanned("database " .. database .. ": a program runs on a database only " ..
          "where it is this program's core, and " .. argv[1]! .. " is not this program")
    end
  elseif this_program(argv[1]!, opts.cwd) == nil then
    return false
  end
  local found, relaunch_trouble = relaunch_of(user, database, named_database ~= nil and named_database.sha256 ~= nil)
  if found == nil and relaunch_trouble ~= "" then return unplanned(relaunch_trouble) end
  if found == nil and database ~= nil then
    return unplanned("database " .. database .. ": this program is a host program, " ..
        "which has no core to start on a database")
  end
  if found ~= nil and database ~= nil and program ~= nil then
    -- A database program's core is its own file only when this process is already that core, so granting that file is
    -- allowed there.
    local started, _ = Proc.relaunch()
    local started_real: string?
    if started ~= nil then
      local real, _ = sys.realpath(started.argv[1]!)
      started_real = real
    end
    local own_core = started_real == program
    local reached = if own_core then "" else reaching(program, reach, base) end
    if reached ~= "" then
      return unplanned("grant \"" .. reached .. "\" reaches this program's own file, " ..
          program .. ", which holds modules the database " .. database .. " leaves out: " ..
          "a program on a database is given the core and the database alone (a profile's " ..
          "grant of a directory above it, as \"system\"'s /usr is for a program installed " ..
          "there, is such a grant: leave the profile out)")
    end
  end
  if found == nil then return false end
  return found
end

--- Returns what [`Child.core`] returns.
function ChildPlan.relaunched_core(): string?
  local found, _ = relaunch_of(nil)
  if found == nil then return nil end
  local core = found.argv[1]
  if core == nil then return nil end
  local real, _ = sys.realpath(core)
  return real
end

--- Returns `policy` with an `rx` grant on `core` (a cosmic child's core), and returns that grant as its own table.
--- Its distinct table lets the boot layer exclude it unless another grant reruns the core (`reruns` in [`held_to`]).
local function granting_core(policy: Rules.Policy, core: string): Rules.Policy, Rules.Path
  local own: Rules.Path = { path = core, letters = "rx" }
  return with_grants(policy, { own }), own
end

--- Returns `policy` with the grants a relaunch of `core` needs: `rx` on `core` ([`granting_core`]) and, for a core on
--- a database, `r` on the database (read on start and on each relaunch). Also returns the core's grant as its own
--- table so callers can tell it apart from the policy's grants.
local function granting_relaunch(policy: Rules.Policy, core: string, relaunch: Proc.Relaunch): Rules.Policy, Rules.Path
  local granted, core_grant = granting_core(policy, core)
  local sealed = if relaunch.argv[2] == "--database" then relaunch.argv[3] else nil end
  if sealed ~= nil then granted = with_grants(granted, { { path = sealed, letters = "r" } }) end
  return granted, core_grant
end

--- Resolves the tailnet targets of `joined` (a merged policy already checked for its host) using a single read of its
--- node's status, which also plans its route. Returns the resolved policy and status, or nil and a Failure. A policy
--- that names the relay's own port fails first, so the node is queried only for a policy that can start.
local function tailnet_merged(joined: Rules.Policy, opts: Options): (Resolved) | (nil, Failure)
  local reserved = reserved_by_relay(joined)
  if reserved ~= "" then return nil, Failure.new(reserved) end
  local Tailnet = require("cosmic.sandbox.tailnet")
  local source: TsStatus.Source? = opts.tailscale
  local node, suffix = opts.tailnet, opts.tailnet_suffix
  local read: TsStatus.Status? = nil
  if node ~= nil then
    if source ~= nil then
      return nil, Failure.new("sandbox: tailscale and tailnet both name where the tailnet's nodes are found: give one")
    end
    if #require("cosmic.sandbox").connects(joined) > 0 then
      local status, trouble = node:status()
      if status == nil then
        return nil, Failure.within(trouble, "sandbox: the tailnet node's status")
      end
      local RoutePlan = require("internal.cosmic.route_plan")
      local strange = RoutePlan.unready(status)
      if strange == "" then strange = RoutePlan.unpinned(status, suffix) end
      if strange ~= "" then return nil, Failure.new("sandbox: " .. strange) end
      read, source = status, RoutePlan.read(status)
    end
  end
  local merged, unresolved = Tailnet.policy(joined, source)
  if merged == nil then return nil, unresolved end
  return { merged = merged, status = read }
end

--- Returns the `rx` grants added to start a host program: each file in `files` (the program and the interpreters its
--- start reads) that `giving` does not already grant and that the policy's `paths` allow starting ([`startable`]).
--- These grants are only what starting requires, not rights of the program, so a policy at the maximum allowed for a
--- start is not pushed past its limit.
local function start_grants_of(files: {string}, giving: {Rules.Path}, paths: {Rules.Path},
                               base?: string): {Rules.Path}
  local added: mut {Rules.Path} = {}
  for _, start_file in ipairs(files) do
    if ungranted({ start_file }, giving, base) ~= "" and startable(start_file, paths, base) then
      added[#added + 1] = { path = start_file, letters = "rx" }
    end
  end
  return added
end

--- Returns the environment for the child: each variable named by `merged`'s `env` grants that this process has,
--- followed by the values in `set_env`.
local function given_env(merged: Rules.Policy): mut {string:string}
  local env: mut {string:string} = {}
  for _, name in ipairs(require("cosmic.sandbox").env(merged)) do
    local value = sys.getenv(name)
    if value ~= nil then env[name] = value end
  end
  for name, value in pairs(ChildPlan.setup_of(merged).set_env or {}) do
    env[name] = value
  end
  return env
end

--- Returns the secrets for `merged`'s `credential` grants and writes each variable's placeholder into `env`. Returns
--- an empty list if there are no credential grants, or nil and an error message if a secret cannot be obtained.
local function credentials_of(merged: Rules.Policy, env: mut {string:string}): {RelayConfig.Credential}?, string
  if #require("cosmic.sandbox").credentials(merged) == 0 then return {}, "" end
  local held, why = require("internal.cosmic.relay_start").credentials(merged)
  if held == nil then return nil, why end
  for _, one in ipairs(held) do
    env[one.name] = one.placeholder
  end
  return held, ""
end

--- Returns the argv to run `argv` as a relaunch of its core, and adds the relaunch's environment to `env`. Unless the
--- policy says otherwise, a file runs as `--standalone` and writes no build directory, because the child's user may
--- have nowhere to write one.
local function relaunched_argv(relaunch: Proc.Relaunch, argv: {string}, env: mut {string:string}): {string}
  for name, value in pairs(relaunch.env) do
    env[name] = value
  end
  if env["COSMIC_STANDALONE"] == nil then env["COSMIC_STANDALONE"] = "1" end
  local run_argv: mut {string} = {}
  for _, word in ipairs(relaunch.argv) do
    run_argv[#run_argv + 1] = word
  end
  for i = 2, #argv do
    run_argv[#run_argv + 1] = argv[i]
  end
  return run_argv
end

--- Returns `merged` with grants on "/tmp" that have no `from` removed, and whether that /tmp allows execution
--- (`rwxc`). Under `isolate` file, those grants refer to the sandbox's own /tmp made by `tmp`, not a bind of the
--- host's /tmp, so they are omitted from the root's grants. Only `rwc` and `rwxc` are valid letters; any other
--- letters fail with nil and a Failure.
local function own_tmp(merged: Rules.Policy): (Rules.Policy, boolean) | (nil, Failure)
  local tmp_exec = false
  local others: mut {Rules.Grant} = {}
  for _, grant in ipairs(merged.grants or {}) do
    if grant is Rules.Path and grant.from == nil and named(grant.path, "/") == "/tmp" then
      if grant.letters ~= "rwc" and grant.letters ~= "rwxc" then
        return unplanned("grant \"" .. grant.path .. "\" (" .. grant.letters .. ") is the " ..
            "sandbox's own /tmp, which tmp makes: it is `rwc`, and `rwxc` where the program is to " ..
            "run what it makes there")
      end
      tmp_exec = lettered(grant.letters, "x")
    else
      others[#others + 1] = grant
    end
  end
  return { ...merged, grants = others }, tmp_exec
end

--- Returns whether a policy granting `core_grant` (a cosmic child's core) allows the child to run this program again.
--- That holds when another grant gives `x` on this program's file or on its core ([`Child.core`]), which lets the
--- child run this program without `x` on a file the child may write. Because the child starts this program as a
--- relaunch of its own core, such a policy keeps the core's `rx` in the boot layer.
local function reruns_core(merged: Rules.Policy, core_grant: Rules.Path, base?: string): boolean
  local executable, _ = Proc.executable()
  local own: string? = nil
  if executable ~= nil then
    local real, _ = sys.realpath(executable)
    own = real
  end
  local runs_in: mut {Rules.Path} = {}
  for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
    if grant ~= core_grant and lettered(grant.letters, "x") then runs_in[#runs_in + 1] = grant end
  end
  if own ~= nil and reaching(own, runs_in, base) ~= "" then return true end
  local core = ChildPlan.relaunched_core()
  return core ~= nil and reaching(core, runs_in, base) ~= ""
end

--- Returns whether `merged`'s `set_env` TMPDIR is kept under `tmp`. It stays if it is a normalized absolute path with
--- no empty, `.`, or `..` components, and either the grants allow writing and creating files there or `own` is true
--- (`isolate` file) and it is beneath the sandbox's own /tmp (where it is created). Any other value is replaced by
--- the directory `tmp` makes.
local function tmpdir_kept(merged: Rules.Policy, own: boolean): boolean
  local chosen = (ChildPlan.setup_of(merged).set_env or {})["TMPDIR"]
  if chosen == nil or chosen:find("^/[^/]") == nil then return false end
  for part in chosen:gmatch("[^/]*") do
    if part == "." or part == ".." then return false end
  end
  if chosen:find("//", 1, true) ~= nil or chosen:sub(-1) == "/" then return false end
  if own and chosen:find("^/tmp/") ~= nil then return true end
  return require("cosmic.sandbox").allows(merged, chosen, "wc").ok
end

local function nest_relaunch(given?: Proc.Relaunch, nest: boolean, policy: Rules.Policy): (NestRelaunch) | (nil, Failure)
  local database_bound: integer? = nil
  local found, merged = given, policy
  if found ~= nil and nest and found.argv[2] == "--database" then
    local stripped, handed = without_database_fd(found)
    found = stripped
    local bound_at = assert(found.argv[3], "a database start names its database")
    if handed == nil then
      local opened, open_trouble = Hold.database_fd(bound_at)
      if opened == nil then return unplanned("database " .. bound_at .. ": " .. open_trouble) end
      handed = opened
    end
    database_bound = handed
  elseif found ~= nil and nest and next(found.fds) ~= nil then
    found = by_path(found)
    -- The child opens its artifact by path, so the root must include it. Add this grant before the core's grant,
    -- which is identified by its own table.
    local named_artifact = found.argv[3]
    if found.argv[2] ~= "--artifact" or named_artifact == nil then
      return unplanned("this program's relaunch names no artifact to open by its path")
    end
    -- The launcher names it as it was run (`$PWD/$0`, which may hold `..`
    -- or a link); the root binds the real path, which is what it opens.
    local artifact, artifact_trouble, errno = sys.realpath(named_artifact)
    if artifact == nil then
      return nil, Failure.within(Failure.of_errno(errno, artifact_trouble), "sandbox: " .. named_artifact)
    end
    local words: mut {string} = {}
    for i, word in ipairs(found.argv) do
      words[#words + 1] = if i == 3 then artifact else word end
    end
    found = { argv = words, env = found.env, fds = found.fds, cwd = found.cwd }
    local widened, widen_trouble = require("cosmic.sandbox").union(merged, { grants = { { path = artifact, letters = "r" } } })
    if widened == nil then return nil, Failure.within(widen_trouble, "sandbox") end
    merged = widened
  end
  return { found = found, bound = database_bound, merged = merged }
end

--- Changes the group of `path` (from [`Child.Options.own_database`]) and its parent directory to `user`'s group, allowing
--- that group to search the directory and read the file. Both stay owned by this process's user, so the program
--- cannot write the file, move it, or change its mode (the option's doc notes the one exception for the directory).
--- Returns "" on success, or an error message.
local function share_database(path: string, user: MappedUser): string
  local file, real_trouble = sys.realpath(path)
  if file == nil then return real_trouble end
  local dir = Fs.dirname(file)
  local own = sys.geteuid()
  local st, dir_trouble = sys.lstat(dir)
  if st == nil then return dir_trouble end
  if st.kind ~= "dir" or st.uid ~= own or (st.mode & 7) ~= 0 then
    return "own_database needs a directory of this process's user that no other may search, which " .. dir .. " is not"
  end
  local at, file_trouble = sys.lstat(file)
  if at == nil then return file_trouble end
  if at.kind ~= "file" or at.uid ~= own then
    return "own_database needs a file of this process's user"
  end
  -- Change the group before the mode so the group permissions apply to that group.
  for _, given in ipairs({ { path = file, mode = 6 * 64 + 4 * 8 }, { path = dir, mode = 7 * 64 + 8 } }) do
    local handed, own_trouble = sys.chown(given.path, own, user.gid)
    if not handed then
      return "cannot give it to the program's group, which needs CAP_CHOWN here: " .. own_trouble
    end
    local shared, mode_trouble = sys.chmod(given.path, given.mode)
    if not shared then return mode_trouble end
  end
  return ""
end

local function program_of(argv: {string}, relaunch: Proc.Relaunch?, file: boolean, base?: string): (Program) | (nil, Failure)
  local path = assert(argv[1], "a start names a program")
  local link_name, link_real: string?, string = nil, ""
  if relaunch ~= nil then
    path = assert(relaunch.argv[1], "a relaunch leads with its core")
  elseif not path:find("/", 1, true) then
    local real, find_trouble = Hold.found_program(path)
    if real == nil then return nil, find_trouble end
    path = real
  elseif file then
    local written = named(path, (assert(base, "isolate file starts in a directory")))
    local real, real_trouble, errno = sys.realpath(written)
    if real == nil then return nil, Failure.within(Failure.of_errno(errno, real_trouble), path) end
    if real ~= written then link_name, link_real = written, real end
    path = real
  end
  return { path = path, link_name = link_name, link_real = link_real }
end

--- Returns why a start under `nest` cannot map a program's libraries, or "". A dynamic ELF in `files`
--- ([`Rules.loaders`]) uses a loader that maps libraries beside it (libc.so.6 beside ld-linux-x86-64.so.2) to run the
--- program. Under `nest`, the root's binds replace Landlock, and each bind without `x` is mounted noexec. If the
--- grant in `paths` nearest above that directory (beneath `base` and by its real path) has no `x`, the bind refuses
--- the mapping and the program fails to load its first library. A musl loader is its own libc, which the start grants
--- `rx`, so it is skipped. Best-effort: libraries elsewhere (RUNPATH, another multiarch directory, a cap's bind
--- beneath the grant) are not checked.
local function nest_unmapped(files: {string}, paths: {Rules.Path}, base: string): string
  for _, file in ipairs(files) do
    local head = ""
    local fd, _ = sys.open(file, sys.O_RDONLY | sys.O_NONBLOCK)
    if fd ~= nil then
      local read, _ = sys.read(fd, 4)
      head = read or ""
      local _, _ = sys.close(fd)
    end
    local found = if head == "\x7fELF" then require("cosmic.sandbox").interpreter(file) else nil end
    local loader: string? = nil
    if found ~= nil then
      local real, _ = sys.realpath(found.path)
      loader = real
    end
    if loader ~= nil and not Fs.basename(loader):find("^ld%-musl") then
      local libraries = Fs.dirname(loader)
      local nearest, run = "", false
      for _, grant in ipairs(paths) do
        local real, _ = sys.realpath(named(grant.path, base))
        if grant.from == nil and real ~= nil and beneath(libraries, real) and #real >= #nearest then
          nearest, run = real, lettered(grant.letters, "x") or (#real == #nearest and run)
        end
      end
      if not run then
        return file .. " is a dynamic program, whose loader " .. loader .. " maps the libraries in " ..
          libraries .. " to run them, which a root cannot hold once \"nest\" gives up Landlock: a grant " ..
          "without x is mounted noexec; add the \"programs\" profile, or grant " .. libraries ..
          " rx, or start a static program"
      end
    end
  end
  return ""
end

--- Builds the root for [`held_to`] under `isolate` file, binding the database from `database_bound` when given.
--- Returns false without `isolate` file, or nil and a failure when the root cannot hold what `merged` grants. `asked`
--- holds the paths the policy itself grants. The others are the start's own.
local function held_root(merged: Rules.Policy, base?: string, idmap: {integer: boolean}, nest: boolean,
                         tmp_exec: boolean, file: boolean, database_bound: integer?,
                         relaunch: Proc.Relaunch?, asked: {string:boolean}): (raw_process.Unveil | false) | (nil, Failure)
  if not file then
    -- [`unmet`] refuses `nest` without `isolate` file, which alone holds a nested child.
    assert(not nest, "nest needs isolate file")
    return false
  end
  local here = assert(base, "isolate file starts in a directory")
  if isolated_unix(merged) then
    local unheld = unix_unheld(merged, here, nest)
    if unheld ~= "" then return unplanned(unheld) end
  end
  if nest then
    local unheld = nest_unheld(merged, here)
    if unheld ~= "" then return unplanned(unheld) end
  end
  local held: {string:integer}? = nil
  if database_bound ~= nil and relaunch ~= nil then
    held = { [assert(relaunch.argv[3])] = database_bound }
  end
  local own: mut {string:boolean} = {}
  for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
    if asked[grant.path] == nil then own[grant.path] = true end
  end
  local made, root_trouble = root_of(merged, here, idmap, nest, tmp_exec, held, own)
  if made == nil then return unplanned(root_trouble) end
  -- The hash below is of that descriptor, so the root must bind from it.
  if database_bound ~= nil then
    local from_it = false
    for _, bind in ipairs(made.binds) do
      if bind.fd == database_bound then from_it = true end
    end
    if not from_it then
      local named_db = if relaunch ~= nil then relaunch.argv[3] else nil end
      return unplanned("the database " .. tostring(named_db) .. " is not bound " ..
          "from the descriptor it was checked through: grant it at its own real path, with no " ..
          "`from`, and not idmapped")
    end
  end
  return made
end

--- Returns the grants spawn applies to [`held_to`]'s child, the layer its core applies to itself at boot from
--- `merged`, and whether any grant includes `u`. A cosmic child's core applies the grants without its own `rx` at
--- boot, so a policy with no `x` runs no program, including the core. Under `isolate` file, the layer names each
--- grant where the root binds it. A grant with `from` uses its `path` relative to the starting directory, and one
--- without uses its real path where the root places it (a link at the name may be missing). The layer also includes
--- what the root creates itself: its /proc to read and the /tmp of `tmp`, matching the first ruleset
--- (core/sandbox_root.c's `own_rules`). Under `nest`, no ruleset holds the child.
local function grants_of(merged: Rules.Policy, base?: string, file: boolean, core_grant: Rules.Path?,
                         reruns: boolean, relaunch: Proc.Relaunch?,
                         root: raw_process.Unveil?): mut {raw_process.Grant}, mut {raw_process.Grant}, boolean
  local SandboxRules = require("cosmic.sandbox")
  local grants: mut {raw_process.Grant} = {}
  local layer: mut {raw_process.Grant} = {}
  local unix = false
  local within = if file then assert(base, "isolate file starts in a directory") else "" end
  for _, grant in ipairs(SandboxRules.paths(merged)) do
    local at = grant.from or grant.path
    if base ~= nil and at:sub(1, 1) ~= "/" then at = base .. "/" .. at end
    grants[#grants + 1] = { path = at, access = grant.letters }
    if grant ~= core_grant or reruns then
      if file then
        local name = named(grant.path, within)
        local placed: string = name
        if grant.from == nil then
          local real, _ = sys.realpath(name)
          placed = real or name
        end
        layer[#layer + 1] = { path = placed, access = grant.letters }
      else
        -- The child reads each path from where it starts, so it is handed
        -- the real one, not one relative to this process's directory.
        local real, _ = sys.realpath(at)
        layer[#layer + 1] = { path = real or at, access = grant.letters }
      end
    end
    if lettered(grant.letters, "u") then unix = true end
  end
  -- A root caller's child runs a copy of the core ([`Hold.relaunch_of`]) and runs that copy again when it runs this
  -- program. A grant of `x` on this process's own core grants `x` on the copy the child runs.
  if relaunch ~= nil then
    local copy = assert(relaunch.argv[1], "a relaunch leads with its core")
    local copies, _ = copies_granted_core(copy, SandboxRules.paths(merged), core_grant, base)
    if copies then
      layer[#layer + 1] = { path = copy, access = "rx" }
    end
  end
  if root ~= nil then
    for _, bind in ipairs(root.binds) do
      if ChildPlan.own_proc(bind) then layer[#layer + 1] = { path = "/proc", access = "r" } end
    end
    if root.tmp ~= nil then
      layer[#layer + 1] = { path = "/tmp", access = if root.tmp_exec == true then "rwxc" else "rwc" end }
    end
  end
  return grants, layer, unix
end

--- Checks whether [`held_to`]'s start exceeds the grant limit once all added paths are included: the core, a
--- database, the program's start files, the `tmp` directory, and under `isolate` file the root's /proc. Returns an
--- error message with the count when over the limit, or "" when within it. This refuses the start here instead of
--- raising inside spawn ("too many grants", "too many unveiled paths"). `boots` says whether the child's core
--- receives `layer`.
local function count_refused(merged: Rules.Policy, nest: boolean, file: boolean, boots: boolean,
                             grants: {raw_process.Grant}, layer: {raw_process.Grant},
                             root: raw_process.Unveil?): string
  local made_tmp = if ChildPlan.setup_of(merged).tmp == true and not file then 1 else 0 end
  local handed = (if nest then 0 else #grants end) + made_tmp
  local laid = if boots then #layer + made_tmp else 0 end
  local unveiled = if root ~= nil then #root.binds else 0 end
  local most_held = math.max(handed, laid, unveiled)
  if most_held > MAX_GRANTS then
    return "sandbox: grants: with the paths the start adds (the program's start files, its core, a " ..
      "database and " .. (if file then "the sandbox's /proc" else "tmp's directory" end) .. ", where it has " ..
      "them), the start holds " .. tostring(most_held) .. ", past the limit of " .. tostring(MAX_GRANTS) ..
      "; grant a directory above them instead"
  end
  return ""
end

--- Returns the real path of the directory `opts` starts in (its `cwd` or this process's working directory), or nil
--- and a failure.
local function real_cwd(opts: Options): (string) | (nil, Failure)
  local cwd = opts.cwd or "."
  local here, why, errno = sys.realpath(cwd)
  if here == nil then
    return nil, Failure.within(Failure.of_errno(errno, why), "sandbox: cwd " .. cwd)
  end
  return here
end

--- Builds a policy's start. Merges the policy, refuses what is not yet available and programs its grants do not allow
--- to start, then builds the environment, limits, isolation, and `tmp` configuration. Returns nil and a failure when
--- it cannot. It holds nothing open past its return and creates no child directory (`tmp`'s directory is made by
--- [`Hold.make_tmp`]). For a cosmic child of a root caller, it copies this program's core into the shared directory it
--- runs from if none is there yet ([`Hold.relaunch_of`]).
function ChildPlan.held_to(argv: {string}, opts: Options, policy: Rules.Policy, online: boolean): (Held) | (nil, Failure)
  local joined, why = require("cosmic.sandbox").union(policy)
  if joined == nil then return nil, why end
  local trouble = unmet(joined)
  if trouble ~= "" then return unfit(trouble) end
  local resolved, unresolved = tailnet_merged(joined, opts)
  if resolved == nil then return nil, unresolved end
  local merged = resolved.merged
  local relayed = require("cosmic.sandbox").relayed(merged) or opts.ask_connect ~= nil
  if not relayed and opts.routes ~= nil and next(opts.routes) ~= nil then
    return unfit(UNRELAYED_ROUTES)
  end
  if not relayed and opts.ask_connect ~= nil then return unfit(UNRELAYED_ASK) end
  local file = isolates(merged, "file")
  local proc = isolates(merged, "proc")
  local nest = require("cosmic.sandbox").nests(merged)
  local tmp_exec = false
  if file and ChildPlan.setup_of(merged).tmp == true then
    local without, exec = own_tmp(merged)
    if without == nil then return nil, exec end
    merged, tmp_exec = without, exec
  end
  -- The directory the `isolate` file root is built around and where the program starts. Uses the real path of `cwd`
  -- (or the caller's working directory), which grant names are relative to.
  local base = opts.cwd
  if file then
    local here, here_why = real_cwd(opts)
    if here == nil then return nil, here_why end
    base = here
  end
  if #require("cosmic.sandbox").caps(merged) > 0 then
    local capped, cap_trouble = held_caps(merged, opts.cwd, file)
    if capped == nil then return unplanned(cap_trouble) end
    merged = capped
  end
  -- When this process is root, the child runs as its own user. A policy that makes no namespace (no isolation and no
  -- network of its own) drops root to that user directly through spawn's `credentials`, just as an unprivileged
  -- caller's child runs as that caller. It then needs no procfs of its own, which a container masking /proc refuses.
  -- A policy that makes a namespace maps the user into it from outside.
  local namespaced = file or proc or #require("cosmic.sandbox").loopback(merged) > 0 or relayed or isolated_unix(merged)
  local user, user_trouble = mapped_user(merged, namespaced)
  -- When this program is granted, it runs by relaunching its core, which is granted with it: the core runs the file
  -- the grant names. With a `database`, only the core and that file are granted, so this program's own file (which
  -- holds every module of the tree) is not exposed to the child.
  local relaunch: Proc.Relaunch?
  local named_database = ChildPlan.setup_of(merged).database
  local database = if named_database ~= nil then named_database.path else nil end
  local asked: mut {string:boolean} = {}
  for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
    asked[grant.path] = true
  end
  for _, cap in ipairs(require("cosmic.sandbox").caps(merged)) do
    asked[cap.at_most] = true
  end
  local core, relaunch_trouble = core_of(argv, opts, merged, user, base, require("cosmic.sandbox").paths(merged))
  if core == nil then return nil, relaunch_trouble end
  local found: Proc.Relaunch? = if core ~= false then core else nil end
  local nested, nest_trouble = nest_relaunch(found, nest, merged)
  if nested == nil then return nil, nest_trouble end
  found, merged = nested.found, nested.merged
  local database_bound = nested.bound
  local core_grant: Rules.Path?
  if found ~= nil then
    relaunch = found
    merged, core_grant = granting_relaunch(merged, assert(found.argv[1], "a relaunch leads with its core"), found)
  end
  local program, program_trouble = program_of(argv, relaunch, file, base)
  if program == nil then return nil, program_trouble end
  local path, link_name, link_real = program.path, program.link_name, program.link_real
  local files, loader_trouble = require("cosmic.sandbox").loaders(path, base, given_env(merged))
  if files == nil then return nil, loader_trouble end
  if nest then
    local unmapped = nest_unmapped(files, require("cosmic.sandbox").paths(merged), (assert(base, "nest starts in a directory")))
    if unmapped ~= "" then return unplanned(unmapped) end
  end
  -- What the program needs to start is the starter's need, not a right of the program. The start grants `rx` to a
  -- host program and each interpreter it reads (a `#!` interpreter, the ELF loader, and the program a
  -- `#!/usr/bin/env` line finds on its PATH), as it grants a core above. A policy then names only what the program
  -- may do once it runs, and the "system" profile reads libraries without running them. A file the policy lets the
  -- program modify is not granted ([`startable`]).
  --
  -- Landlock checks execve, not mmap. The granted ELF loader can run any program the policy lets the child read
  -- (`ld.so /usr/bin/cat`), so omitting `x` stops starting a program by its path, not running code the child can
  -- read.
  --
  -- A relaunched core is granted above beside its database, whose read-only grant a merge would join with the
  -- policy's. A host program is its own core (core/main.c starts on the database its file carries), so it is granted
  -- the same way: it can start regardless of what the policy says about its file, and it is left out of the boot
  -- layer unless the policy runs it again (`reruns`). By then its core has opened the database by descriptor, so a
  -- policy granting its file nothing exposes none of the modules it carries. As with a relaunched core, `startable`
  -- is not checked: a policy that writes the program's directory can still start it, and the boot layer keeps that
  -- write without granting execute.
  local named_program: string? = argv[1]
  local own_program: string? = nil
  if relaunch == nil and named_program ~= nil then
    own_program = this_program(named_program, opts.cwd)
  end
  if own_program ~= nil and files[1] ~= own_program then own_program = nil end
  if own_program ~= nil then merged, core_grant = granting_core(merged, own_program) end
  if relaunch == nil then
    -- Add only files not already covered by a grant, so a policy at the grant limit is not pushed past it by
    -- duplicate start grants. Under `isolate` file, a grant with `from` shows another file at that name, so only a
    -- grant without `from` covers the program.
    local giving: mut {Rules.Path} = {}
    for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
      if not file or grant.from == nil then giving[#giving + 1] = grant end
    end
    local start_grants = start_grants_of(files, giving, require("cosmic.sandbox").paths(merged), base)
    if #start_grants > 0 then
      local widened, widen_trouble = require("cosmic.sandbox").union(merged, { grants = start_grants })
      if widened == nil then return nil, widen_trouble end
      merged = widened
      local over = unmet(merged)
      if over ~= "" then return unfit(over) end
    end
  end
  local idmap: {integer: boolean} = {}
  local drop: MappedUser?
  if user ~= nil then
    local here, here_why = real_cwd(opts)
    if here == nil then return nil, here_why end
    if opts.own_database == true and named_database ~= nil then
      local share_trouble = share_database(named_database.path, user)
      if share_trouble ~= "" then
        return unplanned("database " .. named_database.path .. ": " .. share_trouble)
      end
    end
    local reached, reach_trouble = reached_by(merged, here, file, user)
    if reached == nil then return unplanned(reach_trouble) end
    idmap = reached
    if namespaced then
      proc = true
      -- The namespace maps this process's own group beside the program's from outside, and the same group id cannot
      -- appear twice.
      if user.gid == effective_group() then
        return unplanned("group " .. tostring(user.gid) .. " is this process's own, which its " ..
            "program's user namespace maps beside the program's: name another group, or a " ..
            "policy that makes no namespace")
      end
    else
      drop = user
    end
  end
  local made_root, root_trouble = held_root(merged, base, idmap, nest, tmp_exec, file, database_bound, relaunch, asked)
  if made_root == nil then return nil, root_trouble end
  local root: raw_process.Unveil? = if made_root ~= false then made_root else nil end
  -- Under `isolate` file, the program runs from its host path. Only a grant without `from` covers it, because a grant
  -- with `from` shows a different file.
  local checked: mut {Rules.Path} = {}
  for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
    if not file or grant.from == nil then checked[#checked + 1] = grant end
  end
  local missing = ungranted(files, checked, base)
  if missing ~= "" then return unplanned(missing) end
  if root ~= nil and link_name ~= nil and root_shows(root, link_name, link_real) then
    path = link_name
  end
  if file and not holds_place(require("cosmic.sandbox").paths(merged), (assert(base, "isolate file starts in a directory"))) then
    return unplanned("under isolate file the root holds only what is granted, so the " ..
        "directory the program starts in, " .. string.format("%q", base) .. ", must be at, " ..
        "beneath or above a grant: grant it, or start in a directory that is")
  end

  local reruns = core_grant ~= nil and reruns_core(merged, core_grant, base)
  local grants, layer, unix = grants_of(merged, base, file, core_grant, reruns, relaunch, root)
  local env = given_env(merged)
  local credentials, untold = credentials_of(merged, env)
  if credentials == nil then return unfit(untold) end
  if relayed then
    for name, value in pairs(require("internal.cosmic.relay_config").proxy_env(require("cosmic.sandbox").loopback(merged), nil, nil, require("cosmic.sandbox").connects(merged))) do
      env[name] = value
    end
  end
  local run_argv = if relaunch ~= nil then relaunched_argv(relaunch, argv, env) else nil end
  local rlimits: mut {string:integer} = require("cosmic.sandbox").rlimits(merged.limits)
  local counted, count_trouble = process_limit(merged, file or isolates(merged, "proc"))
  if counted == nil and count_trouble ~= "" then return unplanned(count_trouble) end
  -- A malformed policy is refused for its own rule even where this root
  -- cannot map a child: the static checks above need no mapped user.
  if user == nil and user_trouble ~= "" then return unplanned(user_trouble) end
  if counted ~= nil then rlimits["nproc"] = counted else rlimits["nproc"] = nil end
  local cgrouped = false
  if merged.limits ~= nil and (merged.limits.memory_bytes ~= nil or merged.limits.cpu_percent ~= nil) then
    cgrouped = true
    local mountinfo, mounts_why = Fs.read("/proc/self/mountinfo")
    if mountinfo == nil then
      return unplanned("where the cgroups are mounted: " .. tostring(mounts_why))
    end
    local points = require("cosmic.child.cgroup").mounts(mountinfo)
    for _, grant in ipairs(require("cosmic.sandbox").paths(merged)) do
      if grant.letters:find("[wc]") ~= nil then
        local reached = require("cosmic.child.cgroup").reached(named(grant.from or grant.path, base or "."), points)
        if reached ~= "" then return unplanned(reached) end
      end
    end
  end
  local promises: mut {string} = {}
  for _, promise in ipairs(require("cosmic.sandbox").calls(merged)) do
    promises[#promises + 1] = promise
  end
  -- A program that declares loopback addresses, uses a relay, or reaches a unix socket gets its own network namespace
  -- with a loopback. The filter then allows inet sockets (confined to that namespace) when the policy declares a
  -- loopback or `connect`, and unix sockets when granted `u`.
  local inet = #require("cosmic.sandbox").loopback(merged) > 0 or relayed
  -- The relay's own start (`online`) makes inet sockets in this process's
  -- network instead: it connects and resolves itself, and holds no
  -- loopback, `connect` or `u` grant of its own.
  if online and (inet or unix) then
    return unplanned("the relay's policy holds no network of its own")
  end
  local sockets: mut {string} = {}
  if unix then sockets[#sockets + 1] = "unix" end
  if inet or online then sockets[#sockets + 1] = "inet" end
  -- A network namespace from a loopback or `u` grant is identified by this process's namespace (which it must differ
  -- from) and its loopback addresses. The child's [`Sandbox.restrict`] compares these with its own before relying on
  -- the namespace to confine sockets.
  local looped = require("cosmic.sandbox").loopback(merged)
  if #looped > 0 or unix then
    local outside, _ = sys.readlink("/proc/self/ns/net")
    if outside ~= nil then
      env["COSMIC_SANDBOX_OUTSIDE_NET"] = outside .. " " .. table.concat(looped, " ")
    end
  end
  -- Under `nest`, no Landlock ruleset holds the paths because the kernel refuses mounts to a Landlock-restricted
  -- process. The root, which binds only the grants, holds them instead ([`nest_unheld`]). `resolved` is the table
  -- spawn fills with the grants' resolutions.
  local sandbox: raw_process.Sandbox = { unveil = root, grants = if not nest then grants else nil end,
    resolved = if not nest then {} else nil end, promises = promises,
    rlimits = rlimits,
    sockets = sockets, offline = inet or unix, online = online,
    whole = if ChildPlan.setup_of(merged).whole == true then true else nil end,
    proc = proc and not file, user = if user ~= nil and drop == nil then user.uid else nil end,
    group = if user ~= nil and drop == nil then user.gid else nil end }
  if root ~= nil and ChildPlan.setup_of(merged).tmp == true and not tmpdir_kept(merged, true) then
    env["TMPDIR"] = "/tmp"
  end
  if relaunch ~= nil and database ~= nil then
    -- A start that passes the database as a descriptor hashes that descriptor, which the core then reads. A `nest`
    -- start passes no descriptor, so it hashes the descriptor its root binds the database from.
    local holds, held_why = database_holds(assert(ChildPlan.setup_of(merged).database), relaunch, database_bound)
    if not holds then return unplanned(held_why) end
  end
  -- The boot ruleset counts only when it is sent: for a cosmic child (a relaunched core, or this program acting as
  -- its own core), and not under `nest`.
  local boots = (relaunch ~= nil or own_program ~= nil) and not nest
  local over_count = count_refused(merged, nest, file, boots, grants, layer, root)
  if over_count ~= "" then return nil, Failure.new(over_count) end
  return { path = path, env = env, tmp = "", wants_tmp = ChildPlan.setup_of(merged).tmp == true and not file,
    keeps_tmpdir = tmpdir_kept(merged, false),
    layer = if boots then layer else nil end,
    sandbox = sandbox, cwd = if file then base else nil end, user = user, drop = drop, nests = nest,
    cgroup_limits = if cgrouped then merged.limits else nil end,
    argv = run_argv, fds = if relaunch ~= nil then relaunch.fds else nil end,
    relay = if relayed then require("cosmic.sandbox").connects(merged) else nil end, credentials = credentials, tailnet_status = resolved.status }
end

--- Builds a policy's start on macOS. Compiles the profile with [`Seatbelt.compile`] (resolving its paths on this
--- host) for spawn to apply before running the program or a cosmic child's core at boot, along with the policy's
--- environment and limits. Returns nil and a failure for policies Seatbelt cannot enforce or does not yet support:
--- its own refusals, `isolate`, `loopback`, `nest`, `from`, `limits.processes`, and a digest without its value. With
--- `connect`, the profile is compiled again once the relay's port is known ([`Hold.relay_held`]). Passing `serves_relay`
--- (the port the relay listens on) builds the relay's own start. Acquires no resources.
function ChildPlan.held_by_seatbelt(argv: {string}, opts: Options, policy: Rules.Policy, pty?: Pty,
                                    serves_relay?: integer): (Held) | (nil, Failure)
  local SeatbeltMod = require("cosmic.sandbox.seatbelt")
  local joined, why = require("cosmic.sandbox").union(policy)
  if joined == nil then return nil, why end
  local credentials = seatbelt_credentials(joined)
  if credentials ~= "" then return unplanned(credentials) end
  local resolved, unresolved = tailnet_merged(joined, opts)
  if resolved == nil then return nil, unresolved end
  local merged = resolved.merged
  -- The profile holds the addresses the tailnet targets resolved to.
  policy = require("cosmic.sandbox.tailnet").applied(policy, merged)
  local relayed = require("cosmic.sandbox").relayed(merged) or opts.ask_connect ~= nil
  if not relayed and opts.routes ~= nil and next(opts.routes) ~= nil then
    return unfit(UNRELAYED_ROUTES)
  end
  if not relayed and opts.ask_connect ~= nil then return unfit(UNRELAYED_ASK) end
  -- The child leads its own session so it has no controlling terminal (the caller's terminal would let it push input
  -- into the caller's session). Because a session is also its own process group, a start that asks for the caller's
  -- group is refused rather than given another.
  if opts.process_group == false then
    return unplanned("a policy's child on macOS leads a session, and so a process group, of " ..
        "its own, so process_group = false is refused")
  end
  -- When stdin is on the pty's slave, that slave is the child's controlling terminal. The profile grants both it and
  -- /dev/tty.
  local terminal = if pty ~= nil and pty.streams[0] == true then pty.name else nil end
  -- This program (when granted) and any program on a `database` run as their core, as on Linux ([`core_of`]).
  -- Otherwise the launcher would fork and unpack a core into a cache the profile does not grant. The profile grants
  -- the core `rx`. When it runs on a database, the profile grants the database `r` only, because the core opens it
  -- read-only and immutable.
  local core_found, core_trouble = core_of(argv, opts, merged, nil, opts.cwd, SeatbeltMod.grants(policy))
  if core_found == nil then return nil, core_trouble end
  local relaunch: Proc.Relaunch? = if core_found ~= false then core_found else nil end
  local core: string?
  local sealed: string?
  if relaunch ~= nil then
    local core_file = assert(relaunch.argv[1], "a relaunch leads with its core")
    local real, real_trouble, errno = sys.realpath(core_file)
    if real == nil then
      return nil, Failure.within(Failure.of_errno(errno, real_trouble), "sandbox: " .. core_file)
    end
    core = real
    merged = granting_relaunch(merged, real, relaunch)
    if relaunch.argv[2] == "--database" then sealed = relaunch.argv[3] end
  end
  local path = core or argv[1]!
  if core == nil and not path:find("/", 1, true) then
    local real, trouble = Hold.found_program(path)
    if real == nil then return nil, trouble! end
    path = real
  end
  -- An xcrun shim in /usr/bin (git, python3, make, ...) needs more than a start grants ([`Rules.loaders`]). Instead,
  -- the start runs the developer directory's tool that the shim would run, with the SDKROOT xcrun would set and the
  -- given argv. For a script whose interpreter is a shim, it runs the tool with the script ahead of its arguments.
  local sdkroot: string? = nil
  local shim_of: string? = nil
  local shim_argv: {string}? = nil
  if core == nil then
    local shim = require("cosmic.sandbox").xcrun_start(path!, opts.cwd, given_env(merged))
    if shim ~= nil then path, sdkroot, shim_of = shim.tool, shim.sdkroot, path end
    local head = shim and shim.argv
    if head ~= nil then
      local words: mut {string} = {}
      for _, word in ipairs(head) do
        words[#words + 1] = word
      end
      for i = 2, #argv do
        words[#words + 1] = argv[i]
      end
      shim_argv = words
    end
  end
  -- If the profile does not grant the program or its `#!` interpreter, exec fails with EPERM. Checking them here
  -- reports that failure in words.
  local found_files, loader_trouble = require("cosmic.sandbox").loaders(path, opts.cwd, given_env(merged))
  if found_files == nil and shim_of ~= nil then
    return nil, Failure.within(loader_trouble!, "sandbox: " .. shim_of .. " runs " .. tostring(path))
  end
  if found_files == nil then return nil, loader_trouble! end
  local files = found_files
  -- A script that the tool runs is a start file, like one the kernel runs.
  if shim_argv ~= nil then
    local given = assert(shim_of)
    if given:sub(1, 1) ~= "/" and opts.cwd ~= nil then given = opts.cwd .. "/" .. given end
    local script, script_trouble, errno = sys.realpath(given)
    if script == nil then
      return nil, Failure.within(Failure.of_errno(errno, script_trouble), "sandbox: " .. given)
    end
    local with_script: mut {string} = { script }
    for _, file in ipairs(found_files) do
      with_script[#with_script + 1] = file
    end
    files = with_script
  end
  -- As under Landlock, the start grants `rx` to a host program and the interpreters its start reads. This is the
  -- starter's need, not the program's right. A relaunched core is granted above.
  if relaunch == nil then
    local start_grants = start_grants_of(files, require("cosmic.sandbox").paths(merged), require("cosmic.sandbox").paths(merged), opts.cwd)
    policy = with_grants(policy, start_grants)
    local widened, widen_trouble = require("cosmic.sandbox").union(merged, { grants = start_grants })
    if widened == nil then return nil, widen_trouble end
    merged = widened
  end
  local options, resolve_trouble = SeatbeltMod.resolve(policy, opts.cwd, core, sealed, terminal)
  if options == nil then return nil, Failure.within(resolve_trouble!, "sandbox") end
  options.serves_relay = serves_relay
  -- A cosmic child holds itself to the profile at boot. The profile grants only `r` on its core and on this program,
  -- so the child runs neither again. The trampoline holds the relay, because its profile is the start's.
  local booted = relaunch ~= nil and serves_relay == nil and core ~= nil and
    startable(core, require("cosmic.sandbox").paths(merged), opts.cwd)
  for name in pairs(ChildPlan.setup_of(merged).set_env or {}) do
    if name:sub(1, 5) == "DYLD_" then booted = false end
  end
  for _, name in ipairs(require("cosmic.sandbox").env(merged)) do
    if name:sub(1, 5) == "DYLD_" and sys.getenv(name) ~= nil then booted = false end
  end
  options.booted = booted
  -- The relay's port is known only after it starts serving. A placeholder port lets this compile refuse what the
  -- profile cannot hold before anything starts. [`Hold.relay_held`] compiles it again with the real port.
  if relayed then options.relay_port = 65535 end
  local profile, compile_trouble = SeatbeltMod.compile(policy, options)
  if profile == nil then return nil, Failure.within(compile_trouble, "sandbox") end
  local missing = ungranted(files, require("cosmic.sandbox").paths(merged), opts.cwd)
  if missing ~= "" then return unplanned(missing) end
  local env = given_env(merged)
  local secrets, untold = credentials_of(merged, env)
  if secrets == nil then return unfit(untold) end
  if sdkroot ~= nil then env["SDKROOT"] = sdkroot end
  -- The profile lets a program stat its directory but not read it. Without read access, getcwd(3) fails, and a shell
  -- (bash as /bin/sh) started there prints "shell-init: error retrieving current directory". A shell accepts PWD
  -- instead once stat confirms it names that directory. If the policy does not name PWD (by `env` or `set_env`), the
  -- start sets PWD alone without granting permission to list the directory. getcwd(3) in another program still fails
  -- there. The program learns its directory's real path, which it could stat its way to anyway.
  local names_pwd = (ChildPlan.setup_of(merged).set_env or {})["PWD"] ~= nil
  for _, name in ipairs(require("cosmic.sandbox").env(merged)) do
    if name == "PWD" then names_pwd = true end
  end
  if not names_pwd then
    local here, _ = sys.realpath(opts.cwd or ".")
    if here ~= nil then env["PWD"] = here end
  end
  local run_argv = if relaunch ~= nil then relaunched_argv(relaunch, argv, env) else shim_argv end
  local database = ChildPlan.setup_of(merged).database
  if relaunch ~= nil and database ~= nil then
    local holds, held_why = database_holds(database, relaunch)
    if not holds then return unplanned(held_why) end
  end
  local sandbox: raw_process.Sandbox = {
    seatbelt = { profile = profile.text, parameters = profile.parameters, boot = booted },
    rlimits = profile.rlimits,
  }
  return { path = path, env = env, tmp = "", wants_tmp = ChildPlan.setup_of(merged).tmp == true, tmp_parameter = profile.tmp,
    keeps_tmpdir = tmpdir_kept(merged, false),
    sandbox = sandbox, nests = false, seatbelt = true, argv = run_argv,
    fds = if relaunch ~= nil then relaunch.fds else nil end, relay = if relayed then require("cosmic.sandbox").connects(merged) else nil end, credentials = secrets, tailnet_status = resolved.status,
    seatbelt_policy = policy, seatbelt_options = options }
end

--- Prepares a policy for starting a child in a web page, where the host (core/wasm/host.mjs) holds the child to it.
--- Fails if the host cannot hold the policy. The program needs `rx`, or the start grants `rx` to a file that the
--- policy lets the child neither write nor replace. As on Linux, the child reads that file once and does not run it
--- again.
function ChildPlan.held_by_page(argv: {string}, opts: Options, policy: Rules.Policy): (Held) | (nil, Failure)
  local Page = require("cosmic.sandbox.page")
  local merged, why = require("cosmic.sandbox").union(policy)
  if merged == nil then return nil, why end
  local lacks = Page.unsupported(merged)
  if lacks ~= "" then return unplanned(lacks) end
  if opts.routes ~= nil or opts.ask_connect ~= nil or opts.tailnet ~= nil or opts.tailscale ~= nil then
    return unplanned("routes, ask_connect, tailnet and tailscale need the network relay, which cannot run in a web page")
  end
  local program = argv[1]!
  if not program:find("/", 1, true) then
    local found, absent = Hold.found_program(program)
    if found == nil then return nil, absent end
    program = found
  end
  local real, trouble, errno = sys.realpath(if opts.cwd ~= nil then named(program, opts.cwd) else program end)
  if real == nil then
    return nil, Failure.within(Failure.of_errno(errno, trouble), "sandbox: " .. program)
  end
  local paths = require("cosmic.sandbox").paths(merged)
  local missing = ungranted({ real }, paths, opts.cwd)
  if missing ~= "" and not startable(real, paths, opts.cwd) then return unplanned(missing) end
  local plan, unread = Page.plan(merged, opts.cwd)
  if plan == nil then return nil, unread end
  for _, cap in ipairs(plan.caps) do
    if beneath(real, cap.path) and not lettered(cap.letters, "x") then
      return unplanned("the cap of " .. cap.path .. " leaves no x on the program " .. real)
    end
  end
  return { path = real, env = given_env(merged), tmp = "", wants_tmp = ChildPlan.setup_of(merged).tmp == true,
    keeps_tmpdir = tmpdir_kept(merged, false), sandbox = {}, page = plan, nests = false }
end

--- Merges `layer` and resolves each path grant without `from` to its real path ([`Sandbox.real`]), relative to `base`
--- when needed. The kernel matches real paths, whereas [`Sandbox.intersect`] matches paths as written. Resolving
--- first ensures a symlink in one layer matches its target in another (never granting more than both allow) and a
--- relative grant matches an absolute one.
local function resolved(layer: Rules.Policy, base: string): (Rules.Policy) | (nil, Failure)
  local SandboxRules = require("cosmic.sandbox")
  local merged, why = SandboxRules.union(layer)
  if merged == nil then return nil, why end
  local grants: mut {Rules.Grant} = {}
  for _, grant in ipairs(merged.grants or {}) do
    if grant is Rules.Path and grant.from == nil then
      local real, real_why = SandboxRules.real(named(grant.path, base))
      if real == nil then return nil, real_why end
      grants[#grants + 1] = { path = real, letters = grant.letters }
    else
      grants[#grants + 1] = grant
    end
  end
  return { ...merged, grants = grants }
end

--- Returns the policy that `opts` holds a child to: `policy` intersected with each of `layers`
--- ([`Sandbox.intersect`]), each first resolved ([`resolved`]). Fails if a layer is refused or the layers do not
--- intersect.
function ChildPlan.layered_policy(opts: Options, layers: {Rules.Policy}): (Rules.Policy) | (nil, Failure)
  local base, base_why = real_cwd(opts)
  if base == nil then return nil, base_why end
  local all: mut {Rules.Policy} = {}
  local given = opts.policy
  if given ~= nil then
    local held, why = resolved(given, base)
    if held == nil then return nil, Failure.within(why, "sandbox: policy") end
    all[1] = held
  end
  for i, layer in ipairs(layers) do
    local held, why = resolved(layer, base)
    if held == nil then
      return nil, Failure.within(why, "sandbox: layers[" .. tostring(i) .. "]")
    end
    all[#all + 1] = held
  end
  local met, why = require("cosmic.sandbox").intersect(table.unpack(all))
  if met == nil then return nil, Failure.within(why, "sandbox: layers") end
  return met
end

return ChildPlan
