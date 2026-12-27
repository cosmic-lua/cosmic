--- The directory of a project's generated files, and the name of
--- everything a build keeps there. It lies outside the project's sources,
--- under `$XDG_CACHE_HOME/cosmic/trees` (`$HOME/.cache/...` without it) or
--- the absolute base `COSMIC_BUILD_HOME` names, in a directory of its own
--- named by the SHA-256 of the project root's canonical path: worktrees
--- and projects keep apart even under one base, and a link to a root
--- names the root's own. Nothing falls back to the checkout's `o/`: a
--- base that cannot be named or trusted, or that would put the directory
--- inside the sources, is an error that names it. [`cosmic.project`]'s
--- `directory` names and refuses it; this module adds what a build keeps
--- there ([`Layout`]) and makes it ([`prepare`]).
---
--- Bootstrap and the running tool use the same resolver so a build, its
--- database and its lock always name the same directory: a consumer asks
--- [`resolve`] (or [`under`], given the directory a boot was handed)
--- rather than spell a path of its own, which `cosmic check .`
--- holds the tree to ([`internal.build.tree_checks.readers`]' `build_directory`).
---
--- internal/build/zig.tl and bin/cosmic run this file standalone on the bootstrap
--- release ([`main`]), so it uses nothing of the standard library that
--- release ([`internal/ci/cosmic-driver.pin`]) lacks. internal/build/zig.tl spells the
--- lock's names itself, which internal/build/paths_test.tl holds to [`Layout`].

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
  --- A build directory made and its use recorded ([`paths.enter`]).
  record Entered
    directory: string
    --- The directory, open; nil where it cannot be, as in a sandbox that lets no one list it.
    fd?: integer
  end

  --- What a build keeps in its directory, each by its path where
  --- `directory` is.
  record Layout
    --- The build directory itself.
    directory: string
    --- The projection, `cosmic.db`: a pure function of the tree.
    projection: string
    --- What a `cosmic test` of named files, or the boot it started, wrote of the tree without the other tests,
    --- `cosmic.part.db`, where those have yet to be compiled ([`internal.build.importer`]'s `apart`). Only they read it.
    part: string
    --- The last good documentation of the modules the projection has no rows of ([`internal.build.left_rows`]),
    --- `cosmic.db.left`; none where it lacks none.
    left: string
    --- The working database, `build.db` ([`internal.build.work`]).
    working: string
    --- The projection less the tree's tests and examples, which the
    --- tool carries, `carried.db`.
    carried: string
    --- The mark internal/build/boot.tl's `--stage` leaves where the
    --- tree's checker refused the tree and said why, `carried.db.refused`:
    --- what zig's build, which exits 1 for any step that failed, does not
    --- tell internal/build/zig.tl, so a stale tool that booted does not
    --- repeat its own rebuild's findings after the stage's.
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
    --- Where `bin/zig build sanitized` puts the checked core and its tool,
    --- the tool where [`under`] names one.
    sanitized: string
    --- The rebuild lock ([`internal.build.rebuild_lock`]), the one lock every
    --- build in the directory takes.
    lock: string
    --- Which run holds the lock, and what it is doing.
    holder: string
    --- Where the lock's holder sets the tool's database aside to read
    --- it ([`internal.build.reboot`]).
    probe: string
    --- Where `cosmic lsp` puts the source of a module of the binary's own
    --- standard library that it responds to a go to definition with, a
    --- directory for each module's source hash
    --- ([`internal.build.lsp.source`]'s `extracted`).
    cosmic_source: string
    --- The record of the directory's last use: a file whose
    --- modification time [`prepare`] sets and whose text names the
    --- [`view`] it was written in and the canonical root, on two lines,
    --- which [`internal.build.cache_lifetime`] prunes the directory by.
    used: string
    --- zig's global cache where the user has no cache directory.
    zig_global: string
    --- zig's project cache where the user has no cache directory.
    zig_cache: string
  end
end

--- The layout of the build directory `directory`, named without
--- touching the filesystem. A boot handed its directory (build.zig's
--- install prefix, or the sanitized one beneath it) names it so.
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

--- The raw core of `target` a boot of `layout` reads.
function paths.core(layout: paths.Layout, target: string): string
  return layout.cores .. "/" .. target .. "/cosmic-core"
end

--- The decoder stub of `target` a boot of `layout` reads
--- ([`core/unzstd.c`]), built beside its core.
function paths.stub(layout: paths.Layout, target: string): string
  return layout.cores .. "/" .. target .. "/cosmic-unzstd"
end

--- The build directory of the project whose canonical root is `root`,
--- under the base `home`: the base and the SHA-256 of the root's path,
--- with nothing resolved or looked at. The sandbox names the directory a
--- worker has its tree's in by this ([`internal.build.test_sandbox`]).
function paths.in_home(root: string, home: string): string
  local base = home:gsub("/+$", "")
  return base .. "/" .. hex_sha256(root)
end

--- Whether the directory at `path` is one to keep builds in: this user's
--- and writable by no one else, since a later run executes the tool kept
--- there.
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
  --- Why there can be no build directory for the root at all, as
  --- [`cosmic.project`]'s Location says it; "" where there is one.
  none: string
end

--- Where `root`'s build directory is, as [`cosmic.project`]'s
--- `directory` names it and refuses it, or nil and why: a location whose
--- `none` says why there is none where that is no configuration to fix.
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

--- `root`'s build directory, named without making it, or nil and why:
--- `root` is no directory, COSMIC_BUILD_HOME is set but not absolute,
--- the base or the directory is not this user's alone, there is no cache
--- directory to put it in, or it would be inside `root`.
function paths.directory(root: string, environment?: {string:string}): string?, string
  local selected, trouble = location(root, environment)
  if selected == nil then return nil, trouble end
  if selected.none ~= "" then return nil, selected.none end
  return selected.output, ""
end
local directory_of = paths.directory

--- `root`'s build directory for a lookup that may find none: nil with
--- no trouble where there can be no build directory for `root` (no
--- cache directory, or one that would be inside `root`, as for a
--- directory above the base), so the lookup returns as for a project
--- never built. Any other trouble is returned as [`directory`] returns it.
function paths.optional(root: string, environment?: {string:string}): string?, string
  local selected, trouble = location(root, environment)
  if selected == nil then return nil, trouble end
  if selected.none ~= "" then return nil, "" end
  return selected.output, ""
end

--- What names the view of the file system this process has: the boot
--- it runs in and its mount namespace, read from /proc; "" where it
--- cannot read them (macOS, a sandbox without /proc). Another machine
--- that shares the cache has another boot, and a container, a sandbox
--- or an `unshare -m` has another namespace, so none of them judges a
--- checkout it may not see.
function paths.view(): string
  local boot, _ = Fs.read("/proc/sys/kernel/random/boot_id")
  local namespace, _ = Fs.readlink("/proc/self/ns/mnt")
  if boot == nil or namespace == nil then return "" end
  local id = boot:match("^(%x[%x-]*)%s*$")
  if id == nil or namespace:match("^mnt:%[%d+%]$") == nil then return "" end
  return id .. " " .. namespace
end

--- The record of use [`prepare`] writes for the canonical root
--- `canonical`: the view (`view`, default [`paths.view`]), the root, and
--- the device of the directory that holds it; "" where any cannot be
--- read, which names no checkout.
function paths.record(canonical: string, view?: string): string
  view = view or paths.view()
  local parent, _ = stat(dirname(canonical))
  if view == "" or parent == nil then return "" end
  return view .. "\n" .. canonical .. "\n" .. tostring(parent.dev)
end

--- Makes the build directory `out` where it is missing, checks it, and writes `record` as its use. The
--- directory is opened before the record is written: a `cosmic cache clean` that finds the record finds the holder too.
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

--- The lock [`prepare`] takes shared, and [`internal.build.cache_lifetime`] and [`internal.build.cache_places`]
--- exclusive to set a directory aside, by its name in the base.
local GATE <const> = ".pruning.lock"

--- How long one waits for the other, in milliseconds: each holds it for a few system calls.
local GATE_MS <const> = 2000

--- Takes the lock that keeps a use being recorded in `base` ("shared") apart from a directory of it being set aside
--- ("exclusive"). Its descriptor, which the caller closes to let go; nil where it cannot be had, as in a base a
--- sandbox holds read-only.
function paths.gate(base: string, mode: string): integer?
  local fd, _ = sys.open(base .. "/" .. GATE, sys.O_RDWR | sys.O_CREAT | sys.O_NOFOLLOW, 0x180)
  if fd == nil then return nil end
  local held, _ = sys.flock(fd, if mode == "shared" then "shared" else "exclusive" end, GATE_MS)
  if held then return fd end
  local _, _ = sys.close(fd)
  return nil
end

--- `root`'s build directory, made where it is missing -- the base too,
--- each new one 0700 -- and checked to be this user's alone. A directory
--- that fails the check is never repaired, only refused. It records the
--- use ([`Layout.used`]), which is what keeps the directory from
--- [`internal.build.cache_lifetime`]'s pruning, and names in it the [`view`] and
--- the canonical root ([`record`]), so a pass can tell the checkout is
--- gone. It is written whole beside the rest, and a failure to record it,
--- in a directory a sandbox holds read-only, is no failure to prepare.
--- The directory is made and its use recorded under the [`gate`], so that
--- pass (and `cosmic cache clean`) either set the old directory aside
--- before, and this makes a new one, or reads the record this writes and leaves the directory, whether
--- or not the caller goes on to take a lock. A gate not had in time, or in
--- a base held read-only, is gone without.
---
--- The directory is returned open, for the caller to close: a run that opens the
--- working database keeps it ([`internal.build.work`]' `open`), and is seen to use the directory by it
--- while it has no file open there. One that cannot be opened is entered without.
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

--- [`paths.enter`] for a caller that does not keep the directory open.
function paths.prepare(root: string, environment?: {string:string}): string?, string
  local entered, trouble = paths.enter(root, environment)
  if entered == nil then return nil, trouble end
  if entered.fd ~= nil then local _, _ = sys.close(entered.fd) end
  return entered.directory, ""
end
local prepare = paths.prepare

--- `root`'s build directory, raising the diagnostic where it cannot be named.
function paths.required(root: string, environment?: {string:string}): string
  local directory, trouble = directory_of(root, environment)
  if directory == nil then error(trouble, 0) end
  return directory
end
local required = paths.required

--- The layout of `root`'s build directory, raising a diagnostic where it
--- cannot be named, as [`required`] does.
function paths.resolve(root: string, environment?: {string:string}): paths.Layout
  return under(required(root, environment))
end

--- Writes the line `text` to the descriptor `fd`: whether all of it went,
--- and why not.
-- TODO: write to Fs.stdout and Fs.stderr once internal/ci/cosmic-driver.pin names
-- a release whose Fs.File has write: this file runs on the pinned release.
local function put(fd: integer, text: string): boolean, string
  local wrote, why = sys.write(fd, text)
  if wrote == nil then return false, why end
  if wrote ~= #text then return false, "a write was cut short" end
  return true, ""
end

--- Prints `root`'s build directory for the bootstrap scripts, which run
--- this file standalone before the project's modules have been built:
--- `[--prepare] <project-root>`, `--prepare` making it first ([`prepare`]).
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
