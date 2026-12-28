--- Rebuilds a stale tool from the tree it is stale against and re-enters it.
---
--- Cosmic builds itself, so the tool is also an artifact of the tree. When only Teal differs, the tool projects a new
--- database, combines it with the exact retained portable prefix, atomically replaces the same logical artifact, and
--- re-enters the original argv once. When the rebuilt tool's writer is not the code that wrote its database, that
--- tool writes the database again itself and re-enters once more, so a rebuild lands on the bytes a boot writes.
---
--- When a core input differs, only zig can rebuild it. Unless `COSMIC_AUTO_BOOT=0` refuses auto-boot
--- ([`reboot.auto_boot`]), the tool runs `bin/zig build boot` (with arguments from [`reboot.boot_command`]) and
--- re-enters the original argv on the tool that boot wrote. A Teal rebuild whose compile fails after the compiler's
--- own modules, or the checker and its rules, changed is also treated as a core change, because the stale tool's
--- compiler cannot be trusted to compile what the tree now means ([`reboot.rebuild_failed`]).
---
--- A boot started for any of those reasons builds the cores the running tool carries. One command asks for more:
--- `cosmic build` of a portable program on a tool carrying only the host's core boots every core and re-enters
--- ([`reboot.every_core_into`]).
---
--- Rule for the working database handle: any function here that takes the handle and stops the command closes it
--- first. This applies to `into` on every path and to [`reboot.guard`] whenever it returns an exit code. Only
--- [`reboot.guard`] returning nil ("go on") leaves the handle open. [`reboot.boot_into`] takes no handle and requires
--- the database to be closed already.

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
local importer = require("internal.build.importer")
local refusals = require("internal.build.refusals")
local page_tool = require("internal.build.page_tool")
local Wasm = require("internal.cosmic.wasm")
local plural = require("lang.plural")
local rebuild_lock = require("internal.build.rebuild_lock")
local stale_reason = require("internal.build.stale_reason")
local shared_compiles = require("internal.build.shared_compiles")
local Stamp = require("internal.build.stamp")
local tree = require("internal.build.tree")
local work = require("internal.build.work")
local fresh_tool = require("internal.build.fresh_tool")
local run_stamp = require("internal.build.run_stamp")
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

--- Environment variable set in the re-entered process so a tool that is still stale after a reboot refuses instead of
--- rebooting again. Its value is "1" after a rebuild or a boot, "2" after the rebuilt tool's own writer rewrites the
--- database (`unsettled`), or `every_core` after booting every core ([`reboot.every_core_into`]). A command asks for
--- every core once, and a rebuild or boot of a stale tool may come before it in the same run.
local marker = "COSMIC_REBOOTED"

--- Environment variable set beside `marker` to the PID of the process that re-entered the tool, which keeps its PID
--- across the exec. Child processes inherit both variables, but `marker` applies only in the process named here: a
--- reboot in the parent does not stop a child's tool from rebuilding, because the tree may have changed again (such
--- as a merge between two commands in one script). If `marker` is set without this variable, `marker` applies in any
--- process.
local marker_process = "COSMIC_REBOOTED_PROCESS"

--- Environment variable set by [`reboot.start_check`] to the candidate path it runs. A lean candidate
--- ([`reboot.lean_exit`]) runs the check's snippet as it is, because rebuilding itself there would wait on the lock
--- the rebuild holds.
local start_checking = "COSMIC_START_CHECK"
local every_core <const> = "cores"

--- Environment variable that tells a boot to leave the tests uncompiled ([`internal.build.boot`]).
local boot_tests <const> = "COSMIC_BOOT_TESTS"

--- True if this process released the `marker` it was entered with ([`reboot.release_entry`]).
local released = false

local meta_of = fresh_tool.meta_of
local stamped = fresh_tool.stamped
local unsettled = fresh_tool.unsettled

--- Returns true if the running binary is `unsettled` only because it carries no stamps. Its own writer wrote its
--- database and its own compiler compiled it, but the tool that wrote it ran different stamping code
--- ([`internal.build.stamps`]), such as after an edit to that code. Its stamps alone are then written again
--- (`restamp`) with its own code.
local function only_unstamped(seen?: reboot.Seen): boolean
  local written_by = meta_of("written_by", seen)
  local compiled_by = meta_of("compiled_by", seen)
  return written_by ~= nil and written_by == meta_of("writer", seen) and meta_of(writer.lean_key, seen) == nil and
    compiled_by ~= nil and not stamped(seen) and
    compiled_by == require("internal.build.code_identity").coded()
end

--- Returns the command to boot a tool carrying every core, or only the host's core if `host_only` is true (without
--- `-Dboot-cores=all`), using `zig`. Matching the running tool ensures that a boot started because the tool is stale
--- never changes what it can do. A command that needs the cores a host-only tool lacks boots every core
--- ([`reboot.every_core_into`]). `zig` is the program that runs zig: a tree's [`bin/zig`].
function reboot.boot_command(zig: string, host_only: boolean): {string}
  if host_only then
    return { zig, "build", "boot" }
  end
  return { zig, "build", "boot", "-Dboot-cores=all" }
end

--- Returns true if the running tool carries only the host's core, as a boot without `-Dboot-cores=all` produces
--- ([`artifact.host_only`]). A tool with no portable prefix to read is not a host-only boot, so this returns false.
local function host_only_tool(): boolean
  local prefix, _ = artifact.trusted_prefix()
  return prefix ~= nil and artifact.host_only(prefix)
end

--- Returns the `zig` command that builds the checked core and its tool for the cores the running tool carries,
--- matching [`reboot.boot_command`].
function reboot.sanitized_command(zig: string): {string}
  if host_only_tool() then return { zig, "build", "sanitized" } end
  return { zig, "build", "sanitized", "-Dboot-cores=all" }
end

--- Returns the message a tool stale against the core shows when it does not boot.
local function core_refusal(): string
  if Wasm.here then
    return "the tool is stale, and only zig, which no page runs, boots another: build this tree on a machine of its own"
  end
  return "the tool is stale; run " ..
    table.concat(reboot.boot_command("bin/zig", host_only_tool()), " ")
end

--- Refusal message for a stale cosmic that is not the tree's own tool: it neither rebuilds itself nor boots the tree.
--- bin/cosmic runs the tree's own tool, booting it first if none exists.
local foreign_refusal = "this cosmic is stale against the tree and is not " ..
  "the tree's own tool (in its build directory), so it will not rebuild itself; " ..
  "run bin/cosmic, which runs that tool"

--- Returns the message the checked suite's sanitized tool shows when it is stale or unsettled against the tree. It
--- neither rebuilds itself nor boots, because both write to the tree's shared build directory (its projection and the
--- tool a boot writes) under any `cosmic test` running there, which would cause workers to start a different core
--- than their launcher's.
-- TODO: once a sanitized tool builds into a directory of its own, let it rebuild itself there.
local function sanitized_refusal(): string
  return "the sanitized tool is stale or unsettled against the tree, and it rebuilds nothing, " ..
    "since that would write the build directory another run may be using; run " ..
    table.concat(reboot.sanitized_command("bin/zig"), " ")
end

--- Returns true if `tool` is the checked suite's sanitized tool for `root` (under [`internal.build.paths`]'s
--- `sanitized`), judged as [`tree.own_tool`] judges a path. `tool` defaults to the path this process was started as.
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

--- Returns true if a tool stale against the core boots it. Returns false when running in a page, which has no zig
--- ([`internal.build.page_tool`]), or when `COSMIC_AUTO_BOOT` is "0", which a caller sets when it wants the refusal
--- (such as a fixture holding the artifact still).
function reboot.auto_boot(environment?: {string:string}): boolean
  local value: string?
  if environment ~= nil then
    value = environment["COSMIC_AUTO_BOOT"]
  else
    if Wasm.here then return false end
    value = Env.read("COSMIC_AUTO_BOOT")
  end
  return value ~= "0"
end

--- Returns `argv` from slot 1 on, led by `program` (the path to exec), as the list [`Proc.exec`] takes.
local function reentry(program: string, argv: {string}): {string}
  local arguments: mut {string} = { program }
  for _, argument in ipairs(argv) do
    arguments[#arguments + 1] = argument
  end
  return arguments
end

--- Hook called while [`reboot.recheck`] runs, just before a reboot replaces this process with the new tool. Returns
--- extra environment entries for the successor, or nil and a reason if the process must not be replaced.
local entering: (function(): {string:string}?, string)? = nil

--- A failed rebuild in a process that continues running ([`reboot.recheck`]): the checkout it read ([`staged_state`])
--- and the monotonic clock time when it failed.
local record Attempt
  state: string
  at_ns: integer
end

--- True while [`reboot.recheck`] is running a check.
local rechecking = false

--- The checkout read by the rebuild that the current check started, and the last rebuild that failed.
local attempted: string? = nil
local failed_attempt: Attempt? = nil

--- How long a failed rebuild remains in effect for an unchanged checkout. The cause of the failure may lie outside
--- the checkout, or in something [`staged_state`] does not see.
local RETRY_NS <const> = Clock.seconds(120)

--- Replaces this process with `program` running `argv` in `environment`. If a [`reboot.recheck`] hook is set, calls
--- it first to allow the replacement and add its entries. Returns an error message only if it cannot replace the
--- process.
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
  if Wasm.here then
    -- The tool rebuilt from here records the tree's core as its own, so this is said once for each change.
    log:complain("the tree's C, or what it is built with, is not that of the cosmic this page runs, and no zig runs here: " ..
        "the tree's Teal is built and run on this page's core, so a change to C is not tested here")
    return "teal", ""
  end
  return "core", ""
end

--- Returns a digest of every file hashed by a stage of `handle`. A rebuild may be refused for a file the tool does
--- not carry (such as a program under `internal/ci/` or [`bin/cosmic-bootstrap`]), which its fingerprint leaves out.
--- Sources under `vendor/` and file modes are not included, so a checkout fixed there waits for `RETRY_NS`.
local function staged_state(handle: work.Handle): string?, string
  local rows, trouble = handle.db:rows("SELECT lower(hex(sha256(group_concat(path || ' ' || sha256, char(10) " ..
      "ORDER BY path)))) FROM (SELECT path, sha256 FROM files UNION SELECT path, sha256 FROM tool " ..
      "UNION SELECT path, sha256 FROM scanned)")
  if rows == nil then return nil, tostring(trouble) end
  return assert(rows[1], "a hash query returns one row"):text(1), ""
end

--- Closes `handle`, which the caller is giving up, and returns `trouble`.
local function closing(handle: work.Handle, trouble: string): string
  local _, _ = work.close(handle)
  return trouble
end

--- Leaves the build `result` just written to `projection` for the new tool to reuse ([`run_stamp.leave`]), so the new
--- tool compiles nothing again before running the verb. Does nothing if this tool's writer differs from the tree's,
--- or if its rules refused a module it kept unjudged; the new tool judges that module itself.
local function leave_built(handle: work.Handle, projection: string, result: importer.Result)
  local identities = result.identities
  if identities == nil or Store.meta("writer") ~= identities.writer or #result.refused > 0 or #result.left_out > 0 then
    return
  end
  local unjudged, _ = handle.db:one("SELECT EXISTS (SELECT 1 FROM compiled WHERE seen < 0)")
  if unjudged == nil or unjudged:integer(1) ~= 0 then return end
  local signed = writer.signed()
  run_stamp.leave(handle.dir, projection, result.tool, signed.rows, signed.links, signed.signature)
end

--- Closes `handle` and returns the message for a failed build: `trouble`, followed by why no tool was written.
--- Reports that files moved during the run, which checked them as staged ([`work.moved_since_stage`]), or else
--- appends `plain` (that the tree did not build).
local function not_built(handle: work.Handle, trouble: string, plain?: string): string
  local moved_paths, _ = work.moved_since_stage(handle)
  if moved_paths ~= nil and #moved_paths > 0 then
    return closing(handle, trouble .. "\n" .. work.moved_line(moved_paths))
  end
  if plain == nil then return closing(handle, trouble) end
  return closing(handle, trouble .. "\n" .. plain)
end

--- Returns a copy of this process's environment for a boot and the tool it enters, omitting `marker` if this process
--- released it ([`reboot.release_entry`]).
local function running_in(): mut {string:string}
  local run_in: mut {string:string} = {}
  for name, value in pairs(sys.environ()) do
    run_in[name] = value
  end
  if released then
    run_in[marker], run_in[marker_process] = nil, nil
  end
  return run_in
end

--- Returns the `marker` value from `environment` for this process, or nil if `marker_process` names another process.
local function stage_of(environment: {string:string}): string?
  local process = environment[marker_process]
  if process ~= nil and process ~= tostring(sys.getpid()) then return nil end
  return environment[marker]
end

--- Returns the `marker` this process runs under, reading from `seen` ([`reboot.Seen`]) if given. Returns nil if no
--- reboot entered this process, or if the reboot entered the process that started it.
local function entered_by(seen?: reboot.Seen): string?
  if seen ~= nil then return stage_of(seen.environment) end
  if released then return nil end
  return stage_of(sys.environ())
end

--- Returns true if a reboot entered this process, meaning it runs the tool written by a rebuild or boot, re-entered
--- with the original command line. Returns false after [`reboot.release_entry`] is called.
function reboot.entered(): boolean
  return entered_by() ~= nil
end

--- Lets a process entered by a reboot rebuild again. The `marker` it was entered with only keeps a tool that is still
--- stale after one reboot from rebuilding immediately in a loop. A long-running process (`cosmic lsp`,
--- [`reboot.recheck`]) has shown its tool is fresh by serving and cannot change its own environment, so it calls this
--- function. Any later rebuild enters its successor with the marker set, as usual.
function reboot.release_entry()
  released = true
end

--- Returns a reason why a rebuild (`into`, settling when `settle` is true) refuses to run in a process entered by a
--- reboot, or nil if the rebuild may proceed.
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

--- Returns true if the running binary carries the tree's code from `handle` (open and staged). This holds when every
--- module the tool carries (its modules and main, excluding tests, examples, declarations, and files under
--- `internal/ci/`: [`stale_reason.moved`]) and the tree's Teal compiler (`vendor.tl`, origin 'vendor') match the
--- binary's source. A tool rebuilt from this tree by a stale tool satisfies this, even if it is still stale by its
--- own code because its fingerprint used the stale tool's older definition. What it computes for the tree (the
--- fingerprint, the writer identity, and the compiling code identity) then matches what the tree's own code computes
--- and what a tool it writes carries. Returns false if any module is missing or differs, if there are no modules, or
--- if the tree cannot be read. Raises an error if the binary holds a module without its source ([`Store.withheld`]).
function reboot.carries_tree_code(handle: work.Handle): boolean
  local moved, trouble = stale_reason.moved(handle)
  if moved == nil then
    -- A module held without its source has not moved: the comparison cannot be made, which settles nothing.
    if trouble ~= "" then error(trouble, 0) end
    return false
  end
  return moved.compared > 0 and #moved.names == 0
end

--- Returns true if the compiling code staged in `handle` differs from the compiling code the running tool carries
--- ([`code_identity.coded`]: the checker, the readers, and the rules they enforce on a tree, including
--- lang.positions). A stale tool refuses with its own older code, so it may refuse something the tree's code does
--- not; a boot compiles with the tree's code to decide. Returns false if the tree's compiling code cannot be
--- identified: that is not evidence of a change, and the failure is reported as the tree's own.
local function code_moved(handle: work.Handle): boolean
  local basis, _ = identity.runtime_basis(handle.db)
  if basis == nil then return false end
  local code_identity = require("internal.build.code_identity")
  local tree_code, _ = code_identity.coded_of(handle.db, basis)
  return tree_code ~= nil and tree_code ~= code_identity.coded()
end

--- Returns the first path in `files` (paths from the root of the staged and parsed tree in `handle`, refused for
--- their contents) that is part of the code that compiles and checks the tree (what [`code_moved`] hashes) and
--- differs from HEAD. Returns nil if no file matches or there is no git checkout to compare against. Because a boot
--- would check the tree with that same code, a refusal there is treated as a fault in the change that a boot taking a
--- minute or more would only repeat. An uncommitted merge also counts as a change.
function reboot.edited_reader(handle: work.Handle, files: {string}): string?
  local CodeWalk = require("internal.build.code_walk")
  local requires = require("internal.build.code_hash").staged(handle.db).requires
  local reads: mut {string:boolean} = {}
  local names, _ = CodeWalk.reach(CodeWalk.pipeline, requires)
  for _, name in ipairs(names or {}) do
    reads[name] = true
  end
  local source = require("internal.build.checkout").live(handle.root)
  if source:paths("HEAD") == nil then return nil end
  for _, file in ipairs(files) do
    local rows, _ = handle.db:rows("SELECT path FROM inputs WHERE file = ?", { file })
    local row = if rows ~= nil then rows[1] else nil end
    if row ~= nil and reads[row:text(1)] == true then
      if source:same("HEAD", handle.root, { file })[file] ~= true then return file end
    end
  end
  return nil
end

--- Returns the web assets a rebuilt tool carries, read from the running binary's database `db`. If `db` has none (as
--- in a binary without that table), falls back to the vendored trees under `root`; a project tree has no vendor/, so
--- the tool carries none. Returns nil and an error message if reading `db` fails.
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

--- Runs the tool written at `candidate` on a snippet that prints `cosmic ok` before it replaces the running tool.
--- `--version` returns before the startup path a verb runs, whereas a snippet runs it; a tool whose code compiled but
--- raises during startup would otherwise break every later [`bin/cosmic`] call, including `help`, before it could
--- detect that it is stale and rebuild. Returns nil if the tool starts, or an error message including its output if
--- it fails.
function reboot.start_check(candidate: string): string?
  -- Clear the portable startup test's handshake from the child's environment, or the child would wait for a signal
  -- that never arrives.
  local environment = Env.all()
  environment["COSMIC_PORTABLE_STARTUP_TEST_READY"] = nil
  environment["COSMIC_PORTABLE_STARTUP_TEST_GO"] = nil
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

--- Installs the program built from `prefix` and `database` at `out` (the path of the running tool). Writes it beside
--- `out` and checks it there first, so the existing tool is replaced only by one that starts
--- ([`reboot.start_check`]). Returns nil on success, or an error message on failure.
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

--- Rebuilds the tool from the tree and replaces this process with it, running `argv` again. Returns only on failure,
--- with an error message and a boolean that is true if compilation failed while the tree's compiling code
--- ([`code_moved`]) differs from this tool's, which only a boot can fix ([`reboot.rebuild_failed`]). That boolean is
--- false if the refused file is an edited file of that compiling code ([`reboot.edited_reader`]), and is always false
--- when `settle` is true because the `marker` would refuse a boot and the preceding rebuild already gave this tool
--- the tree's compiler. Takes an open, staged `handle` and closes it on every path, either before publishing the
--- rebuilt tool or on failure. When `settle` is true, it rebuilds a fresh but `unsettled` tool, which a rebuild may
--- enter; otherwise it refuses once a reboot has entered this process.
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

  -- Copy the zones and web assets this binary carries, because only a boot reads them from the tree.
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

  -- Compiled by this tool's code and keyed by its identity on the tree's runtime basis ([`code_identity.coded`]),
  -- which matches the tree's own only if the compiling code has not moved; a row made by this code is never mistaken
  -- for the tree's. The replacement tool carries the tree's code and recompiles anything compiled by other code
  -- (`unsettled`). Unjudged: this tool's lang.syntax_contracts (both rules and exemptions) may be older than the
  -- tree's, so a refused module is still built and the new tool judges it again with the tree's rules when it
  -- re-enters the command.
  local result, compile_trouble = importer.compile_tree(handle, true, shared_compiles.for_build(),
    importer.telling(argv[1] ~= "check"))
  if result == nil then
    -- The compiler of a tool settling is the tree's: it cannot have moved,
    -- though files may have moved under the run.
    if settle then
      return not_built(handle, compile_trouble), false
    end
    -- Before [`not_built`], which closes the handle.
    local moved = code_moved(handle)
    return not_built(handle, compile_trouble), moved
  end
  -- The checker continues past a refused module to report every refusal. A tool is not written from a refused tree,
  -- unless the checker refused only files the tool does not carry ([`refusals.uncarried_only`]): tests, a root
  -- script, or another app.
  local breaches = result.refused
  if refusals.uncarried_only(breaches, result.refusal_roots) then
    log:complain(refusals.text(breaches, result.refusal_roots or {}, build_paths.resolve(handle.root).findings) .. "\n" .. refusals.written_without_uncarried())
  elseif #breaches > 0 then
    local moved = not settle and code_moved(handle)
    local edited = if moved then reboot.edited_reader(handle, result.own_refused or {}) else nil end
    local told = refusals.text(breaches, result.refusal_roots or {}, build_paths.resolve(handle.root).findings)
    if edited ~= nil then
      told = told .. "\n" .. edited .. " is part of the checker and differs from HEAD, so this is treated as a fault in that change; " ..
        "if the current checker accepts what this tool refuses, run bin/zig build boot"
      moved = false
    end
    local root = handle.root
    told = not_built(handle, told, "the tree did not build, so no tool is written from it")
    -- If a boot continues from here, it makes the rewrites using the tree's own rules. If the checker itself was
    -- refused, this tool's rules may be older than the rules that apply to it.
    local FixMend = require("internal.build.fix.mend")
    local words = if moved or edited ~= nil then nil else FixMend.words(root, argv) end
    if words ~= nil then
      local made = FixMend.write(root, words, result.own_refused or {})
      for _, line in ipairs(FixMend.said(made)) do
        told = told .. "\n" .. line
      end
      if #made.written > 0 then
        told = told .. "\nrun cosmic fix again to build the rewritten tree"
      end
    end
    return told, moved
  end
  local layout = build_paths.resolve(handle.root)
  -- A settling tool carries the tree's code when its recorded fingerprint matches the tree's under its own code. It
  -- also carries the tree's code when a stale tool rebuilt it across a change to the fingerprint's definition: it is
  -- stale under its own code and settles on the "teal" path ([`reboot.carries_tree_code`]).
  local own_code = false
  if settle then
    local boot_hash, _ = identity.recorded_boot_hash(handle.db)
    own_code = (boot_hash ~= nil and boot_hash == Store.meta("boot_hash")) or reboot.carries_tree_code(handle)
  end
  -- A stale tool whose writer differs from the tree's writes a tool that rebuilds itself at once with the tree's
  -- writer (`unsettled`), so it writes only what that tool runs on (`lean`) and no stamps. The settle writes both in
  -- full. The lean projection is written beside the main projection, which readers still find whole, and is removed
  -- once the tool is carried from it.
  local recorded = result.identities
  local lean = not settle and recorded ~= nil and Store.meta("writer") ~= recorded.writer
  local database_path = if lean then layout.projection .. ".lean" else layout.projection end
  local written, write_trouble =
    writer.write_result(handle, database_path, result, own_code, nil, nil, lean)
  if not written then
    return closing(handle, write_trouble), false
  end
  if not lean then leave_built(handle, database_path, result) end
  -- This uses the running tool's own [`writer.carried`], which may differ from the tree's. The carried projection is
  -- signed by that writer, and a tool it wrote whose writer differs writes itself again on re-entry (`unsettled`).
  local carried_path = layout.carried
  -- Required here because computing the stamps needs the harness and importer code, which a start that rebuilds
  -- nothing never loads. A settling tool that carries the tree's code stamps using that code, not the name of its
  -- stamping code, which the stale tool that wrote it may have taken under an older definition.
  local stamping: (function(db: Sqlite.Handle): boolean, string)? = nil
  if own_code then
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

  -- A verb's own summary never counts this rebuild time. It times the run the new tool makes.
  log:complain(string.format("rebuilt the tool in %.1f s (%s compiled, %d cached)",
    (Clock.monotonic_ns() - started) / Clock.seconds(1),
    plural.count(result.compiled, "module"), result.cached))
  local environment = running_in()
  environment[marker] = if settle then "2" else "1" end
  environment[marker_process] = tostring(sys.getpid())
  return enter(out, argv, environment), false
end

--- Writes the stamps of the running tool's own database with its own code ([`internal.build.stamps`]) when only the
--- stamps are missing ([`only_unstamped`]). Replaces this process with the stamped tool and runs `argv` again, as a
--- settling `into` does, but without compiling or writing anything again: the rows are the ones its own writer and
--- compiler made. Takes `handle` and closes it on every path. Returns an error message only if it fails.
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
  -- A tool whose own stamping code writes no stamps into its own database (it carries no internal.build.stamps, or
  -- records no `stamper` identity) would still be unstamped afterward. Fail here instead of entering a tool that
  -- refuses as still unsettled.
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
  environment[marker_process] = tostring(sys.getpid())
  return enter(out, argv, environment)
end

--- Returned by `serialize` for a verb that only reads when another run holds the rebuild lock. The working database
--- is closed, and the verb continues with its own code. No exit code is negative.
local read_on <const> = -1

--- Returned by `guard` in place of `read_on` when the tool is the tree's, fresh but unsettled. The verb continues
--- with code as new as the tree's, so its lookup builds as usual.
local read_on_fresh <const> = -2

--- Build directories of trees where this process's tool check ([`reboot.stale_exit`]) continued without holding the
--- tool to the tree ([`reboot.unchecked`]). Each entry identifies a tree regardless of how its root is spelled.
local unchecked_trees: mut {string:boolean} = {}

--- True once this process has held the tool to the checkout it was built from while running in a tree other than
--- cosmic's own ([`reboot.stale_exit`]). This happens once before the first verb that asks, until [`reboot.recheck`]
--- asks again.
local checkout_held = false

--- Leaves the tree at `root` unchecked for the life of this process.
local function leave_unchecked(root: string)
  unchecked_trees[build_paths.resolve(root).directory] = true
end

--- Returns true if this process's check before a verb that only reads ([`reboot.stale_exit`]) continued in the tree
--- at `root` without holding the tool to it. This happens when another run held the working database or the database
--- had another schema (skipping the check), or when another run held the rebuild lock while the tool was older than
--- the tree.
---
--- The tool's code may then be older than the tree's. For the life of the process, or until [`reboot.recheck`] holds
--- the tool to the tree, nothing derived from the tool is written there. A lookup builds nothing ([`rebuild.here`]),
--- `cosmic lsp` stages nothing ([`rebuild.stage`]), and each reads what is there.
function reboot.unchecked(root: string): boolean
  -- A directory that cannot have a build directory, such as one the build home is under, was never checked and is
  -- never left unchecked.
  local directory, _ = build_paths.optional(root)
  return directory ~= nil and unchecked_trees[directory] == true
end

--- Holds the tool of a long-running process (`cosmic lsp`) to the tree at `root` again. Clears the tree's unchecked
--- state ([`reboot.unchecked`]), then runs the check as [`reboot.stale_exit`] does for a verb that only reads.
---
--- If another run still holds the working database or the rebuild lock, the tree stays unchecked and nothing else
--- happens, so the caller tries again later. If the tool is stale and the locks are free, this process is replaced by
--- the rebuilt tool running `argv` again and does not return.
---
--- Returns nil if the tool matches the tree or the check was deferred. A deferred check of a lean tool
--- ([`reboot.lean_exit`]) is the exception: it reports that on stderr and returns 3. Otherwise, reports the reason on
--- stderr, leaves the tree unchecked because nothing this tool derives from it can be trusted, and returns the exit
--- code of the failed check or rebuild. A failed rebuild is not retried, nor its reason reported again, for two
--- minutes while the checkout has not changed.
---
--- If `root` is a project, the tool is held to the checkout it was built from, as [`reboot.stale_exit`] describes.
--- That checkout is what is checked and rebuilt, and a deferred check leaves the project staged by the tool as it is.
---
--- When `before_enter` is given, it is called only after the rebuild succeeds, immediately before exec, and nothing
--- is written for the successor earlier. It returns the environment entries for the successor, or nil and a reason
--- not to replace the process, which fails the check. A process that dies during the rebuild leaves nothing behind.
---
--- `argv` is the command line re-entered after a rebuild. `seen` lets a test control how the check sees the running
--- tool ([`reboot.Seen`]).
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
  -- A failed run exits and releases the rebuild lock it took, whereas this process continues running.
  if code ~= nil then rebuild_lock.release() end
  -- A check that runs replaces a lean tool, so this check did not run. A lean tool is not missing any code, so the
  -- project stays staged by it as it is.
  if code == nil and meta_of(writer.lean_key, seen) ~= nil then
    log:complain("this is a lean tool (without the docs and more) and is not rebuilt yet: another run may hold " ..
        "the checkout it was built from, or that checkout may be gone")
    return 3
  end
  return code
end

-- A run holds the rebuild lock ([`internal.build.rebuild_lock`]) from the moment it finds it must rebuild or boot the
-- tool until it re-enters the command on the rebuilt tool or exits. A `cosmic test` run already holds the lock from
-- its start, and a sandboxed test worker never takes it because only the tree's own tool ([`tree.own_tool`])
-- rebuilds. A run waits for the lock holder as long as it takes, as [`rebuild_lock.hold`] does. That may be an entire
-- `cosmic test` run, and a holder that dies releases the lock. A verb that only reads never waits (`read_on`).

--- Metadata keys in a tool's database that distinguish one written tool from another. A rebuild changes `boot_hash`
--- (the tree's, which is why it rebuilt), settling changes `written_by` or `compiled_by`, and writing stamps alone
--- (`restamp`) changes the row that binds them (`stamp_of`). The projection's `projected` key is not included because
--- a tool does not carry it ([`internal.build.writer`]'s `carried`).
local identity_keys <const> = { "written_by", "compiled_by", "boot_hash", Stamp.of }

--- Result of `replaced` comparing a tool's identity with the running tool's inside [`Store.alone`].
local record Compared
  mut differs: boolean
end

--- Returns true if the program at `out` differs from the one this process runs. That happens when another run rebuilt
--- the tool and exec'd between this run's start and this run taking the rebuild lock. Reads the database carried by
--- `out`, set aside in the build directory while this run holds the lock. Returns false if anything cannot be read,
--- and this run rebuilds as it would have.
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
  -- Read the running tool's own database, not a database a verb attached before [`stale_exit`] ran (the projection,
  -- whose meta Store.meta finds first).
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

--- Closes `handle` and replaces this process with the tool at `out`, running `argv` again in this process's
--- environment, keeping `marker` as it was or omitting it if cleared ([`running_in`]). Returns an exit code if it
--- fails.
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

--- Takes the rebuild lock before a run rebuilds or boots the tool, so only one run in a checkout does so at a time.
--- Returns nil, with the lock held and `handle` still open, when this run proceeds to rebuild. Otherwise, reports
--- why, closes `handle`, and returns the exit code.
---
--- When another run holds the lock, this run closes `handle` (the holder needs the working database to finish),
--- reports this, waits for the holder to re-enter or exit, and replaces itself with the tool now in the build
--- directory, running `argv` again. That tool is fresh if the holder's rebuild succeeded. If it did not, the
--- re-entered run takes the lock and rebuilds itself. A run that takes the lock immediately but finds the tool in the
--- build directory differs from the one it runs (`replaced`) also re-enters that tool instead of rebuilding from an
--- older one.
---
--- A re-entered run keeps `marker` as it was unless it cleared it. A run entered by a reboot that waits on a failed
--- rebuild refuses instead of rebuilding, so runs never rebuild one after another indefinitely. The caller checks
--- `refusal` before calling this function, so a run that would refuse never waits.
---
--- A verb that only reads (`reads`) never waits. If another run holds the lock, `serialize` closes `handle`, says so
--- once ([`rebuild_lock.tell_not_waiting`]), and returns `read_on`. The verb then continues with its own code.
local function serialize(handle: work.Handle, root: string,
                         argv: {string}, reads: boolean): integer?
  -- Try the lock without waiting while this run holds the working database. A run holding the lock may be waiting for
  -- that database, so this run waits for the lock only after closing the database.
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
    -- Another run's rebuild finished before this run took the lock. Enter the rebuilt tool instead of rebuilding
    -- again from this older tool.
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
  -- Release the rebuild lock now. The run entered below takes the lock again if it must.
  rebuild_lock.release()
  log:complain(enter(out, argv, running_in()))
  return 3
end

--- Logs `why` and runs `root/bin/zig build boot`, building only the host core when `host_only` is true and every core
--- otherwise ([`reboot.boot_command`]). Sends boot output to stderr so the verb's stdout stays separate. Then
--- replaces this process with the tool the boot wrote ([`internal.build.paths`]' `tool`), running `argv` again in
--- `run_in` with `marker` set to `entered`. Returns only when it cannot, giving the reason.
local function boot(root: string, argv: {string}, host_only: boolean, why: string,
                    run_in: mut {string:string}, entered: string): string, boolean
  local command = table.concat(reboot.boot_command("bin/zig", host_only), " ")
  -- Refuse a binding header here if the boot would refuse it, before spending minutes running zig.
  local headers: mut {string:string} = {}
  for _, derivation in ipairs(gen_syscalls.targets) do
    local text, _ = Fs.read(root .. "/" .. derivation.target.header)
    if text ~= nil then headers[derivation.target.header] = text end
  end
  local fd_test, _ = Fs.read(root .. "/core/artifact_fd_test.tl")
  local prechecked = gen_syscalls.prechecked(headers, fd_test)
  local refused = prechecked.refused
  if refused ~= nil then
    -- Refuse only when the tree's reader matches this tool's own reader. A tree whose reader changed may accept what
    -- this tool's reader does not.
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
  -- The boot takes the rebuild lock (internal/build/zig.tl), which a calling guard already holds. Pass the lock to
  -- the boot process instead of waiting for it.
  local boot_environment: mut {string:string} = {}
  for name, value in pairs(if rebuild_lock.holds(root) then rebuild_lock.hand(run_in, root) else run_in end) do
    boot_environment[name] = value
  end
  local FixMend = require("internal.build.fix.mend")
  boot_environment[FixMend.handed] = FixMend.text(FixMend.words(root, argv))
  boot_environment[boot_tests] = if reboot.names_tests(argv) then "0" else "" end
  -- A leftover refusal mark from an earlier boot would falsely report that this boot's stage refused the tree even if
  -- it never ran.
  local mark = build_paths.resolve(root).refused
  local _, _ = Fs.remove(mark)
  local result, trouble = Child.run(reboot.boot_command(root .. "/bin/zig", host_only),
    { timeout_ns = Child.FOREVER, cwd = root, env = boot_environment, stdout = 2 })
  if result == nil then
    return command .. ": " .. tostring(trouble), false
  end
  -- If the mark exists, the boot's stage (seeded or zig's) refused the tree and reported why (internal/build/zig.tl's
  -- `refused_status`). Without the mark, the pinned release refused internal/build/zig.tl itself.
  local marked, _ = Fs.status(mark)
  if result.code == exit_status.uncompiled and marked ~= nil and marked.exists then
    return command .. " refused the tree with its own checker, as it said above; fix that and run this again", true
  end
  if not result.ok then
    return command .. " failed; fix what it reports and run this again", false
  end
  local tool = build_paths.resolve(root).tool
  run_in[marker] = entered
  run_in[marker_process] = tostring(sys.getpid())
  return enter(tool, argv, run_in), false
end

--- Returns true if `argv` is a `cosmic test` command with named test files. That leaves the other tests out
--- ([`internal.build.test`]), so a boot for it compiles no tests. Arguments are matched by shape: an option value
--- that looks like a file, or a test named another way (for which the boot compiles all tests), affects only runtime
--- and not behavior.
function reboot.names_tests(argv: {string}): boolean
  if argv[1] ~= "test" then return false end
  for slot = 2, #argv do
    if argv[slot]!:find("%.tl$") ~= nil or argv[slot]!:find("%.tl:") ~= nil then return true end
  end
  return false
end

--- Rebuilds the core with `root/bin/zig build boot` for the cores the running tool carries ([`reboot.boot_command`]),
--- sending boot output to stderr so the verb's stdout stays separate. Then replaces this process with the tool the
--- boot wrote ([`internal.build.paths`]' `tool`), running `argv` again. The caller must close its working database
--- first, because the boot writes that database ([`reboot.guard`] does this). `environment` sets the environment for
--- both the boot and the new process, defaulting to this process's environment. Returns only on failure: an error
--- message and whether the boot's own checker refused the tree (which the checker has already printed).
local function boot_stale(root: string, argv: {string}, environment?: {string:string}): string, boolean
  local run_in: mut {string: string} = running_in()
  if environment ~= nil then
    run_in = {}
    for name, value in pairs(environment) do
      run_in[name] = value
    end
  end
  if stage_of(run_in) ~= nil then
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

--- Handles a failed Teal rebuild that reported `trouble`, logging the reason and returning the exit code. `moved` is
--- the second result of `into`: true when compilation failed while the tree's compiler code differs from the tool's
--- ([`code_identity.coded`], covering the checker and its rules, including lang.positions).
---
--- If the compiler has not changed, the failure is the tree's own error and is reported as is. If the compiler has
--- changed, the tool's checker may not understand what the tree's compiler modules now do (for example, reporting
--- `T (unresolved generic)` for a call it has no rule for). Because the stale tool cannot finish the rebuild, this
--- function boots the tree instead (the path a core change takes), unless `COSMIC_AUTO_BOOT=0` refuses auto-boot
--- ([`reboot.auto_boot`]). Only a compile failure triggers a boot, not every edit to a compiler module (most edits
--- change nothing a compile stores), and never if the refused file is an edited checker file
--- ([`reboot.edited_reader`]). The caller must close its working database first ([`reboot.boot_into`]). `environment`
--- sets the boot environment, defaulting to this process's environment. A boot that starts re-enters `argv` and does
--- not return.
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
  log:complain("the tool cannot compile the tree and its compiler or checker has changed; " ..
      "booting it instead of rebuilding")
  local booted, refused = boot_stale(root, argv, environment)
  -- Execution reaches here only if the boot failed. Report the original compile failure first, unless the boot's own
  -- checker already refused the tree and printed why.
  if not refused then log:complain(trouble) end
  log:complain(booted)
  return 3
end

--- Returns true if the running tool is as new as cosmic's own tree (whose working database is `db`) and settled. In
--- that case [`reboot.guard`] returns nil immediately without rebuilding or re-entering. Unlike [`reboot.guard`],
--- this function writes nothing, so it can read a database it does not hold ([`work.settled_read`]).
function reboot.settled(db: Sqlite.Handle): boolean
  local fingerprint, _ = identity.hash_over(db, "1")
  return fingerprint ~= nil and fingerprint == (meta_of("boot_hash") or "") and not unsettled()
end

--- Checks whether the running tool is stale after staging the tree and before compiling anything. Every verb that
--- builds the tree calls this guard: `cosmic <file.tl>`, `cosmic test`, and (through [`reboot.stale_exit`]) the
--- read-only verbs. A stale tool would check and compile the tree with a checker the tree does not agree with, and
--- run embedded `cosmic.*` and `internal.build.*` code from an old tree.
---
--- - When only Teal changed, the tool rebuilds itself and re-enters `argv`.
--- - When the C core changed, the tool runs zig to boot itself, unless `COSMIC_AUTO_BOOT=0` refuses auto-boot. A
---   rebuild whose compile fails after compiler modules changed also boots ([`reboot.rebuild_failed`]).
--- - Only the tree's own tool ([`tree.own_tool`]) rebuilds or boots. Any other tool refuses with `foreign_refusal`
---   without rebuilding, and the checked suite's sanitized tool refuses with [`sanitized_refusal`].
--- - A fresh tool of the tree's own whose database was written by another writer (`unsettled`) writes itself again
---   and re-enters `argv` (if only its stamps are missing, it writes those alone with `restamp`). A tool a rebuild
---   just wrote that is stale by its own code, left by a rebuild across a change to the fingerprint itself, does the
---   same.
--- - Each rebuild or boot takes the rebuild lock first (`serialize`). A run that finds another run rebuilding waits
---   for that run and re-enters `argv` on the tool it wrote.
---
--- `handle` is the open, staged working database of `root`, which must be cosmic's own tree ([`tree.standing`]).
--- Returns nil when the tool is fresh, leaving `handle` open for the caller. Otherwise it prints the reason to
--- stderr, closes `handle`, and returns an exit code for the caller to return immediately: 3 for a refusal or a
--- failed rebuild or boot, and 1 when the check itself fails. With `reads` set for a read-only verb, it does not wait
--- for a run holding the rebuild lock. If another run holds the lock, it closes `handle`, says so once, and returns
--- -1 (`read_on`), or -2 (`read_on_fresh`) for a tool as new as the tree but unsettled; the verb then continues with
--- its own code. `seen` is [`reboot.Seen`]. `argv` is the command line to re-enter after a rebuild.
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
    -- A lean tool ([`writer.lean_key`]) lacks what a reader needs. A reader waits for the run rebuilding the tool
    -- instead of continuing with the lean tool, except an editor session, which cannot wait and continues.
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
    log:complain("the tool's database was built by code other than its own; rebuilding it")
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
      -- Collect the reason before closing `handle` (the modules that differ from the tree, or a core mismatch) so the
      -- caller sees what to run next (rerun the command, or run `bin/zig build boot`).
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
  -- Here `state` is "teal": only Teal differs, or this runs in a page, which cannot rebuild the core ([`state_of`]).
  --
  -- A rebuild records the tree's fingerprint using the rebuilding tool's own internal.build.identity.
  -- When the tree changed what that fingerprint covers (`is_tool`, `record_fingerprint`), the rebuilt tool is stale
  -- by its own code. Because internal.build.identity is part of the writer's identity (`writer_roots`), that tool is
  -- also `unsettled`. Instead of refusing, it builds itself once more (like a fresh unsettled tool), keyed and signed
  -- by its own code, which matches the tree ([`carries_tree_code`]). `into` sets the marker to "2", so a tool that is
  -- still stale after that refuses.
  local settle = entered_by(seen) == "1" and unsettled(seen)
  local refused = refusal(settle, seen)
  if refused ~= nil then
    -- The remaining differences show whether the tree changed after the rebuild read it (an edit while the command
    -- ran, which rerunning the command rebuilds) or the rebuild wrote a tool that does not match the tree.
    if not settle then
      refused = refused .. stale_reason.of(handle) ..
        "; if a module changed after the rebuild read it, run the command again to rebuild the tool"
    end
    log:complain(closing(handle, refused))
    return 3
  end
  local waited = serialize(handle, root, argv, reads == true)
  if waited ~= nil then
    return waited
  end
  if settle then
    log:complain("the tool's database was built by code other than its own; rebuilding it")
    local trouble, _ = into(handle, argv, true)
    log:complain(trouble)
    return 3
  end
  log:complain("the tool is stale; rebuilding it from the tree" .. stale_reason.of(handle))
  local trouble, moved = into(handle, argv, false)
  return reboot.rebuild_failed(root, argv, trouble, moved)
end

--- Returns true if the running tool (as reported by `seen`) is known to be `root`'s own tool ([`tree.own_tool`]).
function reboot.runs_own(root: string, seen?: reboot.Seen): boolean
  local tool: string? = nil
  if seen ~= nil then tool = seen.tool end
  local own, _ = tree.own_tool(root, tool)
  return own == true
end

--- Returns a digest of `home` (the checkout the running tool was built from, [`fresh_tool.checkout`]) as it stands
--- ([`staged_state`]), identifying which files the running tool is older than. Used by a process that serves others
--- until replaced (such as a listening `cosmic lsp`) so the caller knows which files a rebuild failed on.
---
--- Returns nil if the tool already matches the checkout (which is then held to it), or if no rebuild can update the
--- tool right now because another run holds the checkout's rebuild lock or working database, or because the tool does
--- not rebuild. A tool not known to be the checkout's own leaves the checkout unchecked ([`reboot.unchecked`]).
--- Stages the checkout when a file changed, without rebuilding ([`reboot.recheck`] rebuilds). `seen` lets a test
--- control how the check sees the running tool ([`reboot.Seen`]).
function reboot.outdated(home: string, seen?: reboot.Seen): string?
  local directory, _ = build_paths.optional(home)
  if directory == nil then return nil end
  if not reboot.unchecked(home) and fresh_tool.reads_fresh(home, seen) and not unsettled(seen) then
    return nil
  end
  local standing, _ = reboot.standing(home, seen)
  if standing == nil or not standing.own then return nil end
  unchecked_trees[directory] = true
  local tried, _ = work.try_open_remaking(home, reboot.runs_own(home, seen))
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

--- Returns [`tree.standing`] for the tree at `root`, using the running tool's `built_from` and the path it was
--- started as (or `seen`, [`reboot.Seen`]). A verb that stages the tree calls this once on the way into
--- [`reboot.stale_exit`], and again only if it stages.
function reboot.standing(root: string, seen?: reboot.Seen): tree.Standing?, string
  local started_as: string? = nil
  if seen ~= nil then started_as = seen.tool end
  return tree.standing(root, meta_of("built_from", seen), started_as)
end

--- Returns the checkout path and standing ([`tree.checkout`]) that the running tool holds itself to when run outside
--- cosmic's own tree, using `seen` if given. Returns nil, nil if no checkout applies.
local function checkout_of(seen?: reboot.Seen): string?, tree.Standing?
  local tool: string? = nil
  if seen ~= nil then tool = seen.tool end
  local built = meta_of("built_from", seen)
  local standing = tree.checkout(built, tool)
  if standing == nil then return nil, nil end
  return built, standing
end

--- Rebuilds a lean tool ([`writer.lean_key`]) before it runs `argv`, regardless of the verb or directory. A lean tool
--- lacks docs, links, CA roots, and notices, so no unchecked path (such as a run in a project or a run that finds the
--- working database busy) may run with it. This waits for the rebuild lock, settles in the checkout the tool was
--- built from ([`reboot.guard`]), and re-enters `argv`.
---
--- A `cosmic lsp` session does not take this path. It settles before its first message via [`reboot.recheck`]. If
--- that check is not made, it informs the user and serves with what the tool has.
---
--- Returns nil if the tool is not lean, or for `--version`. `--version` reads only the file the tool runs from, so it
--- works on a lean tool even if the tree refuses to settle it. Otherwise, reports the reason and returns an exit
--- code. The caller continues past this only to print help ([`cmd.cosmic.dispatch`]), which states what the tool
--- lacks.
function reboot.lean_exit(argv: {string}, seen?: reboot.Seen): integer?
  if meta_of(writer.lean_key, seen) == nil or argv[1] == "--version" then
    return nil
  end
  local checked = if seen ~= nil then seen.environment[start_checking] else sys.getenv(start_checking) end
  local running = if seen ~= nil then seen.tool else Proc.executable() end
  if checked ~= nil and checked == running then
    return nil
  end
  local home, standing = checkout_of(seen)
  if home == nil or standing == nil then
    log:complain("this is a lean tool meant to rebuild itself, and the checkout it was built from " ..
        "is gone; run `bin/zig build boot` there")
    return 3
  end
  local handle, open_trouble = work.open(home, nil, "rebuilding a lean tool before " .. (argv[1] or "the command"))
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
    log:complain(closing(handle, "the checkout at " .. home .. " does not rebuild this lean tool; " ..
        "run `bin/zig build boot` there"))
    return 3
  end
  -- A successful settle replaced this process. A failed settle leaves a tool that runs only `--version`, `help`
  -- ([`cmd.cosmic.dispatch`] continues past this), and a session.
  log:complain("this lean tool runs only `--version` and `help` until it is rebuilt: fix what failed above, or run " ..
      "`bin/zig build boot` in " .. home)
  return code
end

--- Boots every core when a host-only tool ([`artifact.host_only`]) is asked for a portable program and lacks a
--- required core. Runs `bin/zig build boot -Dboot-cores=all` in the checkout the tool was built from, replaces this
--- process with the new tool, and re-runs `argv`. From then on, the tool carries every core, and so does each boot it
--- starts ([`reboot.boot_command`]). The caller has already found the tool to be host-only and holds no lock or
--- database of the checkout.
---
--- Returns nil (leaving the caller to report what is missing) in any of these cases:
---
--- - The tool is not that checkout's own tool ([`checkout_of`]).
--- - `COSMIC_AUTO_BOOT=0` is set ([`reboot.auto_boot`]).
--- - This process was already entered by this boot (`marker` is `every_core`), even if the tool is still host-only.
--- - Another run holds the checkout's rebuild lock, such as a `cosmic test` in the checkout whose own tests run this
---   command and whose lock the boot would wait on forever.
---
--- A process entered by a rebuild or a boot of a stale tool still boots, because a tool is often both stale and
--- host-only after an edit or a pull. Otherwise, it returns only if the boot fails or the new tool cannot be entered,
--- returning the reason.
---
--- `argv` is the command line re-entered after the boot. `seen` lets a test specify the running tool
--- ([`reboot.Seen`]): the path it runs as and the checkout it records. `environment` controls whether it boots and
--- what entered it, and is the environment in which the boot and the re-entered tool run. It defaults to this
--- process's environment.
function reboot.every_core_into(argv: {string}, seen?: reboot.Seen,
                                environment?: mut {string:string}): string?
  local home, _ = checkout_of(seen)
  if home == nil then return nil end
  local started_as: string? = nil
  if seen ~= nil then started_as = seen.tool end
  -- The boot would write the tool of the shared build directory ([`sanitized_refusal`]).
  if sanitized(home, started_as) then return nil end
  local entered = if environment ~= nil then stage_of(environment) else entered_by() end
  if not reboot.auto_boot(environment) or entered == every_core then
    return nil
  end
  local directory, _ = build_paths.optional(home)
  if directory == nil then return nil end
  local elsewhere, _ = rebuild_lock.held_elsewhere(directory)
  if elsewhere ~= false then return nil end
  return (boot(home, argv, false, "this tool carries the host's core alone, and a portable program, " ..
      "or one that carries Workers for Cloudflare, needs every core", environment or running_in(), every_core))
end

--- Guards a verb that runs `internal.build.*` Teal embedded in this binary at boot, before or without compiling the
--- tree itself. These are `docs`, `uses`, `help`, `todos`, `fix`, and the `fresh` verbs, including `lsp`
--- ([`cmd/cosmic/verb_spec.tl`]). `fix` compiles the tree after this check, with the code this check verified against
--- the tree. Inside cosmic's own tree, an edit to that Teal would otherwise stay invisible until
--- `bin/zig build boot`, while `AGENTS.md` (step 3) promises that an edit to Teal rebuilds on its own.
---
--- In the fresh case (the common case for a read-only verb run repeatedly with no changes), this stats the tool's
--- recorded files and discovery directories ([`work.tool_moved`]). A membership change triggers the same full stage
--- as an edit to a known file. When neither changed, the `boot_hash` recorded into `meta` by the last stage
--- ([`identity.recorded_boot_hash`]) still describes `tool` exactly, so it is read back instead of recomputed. Only
--- when something changed, or when the database has no recorded `boot_hash` yet (a fresh build directory, or a
--- directory nothing has staged for), does this fall back to [`work.stage`]'s directory walk and [`reboot.guard`],
--- the same path `cosmic test` always takes.
---
--- A read-only verb (`reads` in [`cmd/cosmic/verb_spec.tl`]) never waits here for another run holding the working
--- database's write lock, whatever that run is: a build or test run (which checks the tool against the tree as it
--- goes), a lookup's own build or `cosmic lsp`'s stage (which stage the tree without checking the tool), or a boot
--- (which writes a newer tool). Instead, the check is skipped and reported once on stderr ([`work.tell_busy`]). The
--- verb continues with this binary's code, stale or not, reading what that run last committed (which a newer tool may
--- have written).
---
--- A database with another schema is also skipped and reported via [`work.tell_other_schema`] if another run may be
--- using it (holding its write lock or the checkout's rebuild lock), or if the schema is newer and the tool is not
--- the tree's own. When the locks are free, the check proceeds as for any verb, recreating a database of another
--- schema as a build does ([`work.try_open_remaking`]).
---
--- A read-only verb also does not wait for another run holding the checkout's rebuild lock, such as a full
--- `cosmic test` run. If the tool is stale, it does not rebuild, reports this once
--- ([`rebuild_lock.tell_not_waiting`]), notes once that the code is older than the tree's, and continues with this
--- binary's code. A tool as new as the tree but unsettled continues the same way. A verb that writes waits for either
--- lock, as its build would. Whenever a verb continues without verifying the tool against the tree, its lookup builds
--- nothing ([`reboot.unchecked`]).
---
--- Another run, using a newer or older tool, may have written the databases with different code. The working database
--- therefore records the boot hash of the code that staged it ([`work.other_code`]), and the projection records the
--- writer and compiler that wrote it ([`writer.other_code`]). A reader with different code reports this once and
--- reads none of that data:
---
--- - `todos` lists no TODOs.
--- - `docs`, `uses`, and `help` read only the binary's own databases.
--- - `cosmic lsp` stays running and reads both databases on every stage and hover after a boot or rebuild advances
---   the tool. It finds no modules in the working database and no docs in the projection.
---
--- `sql` shows the rows as stored, without interpreting them.
---
--- If the tree is not cosmic's own (a project, or `internal/ci/`), the tool is instead checked against the checkout
--- it was built from, if it is that checkout's own tool ([`checkout_of`]). [`bin/cosmic`] runs the tool from any
--- directory, so a project run with an outdated tool would otherwise run the checkout's old code without warning.
--- This check runs once per process ([`reboot.recheck`] runs it again) and behaves like a read-only verb regardless
--- of the verb. It never waits for a run in the checkout and reports nothing about it. If another run holds the
--- checkout's rebuild lock (such as a `cosmic test` whose own tests start this program in projects) or its working
--- database, or if that database cannot be opened, the project run continues unchecked.
---
--- Returns the same values as [`reboot.guard`] for the tree at `root` (the working directory by default): nil to
--- continue when the tool is fresh or not tied to any tree, or an exit code to return immediately after reporting the
--- reason. `argv` is the command line re-entered after a rebuild. `seen` lets a test specify the running tool
--- ([`reboot.Seen`]).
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
  if seen == nil then
    local entered = page_tool.enter(at, argv)
    if entered ~= nil then return entered end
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
    -- A run in the checkout holds its rebuild lock for its entire duration, especially a `cosmic test` whose tests
    -- start this program in their own projects (unsandboxed tests find the checkout's build directory through their
    -- build home). The project run leaves the checkout to that run, skipping the check silently because any message
    -- would not be about the project.
    local directory, _ = build_paths.optional(home)
    if directory == nil then
      return nil
    end
    local elsewhere, _ = rebuild_lock.held_elsewhere(directory)
    if elsewhere ~= false then
      return nil
    end
    -- First read the checkout's working database without writing to it ([`work.tool_read_unwritten`]). Opening it as
    -- a stage does would count a run and commit, modifying the checkout's database during a project run with a fresh
    -- tool. Only a tool that may be stale or unsettled opens it for the stage and guard below.
    if fresh_tool.reads_fresh(home, seen) and not unsettled(seen) then
      return nil
    end
    away, at, standing, waits_for_none = home, home, home_standing, true
  end
  local handle: work.Handle
  if waits_for_none then
    local tried, try_trouble = work.try_open_remaking(at, reboot.runs_own(at, seen))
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
    -- A tool that is not the tree's own never settles ([`reboot.guard`]), so only the tree's own tool is sent there
    -- to settle.
    if fresh and unsettled(seen) then
      local tool: string? = nil
      if seen ~= nil then tool = seen.tool end
      local own, _ = tree.own_tool(at, tool)
      fresh = own == false
    end
  end
  if not fresh then
    -- The staged rows show whether a tool is stale, so a stale reader writes them even if another run holds the
    -- rebuild lock. `serialize` finds the lock only after staging.
    local staged, stage_trouble = work.stage(handle, standing)
    if staged == nil then
      log:complain(closing(handle, stage_trouble))
      return 5
    end
    local code = reboot.guard(handle, at, argv, waits_for_none, seen)
    if code == read_on then
      local tree_named = if away ~= nil then away .. ", the checkout it was built from" else "the tree" end
      log:complain((argv[1] or "cosmic") .. ": this tool is older than " .. tree_named ..
          ", so its output comes from its own older code")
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

--- Runs the check before a verb that holds the tool only to cosmic's own tree as it builds it ([`reboot.guard`]):
--- `cosmic <file.tl>`, `test`, `build` and `fix`. If `root` is not cosmic's own tree, holds the tool to the checkout
--- it was built from, as [`reboot.stale_exit`] does. If `root` is cosmic's own tree, or cannot be held to the tool,
--- returns nil at once; the verb's own guard or reading of the tree handles the rest. `argv` is the command line,
--- re-entered after a rebuild. `seen` lets a test control how the check sees the running tool ([`reboot.Seen`]).
function reboot.checkout_exit(argv: {string}, root: string, seen?: reboot.Seen): integer?
  local standing, _ = reboot.standing(root, seen)
  if standing == nil or standing.own then
    return nil
  end
  return reboot.stale_exit(argv, true, root, seen)
end

return reboot
