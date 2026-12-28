--- Resolves the directory for a project's generated files and names everything a build keeps there. The directory
--- lies outside the project's sources, under `$XDG_CACHE_HOME/cosmic/trees` (or `$HOME/.cache/...` if
--- `$XDG_CACHE_HOME` is unset) or the absolute base in `COSMIC_BUILD_HOME`. Each project gets its own subdirectory
--- named by the SHA-256 of its canonical root path. Worktrees and projects stay separate under the same base, and a
--- link to a root resolves to the root's directory. Nothing falls back to the checkout's `o/`: a base that cannot be
--- named or trusted, or that would put the directory inside the sources, produces an error naming that base.
--- [`cosmic.project`]'s `directory` resolves and validates that path; this module adds what a build keeps there
--- ([`Layout`]) and creates it ([`prepare`]).
---
--- Bootstrap and the running tool use the same resolver so a build, its database, and its lock always name the same
--- directory. Callers use [`resolve`] (or [`under`], given the directory a boot was handed) instead of spelling paths
--- themselves. `cosmic check .` enforces this rule across the tree ([`internal.build.tree_checks.readers`]'
--- `build_directory`).
---
--- internal/build/zig.tl and bin/cosmic run this file standalone on the bootstrap release ([`main`]), so it uses only
--- standard library features present in that release ([`internal/ci/cosmic-driver.pin`]). internal/build/zig.tl
--- spells the lock names itself, and internal/build/paths_test.tl checks them against [`Layout`].

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Project = require("cosmic.project")
local sys = require("cosmic.sys")

local cache_dir = Fs.cache_dir
local dirname, mkdirs = Fs.dirname, Fs.mkdirs
local stat, mkdir, getuid = sys.stat, sys.mkdir, sys.getuid
local hex_sha256 = Hash.hex_sha256
local project_directory = Project.directory
local EEXIST = sys.EEXIST

local record paths
  --- A build directory created and marked as used ([`paths.enter`]).
  record Entered
    directory: string
    --- The open file descriptor for the directory, or nil if it cannot be opened (such as in a sandbox that forbids
    --- listing it).
    fd?: integer
  end

  --- Paths for everything a build keeps in its directory, under `directory`.
  record Layout
    --- The build directory itself.
    directory: string
    --- The projection, `cosmic.db`: a pure function of the tree.
    projection: string
    --- `cosmic.part.db`: the database that a `cosmic test` of named files, or the boot it started, writes without the
    --- other tests when those tests have not yet been compiled ([`internal.build.importer`]'s `apart`). Only those
    --- runs read it.
    part: string
    --- The last good documentation for modules that the projection has no rows for, `cosmic.db.left`
    --- ([`internal.build.left_rows`]). Absent if the projection has rows for every module.
    left: string
    --- The working database, `build.db` ([`internal.build.work`]).
    working: string
    --- The projection without the tree's tests and examples, `carried.db`, which the tool carries.
    carried: string
    --- The marker file `carried.db.refused` that internal/build/boot.tl's `--stage` leaves when the tree's checker
    --- refuses the tree and reports why. Zig's build exits 1 for any failed step and does not tell
    --- internal/build/zig.tl the reason, so this marker stops a stale booted tool from repeating its own rebuild
    --- findings after the stage's findings.
    refused: string
    --- The whole of the last report of findings that was too long to print, `findings.txt` ([`internal.build.findings`]).
    findings: string
    --- The database `cosmic check .` renders the docs it checks into.
    docs_check: string
    --- The memo of what `cosmic check .` found in each file it lexes
    --- and translates ([`internal.build.check_memo`]).
    translate_check: string
    --- The index of the uses by source module a test run extracts.
    uses: string
    --- The stores of the test modules' import closures.
    stores: string
    --- The executables a build writes, the tool among them.
    bin: string
    --- The tree's own tool, [`bin/cosmic`].
    tool: string
    --- The raw cores, a directory for each target ([`core`]).
    cores: string
    --- Where `bin/zig build sanitized` puts the checked core and its tool, with the tool at the path [`under`] names
    --- for a tool.
    sanitized: string
    --- The rebuild lock ([`internal.build.rebuild_lock`]), the one lock every
    --- build in the directory takes.
    lock: string
    --- The record of which run holds the lock and what it is doing.
    holder: string
    --- Where the lock's holder sets the tool's database aside to read
    --- it ([`internal.build.reboot`]).
    probe: string
    --- Where `cosmic lsp` puts standard library module sources from the binary for go-to-definition responses. Holds
    --- one directory per module source hash ([`internal.build.lsp.source`]'s `extracted`).
    cosmic_source: string
    --- The file recording the directory's last use. [`prepare`] sets its modification time and writes the [`view`] it
    --- was written in and the canonical root on two lines. [`internal.build.cache_lifetime`] uses this file to prune
    --- the directory.
    used: string
    --- zig's global cache when the user has no cache directory.
    zig_global: string
    --- zig's project cache when the user has no cache directory.
    zig_cache: string
  end
end

--- Returns the layout of the build directory `directory` without touching the filesystem. A boot handed its directory
--- (build.zig's install prefix, or the sanitized directory beneath it) calls this to get its layout.
function paths.under(directory: string): paths.Layout
  return {
    directory = directory,
    projection = directory .. "/cosmic.db",
    part = directory .. "/cosmic.part.db",
    left = directory .. "/cosmic.db.left",
    working = directory .. "/build.db",
    carried = directory .. "/carried.db",
    refused = directory .. "/carried.db.refused",
    findings = directory .. "/findings.txt",
    docs_check = directory .. "/docs-check.db",
    translate_check = directory .. "/translate-check.db",
    uses = directory .. "/uses-by-source.db",
    stores = directory .. "/stores",
    bin = directory .. "/bin",
    tool = directory .. "/bin/cosmic",
    cores = directory .. "/core",
    sanitized = directory .. "/sanitized",
    lock = directory .. "/rebuild.lock",
    holder = directory .. "/rebuild.lock.pid",
    probe = directory .. "/rebuild.lock.probe",
    cosmic_source = directory .. "/cosmic-src",
    used = directory .. "/used",
    zig_global = directory .. "/zig-global",
    zig_cache = directory .. "/zig-cache",
  }
end
local under = paths.under

--- Returns the path to the raw core for `target` that a boot of `layout` reads.
function paths.core(layout: paths.Layout, target: string): string
  return layout.cores .. "/" .. target .. "/cosmic-core"
end

--- Returns the path to the decoder stub for `target` that a boot of `layout` reads ([`core/unzstd.c`]), built beside
--- its core.
function paths.stub(layout: paths.Layout, target: string): string
  return layout.cores .. "/" .. target .. "/cosmic-unzstd"
end

--- Returns the build directory for the project with canonical root `root` under the base `home`: `home` followed by
--- the SHA-256 of `root`, without resolving paths or touching the filesystem. The sandbox uses this to name the build
--- directory for a worker's tree ([`internal.build.test_sandbox`]).
function paths.in_home(root: string, home: string): string
  local base = home:gsub("/+$", "")
  return base .. "/" .. hex_sha256(root)
end

--- Returns true if `path` is a directory owned by this user and not writable by anyone else, because a later run
--- executes the tool kept there. Returns false and an error message otherwise.
local function trusted(path: string): boolean, string
  local st, trouble = stat(path)
  if st == nil then return false, path .. ": " .. trouble end
  if st.kind ~= "dir" then return false, path .. ": not a directory" end
  if st.uid ~= getuid() then return false, path .. ": owned by another user" end
  if (st.mode & 0x12) ~= 0 then return false, path .. ": writable by its group or others" end
  return true, ""
end

local record Location
  --- The base the directory is in, canonical as far as it exists.
  home: string
  --- The build directory.
  output: string
  --- Whether the base is the user's cache, not COSMIC_BUILD_HOME's.
  cache: boolean
  --- The reason there can be no build directory for the root at all, as [`cosmic.project`]'s Location reports it, or
  --- "" if there is a build directory.
  none: string
end

--- Returns the location of `root`'s build directory as [`cosmic.project`]'s `directory` determines it, or nil and an
--- error message if it is refused. When there is no build directory and no configuration to fix, the returned
--- location sets `none` to the reason.
local function location(root: string, environment?: {string:string}): Location?, string
  local found, trouble = project_directory(root, environment)
  if found == nil then return nil, tostring(trouble) end
  if found.none ~= "" then
    return { home = "", output = "", cache = false, none = found.none }, ""
  end
  local output = found.directory
  local given: string
  if environment ~= nil then
    given = environment["COSMIC_BUILD_HOME"] or ""
  else
    given = Env.read("COSMIC_BUILD_HOME") or ""
  end
  return { home = dirname(output), output = output, cache = given == "", none = "" }, ""
end

--- Returns `root`'s build directory without creating it. Returns nil and an error message if `root` is not a
--- directory, COSMIC_BUILD_HOME is set but not absolute, the base or the directory is not this user's alone, there is
--- no cache directory to put it in, or the build directory would be inside `root`.
function paths.directory(root: string, environment?: {string:string}): string?, string
  local selected, trouble = location(root, environment)
  if selected == nil then return nil, trouble end
  if selected.none ~= "" then return nil, selected.none end
  return selected.output, ""
end
local directory_of = paths.directory

--- Returns `root`'s build directory for a lookup that may find none. Returns nil and "" if there can be no build
--- directory for `root` (no cache directory, or a build directory that would be inside `root`, as for a directory
--- above the base), so the lookup treats the project as never built. Returns any other error the same way
--- [`directory`] does.
function paths.optional(root: string, environment?: {string:string}): string?, string
  local selected, trouble = location(root, environment)
  if selected == nil then return nil, trouble end
  if selected.none ~= "" then return nil, "" end
  return selected.output, ""
end

--- Returns a string identifying this process's view of the filesystem: the current boot ID and mount namespace, read
--- from /proc. Returns "" if either cannot be read (such as on macOS or in a sandbox without /proc). Another machine
--- sharing the cache has a different boot, and a container, sandbox, or `unshare -m` has a different namespace, so
--- none of them judges a checkout it may not see.
function paths.view(): string
  local boot, _ = Fs.read("/proc/sys/kernel/random/boot_id")
  local namespace, _ = Fs.readlink("/proc/self/ns/mnt")
  if boot == nil or namespace == nil then return "" end
  local id = boot:match("^(%x[%x-]*)%s*$")
  if id == nil or namespace:match("^mnt:%[%d+%]$") == nil then return "" end
  return id .. " " .. namespace
end

--- Returns the use record [`prepare`] writes for the canonical root `canonical`: the view (`view`, defaulting to
--- [`paths.view`]), the root, and the device of its parent directory. Returns "" if any of these cannot be read,
--- which names no checkout.
function paths.record(canonical: string, view?: string): string
  view = view or paths.view()
  local parent, _ = stat(dirname(canonical))
  if view == "" or parent == nil then return "" end
  return view .. "\n" .. canonical .. "\n" .. tostring(parent.dev)
end

--- Creates the build directory `out` if it is missing, checks that it is trusted, and writes `record` as its use.
--- Opens the directory before writing the record so a `cosmic cache clean` that finds the record also finds the
--- holder. Returns nil and an error message if creating or checking `out` fails.
local function recorded(out: string, record: string): paths.Entered?, string
  local created, create_trouble, errno = mkdir(out, 0x1c0)
  if not created and errno ~= EEXIST then
    return nil, "build directory " .. out .. ": " .. create_trouble
  end
  local valid, out_trouble = trusted(out)
  if not valid then return nil, "build directory " .. out_trouble end
  local fd, _ = sys.open(out, sys.O_RDONLY)
  local _, _ = Fs.write(under(out).used, record, 0x180)
  return { directory = out, fd = fd }, ""
end

--- The name in the base of the lock that [`prepare`] takes shared, and that [`internal.build.cache_lifetime`] and
--- [`internal.build.cache_places`] take exclusive to set a directory aside.
local GATE <const> = ".pruning.lock"

--- Timeout in milliseconds when waiting for the gate lock. Each holder keeps the lock for a few system calls.
local GATE_MS <const> = 2000

--- Takes the lock in `base` that separates recording a use ("shared") from setting a directory aside ("exclusive").
--- Returns the lock's file descriptor, which the caller closes to release the lock, or nil if the lock cannot be
--- acquired, such as in a base a sandbox holds read-only.
function paths.gate(base: string, mode: string): integer?
  local fd, _ = sys.open(base .. "/" .. GATE, sys.O_RDWR | sys.O_CREAT | sys.O_NOFOLLOW, 0x180)
  if fd == nil then return nil end
  local held, _ = sys.flock(fd, if mode == "shared" then "shared" else "exclusive" end, GATE_MS)
  if held then return fd end
  local _, _ = sys.close(fd)
  return nil
end

--- Returns `root`'s build directory, creating it and its base if missing (each new directory with mode 0700) and
--- checking that it is this user's alone. Returns nil and an error message if locating, creating, or checking fails;
--- a directory that fails the check is never repaired, only refused.
---
--- Records the use in [`Layout.used`] to keep the directory from [`internal.build.cache_lifetime`] pruning, writing
--- the [`view`] and the canonical root ([`record`]) so a pass can tell when the checkout is gone. The record is
--- written whole beside the rest. Failing to record it, such as in a directory a sandbox holds read-only, does not
--- fail the call.
---
--- Creating the directory and recording its use run under [`gate`]. A pruning pass or `cosmic cache clean` either
--- sets the old directory aside first (so this call creates a new one) or reads the new record and leaves the
--- directory alone, whether or not the caller takes a lock later. If the gate cannot be acquired in time or the base
--- is read-only, the call proceeds without it.
---
--- Returns the directory with an open file descriptor for the caller to close. A run that opens the working database
--- keeps this descriptor ([`internal.build.work`]'s `open`) so it is seen as using the directory even while it has no
--- file open there. If the directory cannot be opened, the call still enters it without a descriptor.
function paths.enter(root: string, environment?: {string:string}): paths.Entered?, string
  local selected, trouble = location(root, environment)
  if selected == nil then return nil, trouble end
  if selected.none ~= "" then return nil, selected.none end
  if selected.cache then
    local made, made_trouble = cache_dir("trees", { environment = environment })
    if made == nil then return nil, "build directory base " .. tostring(made_trouble) end
  else
    local made, made_trouble = mkdirs(dirname(selected.home))
    if not made then return nil, "COSMIC_BUILD_HOME " .. tostring(made_trouble) end
    local created, create_trouble, errno = mkdir(selected.home, 0x1c0)
    if not created and errno ~= EEXIST then
      return nil, "COSMIC_BUILD_HOME " .. selected.home .. ": " .. create_trouble
    end
    local valid, home_trouble = trusted(selected.home)
    if not valid then return nil, "COSMIC_BUILD_HOME " .. home_trouble end
  end
  local out = selected.output
  local canonical, _ = sys.realpath(root)
  local record = if canonical ~= nil then paths.record(canonical) else "" end
  local gate = paths.gate(selected.home, "shared")
  local entered, made_trouble = recorded(out, record)
  if gate ~= nil then local _, _ = sys.close(gate) end
  if entered == nil then return nil, made_trouble end
  return entered, ""
end

--- Calls [`paths.enter`] and closes the directory descriptor, returning the directory path or nil and an error
--- message.
function paths.prepare(root: string, environment?: {string:string}): string?, string
  local entered, trouble = paths.enter(root, environment)
  if entered == nil then return nil, trouble end
  if entered.fd ~= nil then local _, _ = sys.close(entered.fd) end
  return entered.directory, ""
end
local prepare = paths.prepare

--- Returns `root`'s build directory, or raises the diagnostic if it cannot be named.
function paths.required(root: string, environment?: {string:string}): string
  local directory, trouble = directory_of(root, environment)
  if directory == nil then error(trouble, 0) end
  return directory
end
local required = paths.required

--- Returns the layout of `root`'s build directory, or raises a diagnostic if it cannot be named, as [`required`]
--- does.
function paths.resolve(root: string, environment?: {string:string}): paths.Layout
  return under(required(root, environment))
end

--- Writes `text` to the descriptor `fd`. Returns true if all of `text` was written, or false and an error message
--- otherwise.
-- TODO: write to Fs.stdout and Fs.stderr once internal/ci/cosmic-driver.pin names
-- a release whose Fs.File has write: this file runs on the pinned release.
local function put(fd: integer, text: string): boolean, string
  local wrote, why = sys.write(fd, text)
  if wrote == nil then return false, why end
  if wrote ~= #text then return false, "a write was cut short" end
  return true, ""
end

--- Prints the build directory for `root`. Bootstrap scripts run this file standalone before the project's modules are
--- built. Takes `[--prepare] <project-root>`. Pass `--prepare` to create the directory first ([`prepare`]).
function paths.main(argv: {string}): integer
  local making = argv[1] == "--prepare"
  local at = if making then 2 else 1 end
  local project = argv[at]
  if project == nil or argv[at + 1] ~= nil then
    local _, _ = put(2, "usage: internal/build/paths.tl [--prepare] <project-root>\n")
    return 2
  end
  local resolve = directory_of
  if making then resolve = prepare end
  local directory, trouble = resolve(project)
  if directory == nil then
    local _, _ = put(2, "internal/build/paths.tl: " .. trouble .. "\n")
    return 1
  end
  local printed, print_trouble = put(1, directory .. "\n")
  if not printed then
    local _, _ = put(2, print_trouble .. "\n")
    return 1
  end
  return 0
end

return paths
