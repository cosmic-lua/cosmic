--- A stale tool, rebuilt from the tree it is stale against and re-entered.
---
--- Cosmic builds itself, so the tool is also an artifact of the tree. When
--- only Teal differs, the tool projects a new database, combines it with
--- the exact retained portable prefix, atomically replaces the same
--- logical artifact, and re-enters the original argv once. When the
--- rebuilt tool's writer is not the code that wrote its database, that
--- tool writes the database again itself and re-enters once more, so a
--- rebuild lands on the bytes a boot writes. When a core input differs,
--- only zig can rebuild it: the tool runs `bin/zig build boot`
--- ([`reboot.boot_command`] says with what) and
--- re-enters the original argv on the tool that boot wrote, unless
--- `COSMIC_AUTO_BOOT=0` says to refuse instead ([`reboot.auto_boot`]).
--- A Teal rebuild whose compile fails after the compiler's own modules,
--- or the checker and the rules it holds a tree to, moved is taken for a
--- core change too: the stale tool's compiler cannot be trusted to
--- compile what the tree's now means
--- ([`reboot.rebuild_failed`]).
---
--- A boot the tool starts for one of those reasons is of the cores it
--- carries. One command asks for more: `cosmic build` of a portable
--- program, on a tool of the host's core alone, boots every core and
--- re-enters ([`reboot.every_core_into`]).
---
--- One rule for the working database's handle: a function here that is
--- handed it and stops the command -- `into` on every path,
--- [`reboot.guard`] whenever it returns an exit code -- closes it first;
--- only [`reboot.guard`]'s nil, "go on", hands it back open. A function
--- handed none, [`reboot.boot_into`], needs it closed already.

local build_paths = require("internal.build.paths")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local exit_status = require("internal.build.exit_status")
local Fs = require("cosmic.fs")
local gen_syscalls = require("internal.build.gen_syscalls")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local sys = require("cosmic.sys")
local identity = require("internal.build.identity")
local artifact = require("internal.build.artifact")
local GrammarMode = require("internal.build.grammar_mode")
local importer = require("internal.build.importer")
local refusals = require("internal.build.refusals")
local plural = require("internal.build.plural")
local rebuild_lock = require("internal.build.rebuild_lock")
local stale_reason = require("internal.build.stale_reason")
local shared_compiles = require("internal.build.shared_compiles")
local Stamp = require("internal.build.stamp")
local tree = require("internal.build.tree")
local work = require("internal.build.work")
local fresh_tool = require("internal.build.fresh_tool")
local writer = require("internal.build.writer")
local log = require("internal.build.logger").log
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): all.
local _ = require("internal.build.reads.all")

local record reboot
  --- How the tree stands against the running binary.
  enum State
    "fresh"
    "teal"
    "core"
  end

  --- How a test has [`reboot.stale_exit`] see the running tool ([`fresh_tool.Seen`]).
  type Seen = fresh_tool.Seen
end

--- Set in the environment of the process a reboot enters, so a tool
--- still stale after one refuses rather than rebooting again: "1" after
--- a rebuild or a boot, "2" after the database is written again by the
--- rebuilt tool's own writer (`unsettled`), and `every_core` after the
--- boot of every core a command asked for ([`reboot.every_core_into`]),
--- which that command asks for once: a rebuild or a boot of a stale tool
--- may come before it in the same run.
local marker = "COSMIC_REBOOTED"

--- Set beside `marker`: the path of the tool the reboot entered. A process
--- that runs another tool (a cosmic of another checkout, which a command
--- of this one starts) inherits both, and `marker` holds only where the
--- running tool is this one: a reboot here says nothing of whether that
--- tool may rebuild. A `marker` without it, which a tool from before it
--- set, holds for any tool.
local marker_tool = "COSMIC_REBOOTED_TOOL"

--- What [`reboot.start_check`] names its candidate by, the path it runs: a lean candidate ([`reboot.lean_exit`]) runs
--- the check's snippet as it is, since building itself again there would wait on the lock the rebuild holds.
local start_checking = "COSMIC_START_CHECK"
local every_core <const> = "cores"

--- Whether this process let go of the `marker` it was entered with
--- ([`reboot.release_entry`]).
local released = false

local meta_of = fresh_tool.meta_of
local stamped = fresh_tool.stamped
local unsettled = fresh_tool.unsettled

--- Whether the running binary is `unsettled` only for carrying no stamps: its own writer wrote its database and its
--- own compiler compiled it, but the tool that wrote it ran other stamping code ([`internal.build.stamps`]), as a rebuild
--- after an edit to that code leaves it. Its stamps alone are then written again (`restamp`), with its own code.
local function only_unstamped(seen?: reboot.Seen): boolean
  local written_by = meta_of("written_by", seen)
  local compiled_by = meta_of("compiled_by", seen)
  local carried = meta_of("compiler", seen)
  return written_by ~= nil and written_by == meta_of("writer", seen) and meta_of(writer.lean_key, seen) == nil and
    compiled_by ~= nil and carried ~= nil and not stamped(seen) and
    compiled_by == require("internal.build.code_identity").coded(GrammarMode.tool(carried))
end

--- The command that renews a tool that carries every core, or, with
--- `host_only`, the host's core alone (a boot without `-Dboot-cores=all`
--- wrote it), run as `zig`: the same kind, so that a boot the tool starts
--- because it is stale never changes what it can do. Every boot was of
--- every core before there was a choice. A command that needs the cores a
--- host-only tool lacks boots every one ([`reboot.every_core_into`]).
--- @param zig the program that runs zig: a tree's [`bin/zig`]
--- @param host_only whether the tool carries the host's core alone
function reboot.boot_command(zig: string, host_only: boolean): {string}
  if host_only then
    return { zig, "build", "boot" }
  end
  return { zig, "build", "boot", "-Dboot-cores=all" }
end

--- Whether the running tool carries the host's core alone, as a boot
--- without `-Dboot-cores=all` leaves it ([`artifact.host_only`]). A tool
--- with no portable prefix to read says no: it is no host-only boot's.
local function host_only_tool(): boolean
  local prefix, _ = artifact.trusted_prefix()
  return prefix ~= nil and artifact.host_only(prefix)
end

--- The command that builds the checked core and its tool, run as `zig`, of the cores the running tool carries, as
--- [`reboot.boot_command`] is.
function reboot.sanitized_command(zig: string): {string}
  if host_only_tool() then return { zig, "build", "sanitized" } end
  return { zig, "build", "sanitized", "-Dboot-cores=all" }
end

--- What a tool stale against the core says when it does not boot.
local function core_refusal(): string
  return "the tool is stale; run " ..
    table.concat(reboot.boot_command("bin/zig", host_only_tool()), " ")
end

--- What a stale cosmic that is not the tree's own tool says: it neither
--- rebuilds itself nor boots the tree. bin/cosmic runs the tree's own,
--- booting it first where there is none.
local foreign_refusal = "this cosmic is stale against the tree and is not " ..
  "the tree's own tool (in its build directory), so it will not rebuild itself; " ..
  "run bin/cosmic, which runs that tool"

--- What the checked suite's sanitized tool says when it is stale or unsettled against the tree: it neither rebuilds
--- itself nor boots, since both write the tree's shared build directory (its projection, and the tool a boot writes)
--- under any `cosmic test` running there, whose workers then start a core other than their launcher's.
-- TODO: once a sanitized tool builds into a directory of its own, let it rebuild itself there.
local function sanitized_refusal(): string
  return "the sanitized tool is stale or unsettled against the tree, and it rebuilds nothing, " ..
    "since that would write the build directory another run may be using; run " ..
    table.concat(reboot.sanitized_command("bin/zig"), " ")
end

--- Whether `tool`, the path the running tool was started as (by default this process's), is the checked suite's
--- sanitized tool of `root` (under [`internal.build.paths`]'s `sanitized`), judged as [`tree.own_tool`] judges a path.
local function sanitized(root: string, tool?: string): boolean
  local running = tool
  if running == nil then
    local found, _ = Proc.executable()
    if found == nil then return false end
    running = found
  end
  local named, _ = build_paths.optional(root)
  if named == nil then return false end
  local directory, _ = Fs.absolute(Fs.dirname(running))
  local below, _ = Fs.absolute(build_paths.under(named).sanitized)
  if directory == nil or below == nil then return false end
  return Fs.within(directory .. "/" .. Fs.basename(running), below)
end

--- Whether a tool stale against the core boots it: unless
--- `COSMIC_AUTO_BOOT` is "0", which a caller that wants the refusal
--- (a fixture holding the artifact still, say) sets.
function reboot.auto_boot(environment?: {string:string}): boolean
  local value: string?
  if environment ~= nil then
    value = environment["COSMIC_AUTO_BOOT"]
  else
    value = Env.read("COSMIC_AUTO_BOOT")
  end
  return value ~= "0"
end

--- `argv` from slot 1 on, led by `program`, the path to exec, as the
--- list [`Proc.exec`] takes.
local function reentry(program: string, argv: {string}): {string}
  local arguments: mut {string} = { program }
  for _, argument in ipairs(argv) do
    arguments[#arguments + 1] = argument
  end
  return arguments
end

--- What is asked just before this process is replaced by the tool a
--- reboot enters, while [`reboot.recheck`] runs: it returns the
--- environment entries the successor is given in addition, or nil and
--- why the process must not be replaced.
local entering: (function(): {string:string}?, string)? = nil

--- A rebuild that failed in a process that goes on ([`reboot.recheck`]): the checkout it read ([`staged_state`]), and
--- when it had failed, on the monotonic clock.
local record Attempt
  state: string
  at_ns: integer
end

--- Whether [`reboot.recheck`] makes the check under way.
local rechecking = false

--- The checkout the rebuild the check under way started reads, and the last that failed.
local attempted: string? = nil
local failed_attempt: Attempt? = nil

--- How long a rebuild that failed stands for a checkout that has not changed: what failed it may be outside the checkout,
--- or in what [`staged_state`] does not see.
local RETRY_NS <const> = Clock.seconds(120)

--- Replaces this process with `program` running `argv`, in
--- `environment`, after the hook of [`reboot.recheck`], if one is set,
--- has said it may and added its entries. Returns only when it cannot,
--- saying why.
local function enter(program: string, argv: {string}, given: {string:string}): string
  local environment: mut {string:string} = {}
  for name, value in pairs(given) do
    environment[name] = value
  end
  local hook = entering
  if hook ~= nil then
    local extra, why = hook()
    if extra == nil then return why end
    for name, value in pairs(extra) do
      environment[name] = value
    end
  end
  return tostring(Proc.exec(reentry(program, argv), { env = environment }))
end

--- Compares the tree's fingerprints with the running binary's.
local function state_of(handle: work.Handle, seen?: reboot.Seen): reboot.State?, string
  local fingerprint, trouble = identity.record_fingerprint(handle.db, handle.root)
  if fingerprint == nil then
    return nil, trouble
  end
  if fingerprint.boot == (meta_of("boot_hash", seen) or "") then
    return "fresh", ""
  end
  if fingerprint.image == (meta_of("image_hash", seen) or "") then
    return "teal", ""
  end
  return "core", ""
end

--- A digest of every file a stage of `handle` hashed: a rebuild may be refused for one the tool does not carry, a program
--- under `ci/` or [`bin/cosmic-bootstrap`] say, which its fingerprint leaves out. The sources under `vendor/` and the modes
--- of files are not in it, so a checkout mended there waits for `RETRY_NS`.
local function staged_state(handle: work.Handle): string?, string
  local rows, trouble = handle.db:rows("SELECT lower(hex(sha256(group_concat(path || ' ' || sha256, char(10) " ..
      "ORDER BY path)))) FROM (SELECT path, sha256 FROM files UNION SELECT path, sha256 FROM tool " ..
      "UNION SELECT path, sha256 FROM scanned)")
  if rows == nil then return nil, tostring(trouble) end
  return assert(rows[1], "a hash query answers one row"):text(1), ""
end

--- Closes `handle`, which the caller is giving up, and returns `trouble`.
local function closing(handle: work.Handle, trouble: string): string
  local _, _ = work.close(handle)
  return trouble
end

--- What a failed build says, `trouble` and then why no tool is written:
--- that files moved under the run, which checked them as staged
--- ([`work.moved_since_stage`]), or else that the tree did not build.
--- It closes `handle`.
local function not_built(handle: work.Handle, trouble: string, plain?: string): string
  local moved_paths, _ = work.moved_since_stage(handle)
  if moved_paths ~= nil and #moved_paths > 0 then
    return closing(handle, trouble .. "\n" .. work.moved_line(moved_paths))
  end
  if plain == nil then return closing(handle, trouble) end
  return closing(handle, trouble .. "\n" .. plain)
end

--- A copy of this process's environment, for a boot and the tool it enters
--- to run in, without the `marker` this process let go of
--- ([`reboot.release_entry`]).
local function running_in(): mut {string:string}
  local run_in: mut {string:string} = {}
  for name, value in pairs(sys.environ()) do
    run_in[name] = value
  end
  if released then
    run_in[marker], run_in[marker_tool] = nil, nil
  end
  return run_in
end

--- Whether `a` and `b` may name one file: they do by their real paths, and
--- may where either does not resolve (a tool replaced under the process
--- that runs it), so that a `marker` lapses only for a tool known to be
--- another.
local function same_tool(a: string, b: string): boolean
  if a == b then return true end
  local real_a, _ = sys.realpath(a)
  local real_b, _ = sys.realpath(b)
  return real_a == nil or real_b == nil or real_a == real_b
end

--- `stage`, the `marker` a process holds, where it holds for `running`,
--- the path of the tool reading it: nil where `tool`, the `marker_tool`
--- beside it, names another tool. Where `running` or `tool` is unknown
--- (nil), it holds.
local function holding(stage?: string, tool?: string, running?: string): string?
  if stage == nil then return nil end
  if tool ~= nil and running ~= nil and not same_tool(tool, running) then return nil end
  return stage
end

--- The `marker` that `environment` holds for `running` ([`holding`]).
local function stage_of(environment: {string:string}, running?: string): string?
  return holding(environment[marker], environment[marker_tool], running)
end

--- The `marker` this process runs under, as `seen` ([`reboot.Seen`]) has it
--- where given: nil where no reboot entered it, or where the reboot entered
--- another tool than the running one.
local function entered_by(seen?: reboot.Seen): string?
  if seen ~= nil then
    return stage_of(seen.environment, seen.tool)
  end
  if released then return nil end
  local stage = sys.getenv(marker)
  if stage == nil then return nil end
  local running, _ = Proc.executable()
  return holding(stage, sys.getenv(marker_tool), running)
end

--- Whether a reboot entered this process: it runs the tool a rebuild or
--- a boot wrote, re-entered with the command line it was started with.
--- A process that [`reboot.release_entry`] let go of is none.
function reboot.entered(): boolean
  return entered_by() ~= nil
end

--- Lets a process a reboot entered rebuild again. The `marker` it was
--- entered with only keeps a tool that is still stale after one reboot
--- from rebuilding at once, forever; a process that serves for good
--- (`cosmic lsp`, [`reboot.recheck`]) has shown its tool fresh by
--- serving, and has no way to change its own environment, so it says so
--- here. Whatever it rebuilds then enters its successor with the marker
--- set, as any does.
function reboot.release_entry()
  released = true
end

--- Why a rebuild (`into`, settling when `settle`) refuses in this
--- process, which a reboot has entered: nil when it may go on.
local function refusal(settle: boolean, seen?: reboot.Seen): string?
  local entered = entered_by(seen)
  if entered == nil or (settle and entered == "1") then
    return nil
  end
  if settle then
    return "the tool is still unsettled after a reboot"
  end
  return "the tool is still stale after a reboot"
end

--- Whether the running binary carries the tree's code: every module of
--- the tree in `handle`, open and staged, that a tool carries (its
--- modules and its main, not its tests, examples, declarations or what
--- is under `ci/`: [`stale_reason.moved`]) is one the binary carries, with the same source, and so is the Teal
--- compiler the tree holds (`vendor.tl`, origin 'vendor'). A tool that a
--- stale tool rebuilt from this tree does, though it may still be stale
--- by its own code, its fingerprint having been taken by the older
--- definition the stale tool ran. What it computes of the tree (the
--- fingerprint, the compiler's and the writer's identities) is then what
--- the tree's own code computes, and what a tool it writes carries.
--- False when any module is missing or differs, when there is none, or the tree cannot be
--- read. Raises why where the binary holds a module without its source
--- ([`Store.withheld`]), which is neither.
function reboot.carries_tree_code(handle: work.Handle): boolean
  local moved, trouble = stale_reason.moved(handle)
  if moved == nil then
    -- A module held without its source has not moved: the comparison cannot be made, which settles nothing.
    if trouble ~= "" then error(trouble, 0) end
    return false
  end
  return moved.compared > 0 and #moved.names == 0
end

--- Whether the compiler of the tree, whose identity is `wanted`
--- ([`identity.compiler_identity`]), is not the one the running tool
--- carries (`tool`). An identity that could not be taken (nil) is no
--- evidence of a move, on either side: a tool the guard rebuilds is one
--- this tree built and always records its compiler's, so a nil there is
--- a damaged database, whose failure is reported as the tree's own
--- rather than handled with a boot that would mend nothing.
function reboot.compiler_moved(tool: string?, wanted: string?): boolean
  return tool ~= nil and wanted ~= nil and tool ~= wanted
end

--- Whether the code that reads and checks the tree ([`code_identity.coded`]: the checker, the readers and the rules they
--- hold a tree to, internal.build.positions among them) is not the one the running tool carries: the tree's, as staged and parsed
--- in `handle`, against the binary's. A stale tool refuses with its own, older rules, so a refusal by it may be one the
--- tree's code no longer makes: a boot, which compiles with the tree's, says. False where the tree's cannot be named yet.
local function reads_moved(handle: work.Handle): boolean
  local code_identity = require("internal.build.code_identity")
  local tree_code, _ = code_identity.coded_of("", handle.db)
  return tree_code ~= nil and tree_code ~= code_identity.coded("")
end

--- The first of `files`, refused for what they hold, that is part of the code that compiles and checks the tree (what
--- [`reboot.compiler_moved`] and [`reads_moved`] hash) and is not as HEAD has it: nil where there is none, or no git
--- checkout to tell by. That code is what a boot would check the tree with, so a refusal of it is taken for a fault of the
--- change, which a boot of a minute or more would only say again. A merge not committed yet counts as a change too.
--- @param files paths from the root of the tree `handle` holds, staged and parsed
function reboot.edited_reader(handle: work.Handle, files: {string}): string?
  local CodeWalk = require("internal.build.code_walk")
  local requires = require("internal.build.code_hash").staged(handle.db).requires
  local reads: mut {string:boolean} = {}
  local checker, _ = CodeWalk.reach(CodeWalk.pipeline, requires)
  local compiler, _ = identity.compiler_modules(requires)
  for _, names in ipairs({ checker or {}, compiler or {} }) do
    for _, name in ipairs(names) do
      reads[name] = true
    end
  end
  local source = require("internal.build.ceilings_base").live(handle.root)
  local at_head = source:paths("HEAD")
  if at_head == nil then return nil end
  for _, file in ipairs(files) do
    local rows, _ = handle.db:rows("SELECT path FROM inputs WHERE file = ?", { file })
    local row = if rows ~= nil then rows[1] else nil end
    if row ~= nil and reads[row:text(1)] == true then
      if at_head[file] ~= true then return file end
      local held = source:blobs("HEAD", { file })
      local now, _ = Fs.read(handle.root .. "/" .. file)
      if held ~= nil and now ~= nil and held[file] ~= now then return file end
    end
  end
  return nil
end

--- The web assets a rebuilt tool carries: those of `db`, the running
--- binary's database, else, for a binary from before the table that has
--- none, those of the vendored trees under `root` (a project's tree has
--- no vendor/, and then the tool carries none).
--- @param db Sqlite.Handle The running binary's database
--- @param root string The tree's root
--- @return {work.WebAsset} | nil The files
--- @return string Why not
function reboot.web_assets(db: Sqlite.Handle, root: string): {work.WebAsset}?, string
  local web, trouble = work.web_assets_of(db)
  if web == nil then
    return nil, trouble
  end
  if #web == 0 then
    local vendored, _ = work.read_web_assets(root .. "/vendor")
    if vendored ~= nil then web = vendored end
  end
  return web, ""
end

--- What a compile of the tree teaches [`into`] of the tree: whether the tool
--- carries the tree's code, and the compiler identity the tree recorded.
local record Learned
  mut code: boolean
  mut compiler: string?
  --- The tree's writer identity ([`identity.Identities`]'s `writer`), once the compile recorded it.
  mut writer: string?
end

--- Runs the tool written at `candidate` on a snippet that prints `cosmic ok`
--- before it takes the place of the running one: `--version` returns before
--- the start a verb takes, a snippet does not. A tool whose code compiled
--- but raises there would otherwise stop every later [`bin/cosmic`] call,
--- `help` included, before it could see that it is stale and rebuild. Nil
--- when it started; else why, with what it said.
function reboot.start_check(candidate: string): string?
  -- Without the portable startup test's handshake, which this process may hold: a child would wait on it for a signal
  -- no one sends it.
  local environment = Env.all()
  environment["COSMIC_PORTABLE_STARTUP_TEST_READY"] = nil
  environment["COSMIC_PORTABLE_STARTUP_TEST_GO"] = nil
  -- Nor the marks of this reboot, which name this tool, not the candidate.
  environment[marker] = nil
  environment[marker_tool] = nil
  environment[start_checking] = candidate
  local result, failure = Child.run({ candidate, "-e", "print(\"cosmic ok\")" },
    { env = environment, timeout_ns = Clock.seconds(60), stdout = "capture", stderr = "capture" })
  if result == nil then
    return "the rebuilt tool did not start for its check: " .. tostring(failure)
  end
  if result.ok and (result.stdout or ""):sub(1, 9) == "cosmic ok" then
    return nil
  end
  local how = if result.timed_out then "ran past 60 s"
    elseif result.code ~= nil then "exited " .. tostring(result.code)
    else "was ended by signal " .. tostring(result.signal) end
  local said = (result.stderr or "") .. (if result.ok then result.stdout or "" else "" end)
  return "the rebuilt tool failed its start check (`cosmic -e` " .. how ..
    "), so the tool in place stays; fix the tree and run it again" ..
    (if said ~= "" then ":\n" .. said else "" end)
end

--- Puts in place at `out`, the path of the running tool, the program of `prefix` and `database`: written beside it and
--- checked there first, so the tool in place is replaced only by one that starts ([`reboot.start_check`]). Nil when
--- done, else why not.
local function install(prefix: string, out: string, database: string): string?
  local program, program_trouble = artifact.program(prefix, database)
  if program == nil then
    return program_trouble
  end
  local candidate = out .. ".start-check"
  local published, publish_trouble = Fs.write(candidate, program, 0x1ed)
  if not published then
    return tostring(publish_trouble)
  end
  local failed = reboot.start_check(candidate)
  if failed ~= nil then
    local _, _ = Fs.remove(candidate)
    return failed
  end
  local moved, move_trouble = Fs.rename(candidate, out)
  if not moved then
    local _, _ = Fs.remove(candidate)
    return tostring(move_trouble)
  end
  return nil
end

--- Rebuilds the tool from the tree and replaces this process with it,
--- running `argv` again. Returns only when it cannot, saying why, and
--- whether the failure was a compile that failed while the tree's
--- compiler, or the code that reads and checks ([`reads_moved`]), differs from this tool's, which
--- only a boot can mend ([`reboot.rebuild_failed`]); not so where the refused file is an edited one of that code
--- ([`reboot.edited_reader`]). A `settle` is never that: a boot it would start is refused by the `marker` it runs under,
--- and the rebuild it follows made the compiler this tool's. It takes `handle`, open and staged, and closes
--- it on every path: before it publishes the rebuilt tool, or on the way
--- out of a failure. `settle` rebuilds a fresh but `unsettled` tool,
--- which a rebuild may enter; anything else refuses once a reboot has
--- entered this process.
local function into(handle: work.Handle, argv: {string}, settle: boolean): string, boolean
  local started = Clock.monotonic_ns()
  local _phase <close> = Clock.phase("tool rebuild")
  local refused = refusal(settle)
  if refused ~= nil then
    return closing(handle, refused), false
  end
  local prefix, prefix_trouble = artifact.trusted_prefix()
  if prefix == nil then
    return closing(handle, prefix_trouble), false
  end
  local out, executable_trouble = Proc.executable()
  if out == nil then
    return closing(handle, tostring(executable_trouble)), false
  end

  -- The zones and web assets it carries, which only a boot reads from
  -- the tree.
  local databases = Store.databases()
  local own_database = databases[#databases]
  if own_database == nil then
    return closing(handle, "this binary carries no database"), false
  end
  local zones, zones_trouble = work.zoneinfo_of(own_database)
  if zones == nil then
    return closing(handle, "the zones in this binary: " .. zones_trouble), false
  end
  local zoned, zoned_trouble = work.put_zoneinfo(handle, zones)
  if not zoned then
    return closing(handle, zoned_trouble), false
  end
  local web, web_trouble = reboot.web_assets(own_database, handle.root)
  if web == nil then
    return closing(handle, "the web assets in this binary: " .. web_trouble), false
  end
  local web_put, web_put_trouble = work.put_web_assets(handle, web)
  if not web_put then
    return closing(handle, web_put_trouble), false
  end

  -- Compiled by this tool's compiler and keyed by its identity, which is
  -- the tree's only when the compiler has not moved: a row this compiler
  -- made is never taken for the tree's compiler's. The tool that replaces
  -- this one carries the tree's identities, and compiles again itself
  -- whatever this compiler compiled (`unsettled`).
  -- A tool settling that carries the tree's code ([`carries_tree_code`])
  -- keys by the compiler identity its own [`identity.compiler_identity`]
  -- computes, which is what the tool it writes carries. The identity it
  -- carries was taken by the tool that wrote it, by that tool's code;
  -- where the two define the identity apart, keying by the carried one
  -- would leave the tool written here as unsettled as this one. A tool
  -- carries the tree's code when its recorded fingerprint is the tree's
  -- by its own code, and also when a stale tool rebuilt it across a
  -- change to the fingerprint's definition: it is stale by its own code,
  -- and settles on the "teal" path.
  local learned: Learned = { code = false, compiler = nil, writer = nil }
  -- Unjudged: this tool's internal.build.syntax_contracts, rules and exemptions alike,
  -- may be older than the tree's, so a module it refuses is built
  -- anyway, and the tool built here judges it again, by the tree's own,
  -- when it re-enters the command.
  -- The tool carries Lua the new checker wrote, in this process ([`importer.compile_tree`]), and says so in the tool
  -- string it records.
  local result, compile_trouble = importer.compile_tree(handle,
    function(recorded: identity.Identities): string, string
      learned.compiler = recorded.compiler
      learned.writer = recorded.writer
      local tool = Store.meta("compiler") or ""
      if settle then
        local boot_hash, _ = identity.recorded_boot_hash(handle.db)
        learned.code = (boot_hash ~= nil and boot_hash == Store.meta("boot_hash")) or
          reboot.carries_tree_code(handle)
        if learned.code then tool = recorded.compiler end
      end
      return GrammarMode.tool(tool), ""
    end, true, shared_compiles.for_build(), importer.telling(argv[1] ~= "check"))
  if result == nil then
    -- The compiler of a tool settling is the tree's: it cannot have moved,
    -- though files may have moved under the run.
    if settle then
      return not_built(handle, compile_trouble), false
    end
    -- The compile may have stopped before it recorded the tree's
    -- identities: take the compiler's from what is staged and parsed.
    -- That walk of `requires` may be partial; a truncated one differs
    -- from the tool's, so it errs toward a boot, never toward a miss.
    if learned.compiler == nil then
      local found, _ = identity.compiler_identity(handle.db)
      learned.compiler = found
    end
    local moved = reboot.compiler_moved(Store.meta("compiler"), learned.compiler) or reads_moved(handle)
    return not_built(handle, compile_trouble), moved
  end
  -- The new checker goes on past a module it refuses, to tell every refusal; a tool is not written from a tree it refused,
  -- unless it refused only files the tool carries none of ([`refusals.uncarried_only`]): tests, a root script, another app.
  local breaches = result.refused
  if refusals.uncarried_only(breaches, result.refusal_roots) then
    log:complain(refusals.text(breaches, result.refusal_roots or {}) .. "\n" .. refusals.written_without_uncarried())
  elseif #breaches > 0 then
    local moved: boolean = not settle and
      (reboot.compiler_moved(Store.meta("compiler"), learned.compiler) or reads_moved(handle))
    local edited = if moved then reboot.edited_reader(handle, result.own_refused or {}) else nil end
    -- A finding refused on a line that lost a marker of HEAD's names the marker. Required here, so that a build that
    -- refuses nothing never loads cosmic.git.
    local told = refusals.text(breaches, result.refusal_roots or {})
    local lost = require("internal.build.ceilings_base").lost_markers(handle.root, breaches)
    if #lost > 0 then told = told .. "\n" .. table.concat(lost, "\n") end
    if edited ~= nil then
      told = told .. "\n" .. edited .. " is part of the checker and differs from HEAD, so this is taken for a fault of that change; " ..
        "if the checker as it now stands takes what this tool refuses, run bin/zig build boot"
      moved = false
    end
    local root = handle.root
    told = not_built(handle, told, "the tree did not build, so no tool is written from it")
    -- Where a boot goes on from here, it makes the rewrites, by the tree's own rules; where the checker itself is what
    -- was refused, this tool's rules may be older than those it is to be held to.
    local FixMend = require("internal.build.fix.mend")
    local words = if moved or edited ~= nil then nil else FixMend.words(root, argv) end
    if words ~= nil then
      local made = FixMend.write(root, words, result.own_refused or {})
      for _, line in ipairs(FixMend.said(made)) do
        told = told .. "\n" .. line
      end
      if #made.written > 0 then
        told = told .. "\nrun cosmic fix again, which builds the tree as rewritten"
      end
    end
    return told, moved
  end
  local layout = build_paths.resolve(handle.root)
  -- A stale tool whose writer is not the tree's writes a tool that builds itself again at once with the tree's
  -- writer (`unsettled`), so it writes only what that tool runs on (`lean`), and no stamps: the settle writes both
  -- whole. The lean projection is written beside the projection, which a reader of it still finds whole, and goes
  -- once the tool is carried from it.
  local lean = not settle and not learned.code and learned.writer ~= nil and Store.meta("writer") ~= learned.writer
  local database_path = if lean then layout.projection .. ".lean" else layout.projection end
  local written, write_trouble =
    writer.write_result(handle, database_path, result, learned.code, nil, nil, lean)
  if not written then
    return closing(handle, write_trouble), false
  end
  -- The running tool's own [`writer.carried`], which may not be the
  -- tree's: the projection it carries is signed by that writer, and a
  -- tool it wrote whose writer differs writes itself again on re-entry
  -- (`unsettled`).
  local carried_path = layout.carried
  -- Required here: working the stamps out takes the harness's and the
  -- importer's code, which a start that rebuilds nothing never loads.
  -- A settling tool that carries the tree's code stamps by that, not by the name of its stamping code, which the stale
  -- tool that wrote it may have taken by an older definition.
  local stamping: (function(db: Sqlite.Handle): boolean, string)? = nil
  if learned.code then
    stamping = require("internal.build.stamps").fill_own
  elseif not lean then
    stamping = require("internal.build.stamps").fill
  end
  local carried, carry_trouble = writer.carried(database_path, carried_path, stamping)
  if lean then
    local _, _ = Fs.remove(database_path)
  end
  if not carried then
    return closing(handle, carry_trouble), false
  end
  local database, read_trouble = Fs.read(carried_path)
  if database == nil then
    return closing(handle, tostring(read_trouble)), false
  end
  local closed, close_trouble = work.close(handle)
  if not closed then
    return close_trouble, false
  end
  local installed = install(prefix, out, database)
  if installed ~= nil then
    return installed, false
  end

  -- The wait a verb's own summary never counts: it times the run the new
  -- tool makes.
  log:complain(string.format("rebuilt the tool in %.1f s (%s compiled, %d cached)",
    (Clock.monotonic_ns() - started) / Clock.seconds(1),
    plural.count(result.compiled, "module"), result.cached))
  local environment = running_in()
  environment[marker] = if settle then "2" else "1" end
  environment[marker_tool] = out
  return enter(out, argv, environment), false
end

--- Writes the stamps of the running tool's own database with its own code ([`internal.build.stamps`]), where only they are
--- missing ([`only_unstamped`]), and replaces this process with the tool that carries them, running `argv` again, as
--- `into` settling does but with nothing compiled or written again: the rows are the ones its own writer and compiler
--- made. Takes `handle` and closes it on every path. Returns only when it cannot, saying why.
local function restamp(handle: work.Handle, argv: {string}): string
  local started = Clock.monotonic_ns()
  local _phase <close> = Clock.phase("tool restamp")
  local refused = refusal(true)
  if refused ~= nil then
    return closing(handle, refused)
  end
  local prefix, prefix_trouble = artifact.trusted_prefix()
  if prefix == nil then
    return closing(handle, prefix_trouble)
  end
  local out, executable_trouble = Proc.executable()
  if out == nil then
    return closing(handle, tostring(executable_trouble))
  end
  local own, own_trouble = Store.own_database()
  if own == nil then
    return closing(handle, tostring(own_trouble))
  end
  local carried_path = build_paths.resolve(handle.root).carried
  local closed, close_trouble = work.close(handle)
  if not closed then
    return close_trouble
  end
  -- A tool whose own stamping code writes no stamps into its own database (it carries no internal.build.stamps, or records
  -- no `stamper` identity) would be as unstamped after as before: it says so, rather than entering a tool that refuses as still unsettled.
  local fill = require("internal.build.stamps").fill
  local function fill_or_refuse(db: Sqlite.Handle): boolean, string
    local filled, fill_trouble = fill(db)
    if not filled then return false, fill_trouble end
    if Stamp.read(Stamp.of, db) == nil then
      return false, "the tool's own stamping code wrote no stamps into its database; run bin/zig build boot"
    end
    return true, ""
  end
  local stamped_ok, stamp_trouble = writer.restamped(own, carried_path, fill_or_refuse)
  if not stamped_ok then
    return stamp_trouble
  end
  local database, read_trouble = Fs.read(carried_path)
  if database == nil then
    return tostring(read_trouble)
  end
  local installed = install(prefix, out, database)
  if installed ~= nil then
    return installed
  end
  log:complain(string.format("stamped the rebuilt tool in %.1f s",
    (Clock.monotonic_ns() - started) / Clock.seconds(1)))
  local environment = running_in()
  environment[marker] = "2"
  environment[marker_tool] = out
  return enter(out, argv, environment)
end

--- What `serialize` returns for a verb that only reads, which found
--- another run holding the rebuild lock: it has closed the working
--- database, and the verb goes on with its own code. No exit code is
--- negative.
local read_on <const> = -1

--- What `guard` returns in place of `read_on` where the tool is the
--- tree's, fresh but unsettled: the verb goes on with code as new as the
--- tree's, so its lookup builds as any does.
local read_on_fresh <const> = -2

--- The build directories of the trees this process's check of the tool
--- ([`reboot.stale_exit`]) went on in without holding the tool to them
--- ([`reboot.unchecked`]), each a tree however its root is spelled.
local unchecked_trees: mut {string:boolean} = {}

--- Whether this process has held the tool to the checkout it was built
--- from, from a tree that is not cosmic's own ([`reboot.stale_exit`]): it
--- does so once, before the first verb that asks, until
--- [`reboot.recheck`] asks again.
local checkout_held = false

--- Leaves the tree at `root` unchecked for the life of this process.
local function leave_unchecked(root: string)
  unchecked_trees[build_paths.resolve(root).directory] = true
end

--- Whether this process's check before a verb that only reads
--- ([`reboot.stale_exit`]) went on in the tree at `root` without
--- holding the tool to it: another run held its working database, or
--- that database was of another schema, so the check was skipped; or
--- another run held the rebuild lock while the tool was older than the
--- tree. The tool's code may then be older than the tree's, so for the
--- life of the process, or until [`reboot.recheck`] holds it to the
--- tree, nothing derived from it is written there: a lookup builds
--- nothing ([`rebuild.here`]), `cosmic lsp` stages nothing
--- ([`rebuild.stage`]), and each reads what is there.
function reboot.unchecked(root: string): boolean
  -- A directory that can have no build directory, as one the build home
  -- is beneath, was never checked, and so never left unchecked.
  local directory, _ = build_paths.optional(root)
  return directory ~= nil and unchecked_trees[directory] == true
end

--- Holds the tool of a process that goes on running, `cosmic lsp`, to
--- the tree at `root` again: forgets that the check before it went on
--- without doing so ([`reboot.unchecked`]), then makes it as
--- [`reboot.stale_exit`] does for a verb that only reads. Where another
--- run still holds the working database or the rebuild lock, the tree
--- stays unchecked and nothing else happens, so the caller tries again
--- later; where the tool is stale and the locks are free, this process
--- is replaced by the rebuilt tool running `argv` again and does not
--- return. Returns nil where the tool is the tree's or the check was
--- deferred, and otherwise the exit code of a check or a rebuild that
--- failed, having said why on stderr: the tree is then left unchecked,
--- as nothing this tool derives of it can be trusted. Where `root` is a
--- project, the tool is held to the checkout it was built from, as
--- [`reboot.stale_exit`] says: that is what is checked and rebuilt, and a
--- check deferred leaves the project staged by the tool as it is. With a
--- lean tool ([`reboot.lean_exit`]) that is told on stderr, and 3 returned. A rebuild that failed is
--- not made again, nor its reason said again, while the checkout has not changed, for two minutes. `before_enter`,
--- when given, is asked only once the rebuild has succeeded,
--- immediately before the exec, and nothing is written for the
--- successor earlier: it returns the environment entries the successor
--- is given, or nil and why the process is not to be replaced, which
--- fails the check. A process that dies during the rebuild leaves
--- nothing behind.
--- @param argv the command line, re-entered after a rebuild
--- @param seen how a test has the check see the running tool ([`reboot.Seen`])
--- @param before_enter asked just before the exec
function reboot.recheck(argv: {string}, root: string, seen?: reboot.Seen,
                        before_enter?: function(): {string:string}?, string): integer?
  local directory, _ = build_paths.optional(root)
  if directory ~= nil then unchecked_trees[directory] = nil end
  checkout_held = false
  entering, rechecking, attempted = before_enter, true, nil
  local code = reboot.stale_exit(argv, true, root, seen)
  entering, rechecking = nil, false
  local attempt = attempted
  if attempt ~= nil then failed_attempt = { state = attempt, at_ns = Clock.monotonic_ns() } end
  -- A root that can have no build directory (one the build home is in) stages nothing, so it needs no mark.
  if code ~= nil and directory ~= nil then unchecked_trees[directory] = true end
  -- A run that failed exits, which lets go of the rebuild lock it took; this process goes on.
  if code ~= nil then rebuild_lock.release() end
  -- A check that is made replaces a lean tool, so this one was not. What the tool lacks is no code, so the project is
  -- staged by it as it is.
  if code == nil and meta_of(writer.lean_key, seen) ~= nil then
    log:complain("this tool is a lean one, without the docs among others, and is not built again yet: another run may hold " ..
        "the checkout it was built from, or that checkout may be gone")
    return 3
  end
  return code
end

-- The rebuild lock ([`internal.build.rebuild_lock`]) is held by a run from the
-- moment it finds it must rebuild or boot the tool until it re-enters
-- the command on the tool it wrote, or exits. A `cosmic test` run holds
-- it already, from its start, and a sandboxed test worker never takes
-- it, since only the tree's own tool ([`tree.own_tool`]) rebuilds. A run
-- waits for its holder as long as it takes, as [`rebuild_lock.hold`]
-- does: that may be a whole `cosmic test` run, and a holder that dies
-- lets it go. A verb that only reads waits for none (`read_on`).

--- The meta a tool's database carries that tells one written apart
--- from another: a rebuild moves `boot_hash` (the tree's, which is why it
--- rebuilt), settling it moves `written_by` or `compiled_by`, and
--- writing its stamps alone (`restamp`) moves the row that binds them
--- (`stamp_of`). The projection's `projected` is no part of it, since a
--- tool does not carry it ([`internal.build.writer`]'s `carried`).
local identity_keys <const> = { "written_by", "compiled_by", "boot_hash", Stamp.of }

--- What `replaced` found comparing a tool's identity with the running
--- one's, inside [`Store.alone`].
local record Compared
  mut differs: boolean
end

--- Whether the program at `out` is no longer the one this process runs:
--- another run rebuilt the tool, and exec'd, between this run's start
--- and its taking the rebuild lock. Read from the database `out` carries,
--- set aside in the build directory while this run holds the lock; anything that
--- cannot be read gives false, and this run rebuilds as it would have.
local function replaced(root: string, out: string): boolean
  local bytes, _ = Fs.read(out)
  if bytes == nil then
    return false
  end
  local parts, _ = artifact.split(bytes)
  if parts == nil then
    return false
  end
  local probe = build_paths.resolve(root).probe
  local written, _ = Fs.write(probe, parts.database)
  if not written then
    return false
  end
  local db, _ = Sqlite.open(probe)
  if db == nil then
    local _, _ = Fs.remove(probe)
    return false
  end
  local rows, _ = db:rows("SELECT key, value FROM meta")
  local _, _ = db:close()
  local _, _ = Fs.remove(probe)
  if rows == nil then
    return false
  end
  local carried: mut {string:string} = {}
  for _, row in ipairs(rows) do
    -- A meta value is a blob column of any type a binary wrote.
    carried[row:text(1)] = row:as_text(2) or ""
  end
  -- The running tool's own, not a database a verb attached before
  -- [`stale_exit`] ran (the projection, whose meta Store.meta finds first).
  local compared: Compared = { differs = false }
  Store.alone(function()
    for _, key in ipairs(identity_keys) do
      if carried[key] ~= Store.meta(key) then
        compared.differs = true
      end
    end
  end)
  return compared.differs
end

--- Closes `handle` and replaces this process with the tool at `out`,
--- running `argv` again in this process's environment, its `marker`
--- as it was, or gone where it was let go of ([`running_in`]). Returns the exit code when it cannot.
local function reenter(handle: work.Handle, out: string,
                       argv: {string}): integer
  local closed, close_trouble = work.close(handle)
  if not closed then
    log:complain(close_trouble)
    return 5
  end
  log:complain(enter(out, argv, running_in()))
  return 3
end

--- Before a run rebuilds or boots the tool, takes the rebuild lock, so
--- that only one run in a checkout does so at a time. Returns nil, the
--- lock held and `handle` still open, when this run is to go on and
--- rebuild. Otherwise it has said why, closed `handle`, and returns the
--- exit code to return.
---
--- When another run holds the lock, this one closes `handle` (the holder
--- needs the working database to finish), says so, waits for the holder
--- to re-enter or exit, and replaces itself with the tool now in the
--- build directory,
--- running `argv` again. That tool is fresh when the holder's rebuild
--- landed; when it did not, the re-entered run takes the lock and
--- rebuilds itself. A run that takes the lock at once but finds the tool
--- there is no longer the one it runs (`replaced`) re-enters that
--- tool too, rather than rebuild from an older one.
---
--- A re-entered run keeps `marker` as it was, unless it let go of it: a run a reboot entered
--- that waits on a rebuild that failed refuses rather than rebuild, so
--- runs never rebuild one after another for good. The caller makes the
--- `marker` refusal (`refusal`) before it comes here, so a run that
--- would refuse never waits.
---
--- A verb that only reads (`reads`) never waits: where another run holds
--- the lock, it closes `handle`, says so once
--- ([`rebuild_lock.tell_not_waiting`]) and returns `read_on`, going on
--- with its own code.
local function serialize(handle: work.Handle, root: string,
                         argv: {string}, reads: boolean): integer?
  -- Tried at once, while this run holds the working database: a run
  -- holding the lock may be waiting for that database, so this run
  -- waits for the lock only once it has closed it.
  local taken, trouble = rebuild_lock.take(root, 0, "rebuild")
  if taken == nil then
    log:complain(closing(handle, trouble))
    return 5
  end
  local out, executable_trouble = Proc.executable()
  if out == nil then
    log:complain(closing(handle, tostring(executable_trouble)))
    return 5
  end
  if taken == "held" then
    if not replaced(root, out) then
      if rechecking then
        local state, state_trouble = staged_state(handle)
        if state == nil then
          log:complain(closing(handle, state_trouble))
          return 5
        end
        local last = failed_attempt
        if last ~= nil and last.state == state and Clock.monotonic_ns() - last.at_ns < RETRY_NS then
          local _, _ = work.close(handle)
          return 3
        end
        attempted = state
      end
      return nil
    end
    -- Another run's rebuild landed before this one took the lock: enter
    -- it rather than rebuild again from this older tool.
    rebuild_lock.release()
    log:complain("another cosmic run in this checkout rebuilt the tool; entering it")
    return reenter(handle, out, argv)
  end
  local closed, close_trouble = work.close(handle)
  if not closed then
    log:complain(close_trouble)
    return 5
  end
  if reads then
    rebuild_lock.tell_not_waiting(argv[1] or "cosmic", root)
    return read_on
  end
  local waited, wait_trouble = rebuild_lock.wait(root, "rebuild",
    rebuild_lock.holder(root) .. "; waiting for it" .. rebuild_lock.suffix(root))
  if not waited then
    log:complain(wait_trouble)
    return 5
  end
  -- Released at once: the run entered below takes it again if it must.
  rebuild_lock.release()
  log:complain(enter(out, argv, running_in()))
  return 3
end

--- Runs `root/bin/zig build boot`, of the host's core alone when
--- `host_only` and of every core when not ([`reboot.boot_command`]), having
--- said `why`, its output on stderr so a verb's own stdout stays its own,
--- then replaces this process with the tool the boot wrote
--- ([`internal.build.paths`]' `tool`), running `argv` again in `run_in` with the
--- `marker` set to `entered`. Returns only when it cannot, saying why.
local function boot(root: string, argv: {string}, host_only: boolean, why: string,
                    run_in: mut {string:string}, entered: string): string, boolean
  local command = table.concat(reboot.boot_command("bin/zig", host_only), " ")
  -- A binding header the boot would refuse is refused here, before minutes of zig.
  local headers: mut {string:string} = {}
  for _, derivation in ipairs(gen_syscalls.targets) do
    local text, _ = Fs.read(root .. "/" .. derivation.target.header)
    if text ~= nil then headers[derivation.target.header] = text end
  end
  local fd_test, _ = Fs.read(root .. "/core/artifact_fd_test.tl")
  local prechecked = gen_syscalls.prechecked(headers, fd_test)
  local refused = prechecked.refused
  if refused ~= nil then
    -- Only this tool's own reader may refuse: a tree whose reader moved may take what this one does not.
    local own, _ = Store.source("internal.build.gen_syscalls")
    local tree_reader, _ = Fs.read(root .. "/internal/build/gen_syscalls.tl")
    if own ~= nil and own == tree_reader then
      return refused .. "; fix it and run this again (" .. command ..
        " was not started; run it yourself to boot all the same)", false
    end
    log:complain(refused .. " (by this tool's internal/build/gen_syscalls.tl, which the tree's has replaced; booting all the same)")
  end
  for _, note in ipairs(prechecked.notes) do
    log:complain(note)
  end
  -- The rebuild takes minutes with cold caches (about 3 on a 4-vCPU VM), so a caller can put it in the background at once.
  log:complain(why .. "; running " .. command .. " (a cold rebuild takes a few minutes)")
  -- The boot takes the rebuild lock (internal/build/zig.tl), which a guard
  -- calling this holds: handed on, rather than waited for.
  local boot_environment: mut {string:string} = {}
  for name, value in pairs(if rebuild_lock.holds(root) then rebuild_lock.hand(run_in, root) else run_in end) do
    boot_environment[name] = value
  end
  local FixMend = require("internal.build.fix.mend")
  boot_environment[FixMend.handed] = FixMend.text(FixMend.words(root, argv))
  -- The mark an earlier boot's stage left would say that this one's refused the tree where it never ran.
  local mark = build_paths.resolve(root).refused
  local _, _ = Fs.remove(mark)
  local result, trouble = Child.run(reboot.boot_command(root .. "/bin/zig", host_only),
    { timeout_ns = Child.FOREVER, cwd = root, env = boot_environment, stdout = 2 })
  if result == nil then
    return command .. ": " .. tostring(trouble), false
  end
  -- The boot's stage, seeded or zig's, refused the tree and said why (internal/build/zig.tl's `refused_status`). With no
  -- mark, it is internal/build/zig.tl that the pinned release refused.
  local marked, _ = Fs.status(mark)
  if result.code == exit_status.uncompiled and marked ~= nil and marked.exists then
    return command .. " refused the tree with its own checker, as it said above; fix that and run this again", true
  end
  if not result.ok then
    return command .. " failed; fix what it reports and run this again", false
  end
  local tool = build_paths.resolve(root).tool
  run_in[marker] = entered
  run_in[marker_tool] = tool
  return enter(tool, argv, run_in), false
end

--- Rebuilds the core with `root/bin/zig build boot`, as the running tool's
--- own cores ask ([`reboot.boot_command`]), whose output goes to
--- stderr so a verb's own stdout stays its own, then replaces this process
--- with the tool the boot wrote ([`internal.build.paths`]' `tool`), running `argv`
--- again.
--- It is handed no handle: the caller closes its working database
--- first, since the boot writes it ([`reboot.guard`] does).
--- `environment` is what both run in, this process's by default.
--- Returns only when it cannot, saying why, and whether the boot's own
--- checker refused the tree, which it has said itself.
local function boot_stale(root: string, argv: {string}, environment?: mut {string:string}): string, boolean
  local run_in = environment or running_in()
  local running, _ = Proc.executable()
  if stage_of(run_in, running) ~= nil then
    return "the tool is still stale after a reboot", false
  end
  return boot(root, argv, host_only_tool(), "the core is stale", run_in, "1")
end

--- [`boot_stale`]: why the boot did not re-enter `argv`, where it returns.
function reboot.boot_into(root: string, argv: {string},
                          environment?: mut {string:string}): string
  local trouble, _ = boot_stale(root, argv, environment)
  return trouble
end

--- What a Teal rebuild does once it has failed with `trouble`; `moved`
--- is whether the failure was a compile that failed while the tree's
--- compiler differs from the tool's ([`reboot.compiler_moved`]), or while
--- the code that reads and checks does (the rules it holds a tree to,
--- internal.build.positions among them, which the compiler's identity leaves to
--- [`code_identity.coded`]): the second result of `into`. Returns the
--- exit code, having said why.
---
--- A failure while the compiler has not moved is the tree's own error,
--- and is said as it is. When it has, the tool's checker may simply not
--- understand what the tree's compiler modules now do (a stale tool's
--- result for a call it has no rule for is `T (unresolved generic)`),
--- so no rebuild by it can finish and a boot is what mends it: the path
--- a core change takes, unless `COSMIC_AUTO_BOOT=0` says to refuse
--- ([`reboot.auto_boot`]). Only a failure boots, not every edit to a
--- compiler module, most of which change nothing a compile stores, and none
--- where the refused file is an edited one of the checker's own ([`reboot.edited_reader`]).
--- The caller has closed its working database ([`reboot.boot_into`]).
--- `environment` is what the boot runs in, this process's by default.
--- A boot that starts re-enters `argv` and does not return here.
function reboot.rebuild_failed(root: string, argv: {string},
                               trouble: string, moved: boolean,
                               environment?: {string:string}): integer
  if not moved then
    log:complain(trouble)
    local file = argv[1]
    if file ~= nil and file:sub(-3) == ".tl" then
      -- A script that needs none of the tree's modules can still run, on the tool's copy of the stdlib, if asked.
      log:complain("a file that requires only cosmic.* modules runs without the tree as `cosmic --standalone " ..
          file .. "`, on this tool's copy of the standard library, which may not be the tree's")
    end
    return 3
  end
  if not reboot.auto_boot(environment) then
    log:complain(trouble)
    log:complain(core_refusal())
    return 3
  end
  log:complain("the tool cannot compile the tree and its compiler or checker has moved; " ..
      "booting it instead of rebuilding")
  local booted, refused = boot_stale(root, argv, environment) -- checked: not_assignable
  -- Only a boot that failed returns: the compile failure it was to mend
  -- is then the first thing the person needs, unless the boot's checker,
  -- the tree's own, refused the tree and said why itself.
  if not refused then log:complain(trouble) end
  log:complain(booted)
  return 3
end

--- Whether the tool is as new as cosmic's own tree, whose working database is `db`, and settled: the case where
--- [`reboot.guard`] returns nil at once, rebuilding and re-entering nothing. Unlike the guard it writes nothing, so it
--- reads a database it does not hold ([`work.settled_read`]).
function reboot.settled(db: Sqlite.Handle): boolean
  local fingerprint, _ = identity.hash_over(db, "1")
  return fingerprint ~= nil and fingerprint == (meta_of("boot_hash") or "") and not unsettled()
end

--- The staleness guard every verb that builds the tree applies once
--- it has staged it, before it compiles anything: `cosmic <file.tl>`,
--- `cosmic test`, and through [`reboot.stale_exit`] the read-only verbs.
--- A stale tool would check and compile the tree with a checker the
--- tree no longer agrees with, and run embedded `cosmic.*` and `internal.build.*`
--- code from an old tree. When only Teal moved, the tool rebuilds itself
--- and re-enters `argv`; when the C core moved, it has zig boot it,
--- unless `COSMIC_AUTO_BOOT=0` says to refuse; so does a rebuild whose
--- compile fails once the compiler's modules moved
--- ([`reboot.rebuild_failed`]). Only the tree's own tool
--- ([`tree.own_tool`]) does either; another refuses with
--- `foreign_refusal`, rebuilding nothing, and so does the checked
--- suite's sanitized tool, with [`sanitized_refusal`]. A fresh tool of the tree's
--- own whose database another writer wrote (`unsettled`) writes itself
--- again, as a rebuild does, and re-enters `argv` (where only its stamps
--- are missing, it writes those alone: `restamp`); so does one a
--- rebuild just wrote that is stale by its own code, which a rebuild
--- across a change to the fingerprint itself leaves. Each takes the
--- rebuild lock first (`serialize`): a run that finds another rebuilding
--- waits for it and re-enters `argv` on the tool it wrote.
---
--- `handle` is the working database of `root`, which must be cosmic's
--- own tree ([`tree.standing`]), open and staged. Returns nil when the tool
--- is fresh, handing `handle` back open for the caller to go on with.
--- Otherwise it has said why on stderr and closed `handle`, and returns
--- the exit code the caller returns at once: 3 for a refusal, or a
--- rebuild or boot that failed, and 1 when the check itself failed.
--- With `reads`, for a verb that only reads, it waits for no run holding
--- the rebuild lock: where one does, it closes `handle`, says so once,
--- and returns -1 (`read_on`), or -2 (`read_on_fresh`) for a tool as new
--- as the tree but unsettled, the verb going on with its own code.
--- `seen` is [`reboot.Seen`].
--- @param argv the command line, re-entered after a rebuild
function reboot.guard(handle: work.Handle, root: string,
                      argv: {string}, reads?: boolean, seen?: reboot.Seen): integer?
  local state, state_trouble = state_of(handle, seen)
  if state == nil then
    log:complain(closing(handle, state_trouble))
    return 5
  end
  if state == "fresh" and not unsettled(seen) then
    return nil
  end
  local tool: string? = nil
  if seen ~= nil then tool = seen.tool end
  local own, own_tool_trouble = tree.own_tool(root, tool)
  if own == nil then
    log:complain(closing(handle, own_tool_trouble))
    return 5
  end
  if own and sanitized(root, tool) then
    log:complain(closing(handle, sanitized_refusal()))
    return 3
  end
  if state == "fresh" then
    if not own then
      return nil
    end
    local refused = refusal(true, seen)
    if refused ~= nil then
      log:complain(closing(handle, refused))
      return 3
    end
    -- A lean tool ([`writer.lean_key`]) holds none of what a reader asks for: a reader waits for the run that
    -- builds it again rather than read on with it, but an editor's session, which cannot wait, goes on.
    local waited = serialize(handle, root, argv, reads == true and (rechecking or meta_of(writer.lean_key, seen) == nil))
    if waited == read_on then
      return read_on_fresh
    end
    if waited ~= nil then
      return waited
    end
    if only_unstamped(seen) then
      -- This builds nothing, so a failure is not held against the checkout.
      attempted = nil
      log:complain(restamp(handle, argv))
      return 3
    end
    log:complain("the tool's database was built by other code than its own; building it again")
    local trouble, _ = into(handle, argv, true)
    log:complain(trouble)
    return 3
  end
  if not own then
    log:complain(closing(handle, foreign_refusal))
    return 3
  end
  if state == "core" then
    local environment: {string:string}? = nil
    if seen ~= nil then environment = seen.environment end
    if not reboot.auto_boot(environment) then
      log:complain(closing(handle, core_refusal()))
      return 3
    end
    if entered_by(seen) ~= nil then
      -- Named before the handle closes: which modules the tool lacks as the tree has them, or that the
      -- core itself differs, so a caller sees what to run (a run started again, `bin/zig build boot`).
      local moved = stale_reason.of(handle)
      if moved == "" then
        moved = " (the core differs from the tree's: `bin/zig build boot` rebuilds it)"
      end
      log:complain(closing(handle, "the tool is still stale after a reboot" .. moved))
      return 3
    end
    local waited = serialize(handle, root, argv, reads == true)
    if waited ~= nil then
      return waited
    end
    local closed, close_trouble = work.close(handle)
    if not closed then
      log:complain(close_trouble)
      return 5
    end
    log:complain(reboot.boot_into(root, argv))
    return 3
  end
  -- state == "teal"
  -- A rebuild records the tree's fingerprint by the rebuilding tool's
  -- own internal.build.identity, so when the tree moved what that fingerprint covers
  -- (`is_tool`, `record_fingerprint`) the tool it wrote is stale by its
  -- own code. internal.build.identity is in the writer's identity (`writer_roots`),
  -- so that tool is `unsettled` too: it builds itself again, once, as a
  -- fresh unsettled tool does, keyed and signed by what its own code,
  -- which is the tree's ([`carries_tree_code`]), takes of the tree, rather
  -- than refusing; `into` sets the marker to "2", so a tool stale after
  -- that refuses.
  local settle = entered_by(seen) == "1" and unsettled(seen)
  local refused = refusal(settle, seen)
  if refused ~= nil then
    -- What still differs says whether the tree moved after the rebuild
    -- read it (an edit while the command ran), which a run started again
    -- rebuilds, or the rebuild wrote a tool that is not the tree's.
    if not settle then
      refused = refused .. stale_reason.of(handle) ..
        "; where a module changed after the rebuild read it, running the command again rebuilds the tool"
    end
    log:complain(closing(handle, refused))
    return 3
  end
  local waited = serialize(handle, root, argv, reads == true)
  if waited ~= nil then
    return waited
  end
  if settle then
    log:complain("the tool's database was built by other code than its own; building it again")
    local trouble, _ = into(handle, argv, true)
    log:complain(trouble)
    return 3
  end
  log:complain("the tool is stale; rebuilding it from the tree" .. stale_reason.of(handle))
  local trouble, moved = into(handle, argv, false)
  return reboot.rebuild_failed(root, argv, trouble, moved)
end

--- What says which files the running tool is older than, for a process that serves others until it is replaced (a `cosmic
--- lsp` that listens): a digest of `home`, the checkout it was built from ([`fresh_tool.checkout`]), as it stands
--- ([`staged_state`]), by which the caller knows the files a rebuild failed on. Nil where the tool is the checkout's, which
--- is then held to it, and nil where no rebuild can put it right now: another run holds the checkout's rebuild lock or its
--- working database, or the tool rebuilds nothing. A tool that is not known to be the checkout's leaves it unchecked
--- ([`reboot.unchecked`]). It stages the checkout where a file moved, and rebuilds nothing: [`reboot.recheck`] does.
--- @param seen how a test has the check see the running tool ([`reboot.Seen`])
function reboot.outdated(home: string, seen?: reboot.Seen): string?
  local directory, _ = build_paths.optional(home)
  if directory == nil then return nil end
  if not reboot.unchecked(home) and fresh_tool.reads_fresh(home, seen) and not unsettled(seen) then
    return nil
  end
  local standing, _ = reboot.standing(home, seen)
  if standing == nil or not standing.own then return nil end
  unchecked_trees[directory] = true
  local tried, _ = work.try_open_remaking(home)
  if tried == nil then return nil end
  local handle = tried.handle
  if handle == nil then return nil end
  local state: reboot.State? = nil
  local digest: string? = nil
  local staged, _ = work.stage(handle, standing)
  if staged ~= nil then
    state, _ = state_of(handle, seen)
    digest, _ = staged_state(handle)
  end
  local _, _ = work.close(handle)
  if state == nil then return nil end
  if state == "fresh" and not unsettled(seen) then
    unchecked_trees[directory] = nil
    return nil
  end
  local environment: {string:string}? = nil
  local tool: string? = nil
  if seen ~= nil then environment, tool = seen.environment, seen.tool end
  if sanitized(home, tool) or (state == "core" and not reboot.auto_boot(environment)) then
    return nil
  end
  local elsewhere, _ = rebuild_lock.held_elsewhere(directory)
  return if elsewhere == false then digest else nil end
end

--- What the tree at `root` is to the running tool, as `seen` has the tool
--- ([`reboot.Seen`]): [`tree.standing`] for the tool's `built_from` and the
--- path it was started as. A verb that stages the tree asks this once, on
--- the way into [`reboot.stale_exit`], and again only if it stages.
function reboot.standing(root: string, seen?: reboot.Seen): tree.Standing?, string
  local started_as: string? = nil
  if seen ~= nil then started_as = seen.tool end
  return tree.standing(root, meta_of("built_from", seen), started_as)
end

--- The checkout the running tool holds itself to from a tree that is not
--- cosmic's own, as `seen` has the tool ([`tree.checkout`]), and its standing.
local function checkout_of(seen?: reboot.Seen): string?, tree.Standing?
  local tool: string? = nil
  if seen ~= nil then tool = seen.tool end
  local built = meta_of("built_from", seen)
  local standing = tree.checkout(built, tool)
  if standing == nil then return nil, nil end
  return built, standing
end

--- Builds a lean tool ([`writer.lean_key`]) again before it runs `argv`, whatever the verb and wherever it is run:
--- it holds none of what a reader or a program asks for (docs, links, CA roots, notices), so no other path that goes on
--- unchecked, a run in a project or one that finds the working database busy among them, may run with it. Waits
--- for the rebuild lock and settles in the checkout the tool was built from ([`reboot.guard`]), re-entering `argv`.
--- A `cosmic lsp` that goes on with a session is not brought here: it settles before the first message it was handed, by
--- [`reboot.recheck`], and where that check is not made it tells the person and serves with what the tool has.
--- Nil for a tool that is not lean, or for `--version`, which reads only the file the tool runs from and so runs on
--- a lean tool whose settle the tree refuses; else the exit code, having said why: the caller goes on past it only to
--- print help ([`cmd.cosmic.dispatch`]), which says what it lacks.
function reboot.lean_exit(argv: {string}, seen?: reboot.Seen): integer?
  if meta_of(writer.lean_key, seen) == nil or argv[1] == "--version" or argv[1] == "version" then
    return nil
  end
  local checked = if seen ~= nil then seen.environment[start_checking] else sys.getenv(start_checking) end
  local running = if seen ~= nil then seen.tool else Proc.executable() end
  if checked ~= nil and checked == running then
    return nil
  end
  local home, standing = checkout_of(seen)
  if home == nil or standing == nil then
    log:complain("this tool is a lean one, written to build itself again, and the checkout it was built from " ..
        "is gone; run `bin/zig build boot` there")
    return 3
  end
  local handle, open_trouble = work.open(home, nil, "building a lean tool again before " .. (argv[1] or "the command"))
  if handle == nil then
    log:complain(open_trouble)
    return 5
  end
  local staged, stage_trouble = work.stage(handle, standing)
  if staged == nil then
    log:complain(closing(handle, stage_trouble))
    return 5
  end
  local code = reboot.guard(handle, home, argv, false, seen)
  if code == nil then
    log:complain(closing(handle, "the checkout at " .. home .. " does not build this lean tool again; " ..
        "run `bin/zig build boot` there"))
    return 3
  end
  -- A settle that went through replaced this process; one that failed leaves a tool that runs only `--version`, `help`
  -- ([`cmd.cosmic.dispatch`] goes on with it past this), and a session.
  log:complain("this lean tool runs nothing but `--version` and `help` until it is built again: fix what failed above, or run " ..
      "`bin/zig build boot` in " .. home)
  return code
end

--- Boots every core for a command that needs one the running tool lacks,
--- a tool of the host's core alone ([`artifact.host_only`]) asked for a
--- portable program, and replaces this process with the tool that boot
--- wrote, running `argv` again: `bin/zig build boot -Dboot-cores=all` in
--- the checkout the tool was built from. The tool is of every core from
--- then on, and so is each boot it starts ([`reboot.boot_command`]). The
--- caller has found the tool host-only, and holds no lock and no database
--- of the checkout.
---
--- Only that checkout's own tool boots ([`checkout_of`]), and not under
--- `COSMIC_AUTO_BOOT=0` ([`reboot.auto_boot`]). It boots once: a process
--- this boot entered (the `marker` is `every_core`) runs a tool still
--- host-only after it, and boots nothing. One a rebuild or a boot of a
--- stale tool entered boots, since a tool is often both stale and
--- host-only, after an edit or a pull. Nor does it wait for another run
--- that holds the checkout's rebuild lock, a `cosmic test` there above
--- all, whose own tests run this command and whose lock the boot would
--- wait on for good. In each of those it returns nil, for the caller
--- to say what it lacks. Otherwise it returns only when the boot failed
--- or its tool could not be entered, saying why.
--- @param argv the command line, re-entered after the boot
--- @param seen how a test has it see the running tool ([`reboot.Seen`]):
---   the path it runs as and the checkout it records
--- @param environment what says whether it boots and what entered it, and
---   what the boot and the tool it enters run in, this process's by default
function reboot.every_core_into(argv: {string}, seen?: reboot.Seen,
                                environment?: mut {string:string}): string?
  local home, _ = checkout_of(seen)
  if home == nil then return nil end
  local started_as: string? = nil
  if seen ~= nil then started_as = seen.tool end
  -- The boot would write the tool of the shared build directory ([`sanitized_refusal`]).
  if sanitized(home, started_as) then return nil end
  local entered: string?
  if environment ~= nil then
    local running, _ = Proc.executable()
    if seen ~= nil then running = seen.tool end
    entered = stage_of(environment, running)
  else
    entered = entered_by()
  end
  if not reboot.auto_boot(environment) or entered == every_core then
    return nil
  end
  local directory, _ = build_paths.optional(home)
  if directory == nil then return nil end
  local elsewhere, _ = rebuild_lock.held_elsewhere(directory)
  if elsewhere ~= false then return nil end
  return (boot(home, argv, false, "this tool carries the host's core alone, and a portable program " ..
      "needs every core (--host builds for this host with none of them)", environment or running_in(), every_core))
end

--- The staleness guard for a verb that runs `internal.build.*` Teal this binary
--- embedded at its own boot before, or without, compiling the tree
--- itself -- `docs`, `uses`, `help`, `todos`, `fix`, and the
--- `fresh` ones, `lsp` among them ([`cmd/cosmic/verb_spec.tl`]). `fix` compiles
--- the tree after this check, with the code the check holds to it. Inside
--- cosmic's own tree, an edit to that Teal is otherwise invisible
--- until `bin/zig build boot`, where `AGENTS.md` (step 3) promises an
--- edit to Teal rebuilds on its own.
---
--- The fresh case -- overwhelmingly the common one for a read-only
--- verb run again and again while nothing changed -- stats the tool's
--- recorded files and discovery directories ([`work.tool_moved`]). A
--- membership change takes the same full stage as an edit to a known file.
--- When neither moved, the `boot_hash` that same last stage recorded into
--- `meta` ([`identity.recorded_boot_hash`]) still describes `tool` exactly,
--- so it is read back rather than recomputed. Only when something moved,
--- or the database has no
--- recorded `boot_hash` yet (a fresh build directory, or one nothing has staged
--- for), does this fall back to [`work.stage`]'s directory walk and
--- [`reboot.guard`] -- the same path `cosmic test` always takes.
---
--- A verb that only reads (`reads` in [`cmd/cosmic/verb_spec.tl`]) never
--- waits here for another run that holds the working database's write
--- lock, whatever that run is: a build or a test run, which checks the
--- tool against the tree as it goes; a lookup's own build or `cosmic
--- lsp`'s stage, which stage the tree and check no tool; or a boot,
--- which writes a newer tool. This check is skipped, said once on stderr
--- ([`work.tell_busy`]), and the verb goes on with this binary's code,
--- stale or not, reading what that run last committed, which a newer
--- tool may have written. A database of another schema that another run
--- may be using, holding its write lock or the checkout's rebuild lock,
--- is skipped so too, said as [`work.tell_other_schema`] says. Where the
--- locks are free, the check is as for any verb, a database of another
--- schema made again as a build makes it ([`work.try_open_remaking`]).
--- Nor does it wait for another run that holds the checkout's rebuild
--- lock, a whole `cosmic test` run above all: where the tool is stale,
--- it rebuilds nothing, says so once
--- ([`rebuild_lock.tell_not_waiting`]), and goes on with this binary's
--- code as above, saying once too that the code is older than the
--- tree's. A tool as new as the tree but unsettled goes on so too. A verb
--- that writes waits for either lock, as its build would. Where it went
--- on without holding the tool to the tree, the verb's lookup builds
--- nothing ([`reboot.unchecked`]).
---
--- What such a reader reads, another run, of a newer tool or an older
--- one, may have written with code other than its own. So the working
--- database records the boot hash of the code that staged it
--- ([`work.other_code`]), and the projection the writer and the compiler
--- that wrote it ([`writer.other_code`]), and a reader whose code is
--- other than that says so once and reads none of it: `todos` lists no
--- TODO, `docs`, `uses` and `help` read the binary's own
--- databases alone, and `cosmic lsp`, which runs for good and so reads
--- them at every stage and hover once a boot or a rebuild has moved the
--- tool on, finds no module in the one and no docs in the other. `sql`
--- shows the rows as stored, taking them to mean nothing.
---
--- Where the tree is not cosmic's own (a project, or `ci/`), the tool is
--- held instead to the checkout it was built from, when it is that
--- checkout's own tool ([`checkout_of`]): [`bin/cosmic`] runs it from any
--- directory, and a project run with a tool older than its checkout would
--- otherwise run the checkout's old code without a word. That check is
--- made once in a process ([`reboot.recheck`] makes it again), and as for a
--- verb that only reads whatever the verb is. It waits for no run in the
--- checkout and says nothing of one: where another run holds the
--- checkout's rebuild lock (a `cosmic test` there, whose own tests start
--- this program in projects) or its working database, the project run goes
--- on unchecked, as it does where that database cannot be opened.
---
--- Returns as [`reboot.guard`] does for the tree at `root`, the working
--- directory by default: nil to go on, when the tool is fresh or is held
--- to no tree, or an exit code to return at once, having said why.
--- @param argv the command line, re-entered after a rebuild
--- @param seen how a test has the check see the running tool ([`reboot.Seen`])
function reboot.stale_exit(argv: {string}, reads?: boolean, root?: string,
                           seen?: reboot.Seen): integer?
  local at = root
  if at == nil then
    local found, root_trouble = Fs.absolute(".")
    if found == nil then
      log:complain(tostring(root_trouble))
      return 5
    end
    at = found
  end
  local standing, own_trouble = reboot.standing(at, seen)
  if standing == nil then
    log:complain(own_trouble)
    return 5
  end
  local away: string? = nil
  local waits_for_none = reads == true
  if not standing.own then
    local home, home_standing = checkout_of(seen)
    if home == nil or home_standing == nil or checkout_held then
      return nil
    end
    checkout_held = true
    -- A run in the checkout holds its rebuild lock for as long as it
    -- runs: a `cosmic test` there above all, whose tests start this
    -- program in projects of their own, unsandboxed ones finding the
    -- checkout's build directory through their build home. The project
    -- run leaves the checkout to that run, unchecked and saying nothing,
    -- since what it would say is not about the project.
    local directory, _ = build_paths.optional(home)
    if directory == nil then
      return nil
    end
    local elsewhere, _ = rebuild_lock.held_elsewhere(directory)
    if elsewhere ~= false then
      return nil
    end
    -- The checkout's working database is read first without writing it
    -- ([`work.tool_read_unwritten`]): opened as a stage opens it, it would
    -- count a run and commit, so a project run with a fresh tool would
    -- change the checkout's database, which nothing outside it asked to.
    -- Only a tool that may be stale, or unsettled, opens it for the stage
    -- and the guard below.
    if fresh_tool.reads_fresh(home, seen) and not unsettled(seen) then
      return nil
    end
    away, at, standing, waits_for_none = home, home, home_standing, true
  end
  local handle: work.Handle
  if waits_for_none then
    local tried, try_trouble = work.try_open_remaking(at)
    if tried == nil then
      -- The checkout's database is not the project's to fail on.
      if away ~= nil then return nil end
      log:complain(try_trouble)
      return 5
    end
    local held = tried.handle
    if held == nil and away ~= nil then
      -- Another run in the checkout holds its database (a lookup's
      -- build, say): as above, the project run goes on unchecked.
      return nil
    end
    if held == nil then
      local working = build_paths.resolve(at).working
      local other = tried.other_schema
      if other ~= nil then
        work.tell_other_schema(argv[1] or "cosmic", working, other, at)
      else
        work.tell_busy(argv[1] or "cosmic", working)
      end
      leave_unchecked(at)
      return nil
    end
    handle = held
  else
    local opened, open_trouble = work.open(at, nil, "checking the tool against the tree before " .. (argv[1] or "the command"))
    if opened == nil then
      log:complain(open_trouble)
      return 5
    end
    handle = opened
  end

  local moved, moved_trouble = work.tool_moved(handle)
  if moved == nil then
    log:complain(closing(handle, moved_trouble))
    return 5
  end
  local fresh = false
  if not moved then
    local recorded, recorded_trouble = identity.recorded_boot_hash(handle.db)
    if recorded == nil and recorded_trouble ~= "" then
      log:complain(closing(handle, recorded_trouble))
      return 5
    end
    fresh = recorded ~= nil and recorded == (meta_of("boot_hash", seen) or "")
    -- A tool that is not the tree's own never settles ([`reboot.guard`]),
    -- so only the tree's own is sent there to.
    if fresh and unsettled(seen) then
      local tool: string? = nil
      if seen ~= nil then tool = seen.tool end
      local own, _ = tree.own_tool(at, tool)
      fresh = own == false
    end
  end
  if not fresh then
    -- TODO: a reader stages here with its own code before it knows
    -- whether the tool is stale, so a stale reader writes stage rows,
    -- the TODO index among them, while another run's `cosmic test`
    -- holds the rebuild lock, before `serialize` finds it held. It waits
    -- on the tree's fingerprint taken without a stage (from the files'
    -- stats against the rows), so a reader that finds the tool stale and
    -- the lock held goes on before it writes.
    local staged, stage_trouble = work.stage(handle, standing)
    if staged == nil then
      log:complain(closing(handle, stage_trouble))
      return 5
    end
    local code = reboot.guard(handle, at, argv, waits_for_none, seen)
    if code == read_on then
      local tree_named = if away ~= nil then away .. ", the checkout it was built from" else "the tree" end
      log:complain((argv[1] or "cosmic") .. ": this tool is older than " .. tree_named ..
          ", so what it answers comes from its own older code")
      leave_unchecked(at)
      return nil
    end
    if code == read_on_fresh then
      return nil
    end
    if code ~= nil then
      return code
    end
  end
  local closed, close_trouble = work.close(handle)
  if not closed then
    log:complain(close_trouble)
    return 5
  end
  return nil
end

--- The check before a verb that holds the tool only to cosmic's own tree,
--- as it builds it ([`reboot.guard`]): `cosmic <file.tl>`, `test`, `build`
--- and `fix`. Where `root` is not cosmic's own, it holds the tool to the
--- checkout it was built from, as [`reboot.stale_exit`] does; where it
--- is, or `root` cannot be held to the tool, it returns nil at once, the
--- verb's own guard or its own reading of the tree saying the rest.
--- @param argv the command line, re-entered after a rebuild
--- @param seen how a test has the check see the running tool ([`reboot.Seen`])
function reboot.checkout_exit(argv: {string}, root: string, seen?: reboot.Seen): integer?
  local standing, _ = reboot.standing(root, seen)
  if standing == nil or standing.own then
    return nil
  end
  return reboot.stale_exit(argv, true, root, seen)
end

return reboot
