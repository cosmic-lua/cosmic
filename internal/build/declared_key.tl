--- A test's verdict key is a digest of what the test is given ([`internal.build.test_sandbox`]). It is computed
--- before the test runs from its declared inputs alone ([`internal.build.test_inputs`]), rather than from what the
--- test was seen to read. A verdict under this key stands with no observation to replay. Every run uses this key,
--- sandboxed or not. For an unsandboxed run, the key also includes the tree's location ([`Spec.tree`]).
---
--- Besides its declared inputs, a sandboxed worker can read what every worker is given (internal.build.confine's
--- `worker_unveil`):
---
--- - /proc, the devices a program takes for granted (/dev/null, /dev/zero, /dev/urandom), and /dev/full;
--- - the program's core, plus the program itself only if the module declares `tool`;
--- - a store at o/cosmic.db, included in the key as described below;
--- - system paths (/usr, /bin, /lib, /etc and the like) only if the module declares `system`.
---
--- The worker runs as the user running the tests, with that user's capabilities. The key represents the rest by the
--- host's identity ([`host_identity`]), the system's identity if the module declares `system` ([`system_identity`]),
--- and the runtime's identity, not by their contents. What is left out is noted in the TODOs on each. The worker may
--- not run this program unless its module declares `tool` (internal/build/test_hold.tl). This program runs the tool's
--- own modules, which no part of the test's key covers except o/bin's.
---
--- The key is the digest of:
---
--- - the test: its module path and name (`id`);
--- - `version`, which names how the rest of the key is computed;
--- - the test harness's epoch (internal/build/harness_epoch.tl), the worker timeout (`timeout_ns`), and a digest of
---   the harness's own code ([`internal.build.test_key`]'s `harness_part`): each module a worker loads besides its
---   test's closure ([`internal.build.test_worker`]'s [`worker.loads`]), the sandbox builder's plan
---   ([`internal.build.test_key`]'s `harness_own`), and the code that builds a key and looks up a verdict
---   ([`internal.build.test_key`]'s `key_code`: internal.build.test_key, this module's closure, and
---   internal.build.shared_verdicts' closure), each by its bytecode without debug information.
---   COSMIC_TEST_HARNESS_EPOCH stands in, for tests alone, for an epoch bump;
--- - what runs the test: the runtime identity (the core's digest, its platform and configuration, and the Teal and
---   Lua pins), the digest of the binary's data tables, and the `sandboxed` mark (`runtime`). If an artifact runs the
---   test (the tree's tool or a portable cosmic), this also includes what launches that core ([`launcher_identity`]);
--- - the modules (and, for a worker without a sealed database, the declarations) that the program carries outside the
---   tree: in a project tree, this is the standard library, which the worker loads from the program and is not part
---   of its closure (`library`);
--- - the host it runs on ([`host_identity`]): its kernel, the user and capabilities the tests run with, which /proc a
---   sandbox gets, and what the host reports about itself. Only if the module declares `cpu_features`, this includes
---   the processor features a core selects code by ([`host_cpu`]). Only if the module declares `system`, this
---   includes what the host has installed ([`system_identity`]): its packages, the system it reports itself as, and
---   its system name;
--- - the module's graph key ([`internal.build.module`]'s `graph_key`), covering its import graph's kinds and sources,
---   including the standard library;
--- - the compiler's identity ([`internal.build.code_identity`]), as the running tool names it, only if the module's
---   import closure contains a module that reads it ([`internal.build.key_parts`]' `meta_readers`), which a worker's
---   [`Store.meta`] returns from the tool's own database. COSMIC_TEST_COMPILER_SALT stands in, for tests alone, for a
---   compiler with another identity that produces the same bytecode;
--- - the declaration itself, as [`test_inputs.canonical`] spells it;
--- - what the host found for each requirement the module declares ([`internal.build.host_requires`]), by name and
---   result (such as a Landlock ABI or a program digest): one line per present result, and none if the module
---   declares no requirements. A module with a missing requirement does not run and has no key;
--- - the contents of every declared or default input: each file in the import closure; each tree path it `reads` and
---   the fuzz corpora (a file by its contents, a directory by its listing and all entry contents beneath it); o/bin
---   if it declares `tool`, including each program in it and the program that runs it ([`program_identity`]) by its
---   image, its rows except those that change on every tree edit, and the path it was built at (`program`); the
---   projection o/cosmic.db if it declares `store`, by its rows except the meta rows that a program's key also omits,
---   or otherwise the address of the closure store given in its place; each `host` path; and each file above the
---   project named by a `/parent/` grant, by its relative path (`parent`);
--- - the environment given to the worker ([`test_sandbox.environment`]): the pinned and declared variables, except
---   cache locations, which are not inputs ([`cache_places`]). A sandboxed worker's PATH, boot, and sandbox settings
---   use fixed values on every host rather than the runner's, and so does any worker's HOME (sandboxed or not) if its
---   module declares no host cache, so they do not change the key;
--- - the tree's location, only for a worker not given the tree at /tree by a sandbox ([`Spec`]'s `tree`).
---
--- The compiler is keyed by what it produces, not by its identity. Its identity digests every module that a compile
--- or parse runs to decide what it stores ([`internal.build.code_identity`]). Most edits to those modules (a
--- refactor, a comment, or a faster path) do not change the output, so keying on the compiler identity would rerun
--- every test for any of those edits. What a worker runs from the compiler is the bytecode of the modules in its
--- closure. Its store holds each module's bytecode and rows and is keyed by its address
--- ([`internal.build.closure_store`]), just as the projection is keyed by its contents. The compiler that Teal itself
--- compiles to (`vendor.tl`) is carried by its bytecode too. Whether a module compiles is not a test verdict. A build
--- that rejects a module runs no tests.
---
--- Everything a worker runs from the tree is therefore keyed directly if it is in the worker's closure, and otherwise
--- included in the harness digest with the rest of the harness. `judge` in [`internal.build.test_worker`] fails a
--- test if its worker loads a module carried by the tool that is in neither its closure nor the harness (such as a
--- top-level require added to internal.build.test_worker, or a lazy require a worker reaches) and names that module,
--- so the harness digest (`harness` in [`internal.build.test_key`]) covers all that a worker runs. The harness
--- includes only what a worker loads, not every module its modules require. Teal erases a `local type` require so it
--- loads nothing, and any run-time behavior of an imported type (an `is` check against a record's `where` clause, or
--- enum membership) is compiled into the importer's bytecode.
---
--- A test's closure follows the same rule (`type_only_imports` in [`internal.build.test_key`]). A module that an
--- importer requires only for types is excluded from the closure, from the key, from the store, and from the modules
--- the worker may `require`. An edit to a type-only module that leaves the importer's bytecode unchanged reruns no
--- tests. An edit that the importer's bytecode depends on changes the importer's bytecode. A test module's own
--- `local type` requires are followed, so a test that type-checks a snippet brings the sources the checker reads into
--- its closure. All `local type` requires are followed in the closure of a test that checks Teal ([`cosmic.load`],
--- [`cosmic.teal`]), because its checker reads their types.
---
--- The harness (what a worker loads, the sandbox builder, and the code that computes a key) is keyed by a digest of
--- its bytecode without debug information, alongside the epoch. An edit that changes its behavior reruns every test,
--- while an edit to a comment or doc reruns none. Without this digest in the key, a version of the key code that maps
--- a test's inputs to the same key another version computes for different inputs (for example, a digest that misses a
--- rewrite with the same size and timestamps) would keep the old verdict in build.db and in the verdicts shared
--- across checkouts. The same would happen for a pass earned through a hole in the sandbox, because a fix that
--- tightens a hold or a bind changes no other part of the key.
---
--- The digest also includes what internal.build.test_key decides about a worker's holds (the names of the tree's
--- modules and declarations that a `require` or a store lookup refuses). Those holds are passed to the worker and
--- named nowhere else in the key. It would be unsound to read what compiled the tool by any means other than
--- `compiled_by` in [`Store.meta`].
---
--- Host caches declared by a test are not keyed: they are content-addressed and never change a result
--- ([`internal.build.caches`]). Neither are the environment variables that the runner adds to start a worker (those
--- from [`Proc.relaunch`] and COSMIC_COVERAGE_STARTUP). They name where the core is and which descriptors it
--- receives, which the runtime identity already covers, and keying them would put this host's cache path into every
--- key. A test that reads a declared directory containing a link out of the tree has no key and always runs, because
--- a sandbox follows the link to content outside the key. A test that declares `network` names only loopback
--- addresses ([`cosmic.test`]), which the worker's own loopback serves offline. Those addresses are keyed with the
--- declaration.
---
--- Nothing in a sandboxed key names where the tree lives. A path in the tree is keyed by its name relative to the
--- tree, and each `:`-separated part of an environment variable's value is keyed through `tree_name`. Another
--- checkout of the same content therefore produces the same key, and verdicts are shared by that key alone
--- ([`internal.build.shared_verdicts`]). An unsandboxed worker sees the tree at its real path rather than at /tree,
--- so its key includes that path (`tree` in [`Spec`]). It shares verdicts only with a checkout at the same path.
---
--- Files are hashed once per run. A file whose `lstat` metadata matches the last time it was hashed is not read at
--- all: [`Digests`] caches each hash by its `lstat` metadata (including change time), and build.db persists those
--- hashes across runs.

local Fs = require("cosmic.fs")
local file_time = require("internal.build.file_time")
local build_paths = require("internal.build.paths")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local artifact = require("internal.build.artifact")
local confine = require("internal.build.confine")
local core_image = require("internal.build.core_image")
local hashing = require("internal.build.digest")
local key_parts = require("internal.build.key_parts")
local meta_keys = require("internal.build.meta_keys")
local test_inputs = require("internal.build.test_inputs")

-- Hashing and formatting use internal.build.digest and internal.build.key_parts, and timing uses the system binding
-- rather than cosmic.hash, cosmic.codec, or cosmic.clock, so a key's value depends on no library module outside the
-- harness (`harness` in internal.build.test_key).
local hex, hex_sha256 = key_parts.hex, hashing.hex_sha256

--- Returns the realtime clock in nanoseconds since the epoch, straight from the binding.
local function now_ns(): integer
  local reading, trouble = sys.clock_gettime(sys.CLOCK_REALTIME)
  if reading == nil then error("clock_gettime(CLOCK_REALTIME): " .. trouble, 2) end
  return reading
end

--- Returns the monotonic clock in nanoseconds, straight from the binding.
local function monotonic_ns(): integer
  local reading, trouble = sys.clock_gettime(sys.CLOCK_MONOTONIC)
  if reading == nil then error("clock_gettime(CLOCK_MONOTONIC): " .. trouble, 2) end
  return reading
end

local build_directory = build_paths.required

local record declared_key
  --- Re-exported from internal.build.key_parts as this module's own.
  mut reads_compiler: function(closure: {string}): boolean

  --- What a run caches about the files it keys, kept for the run.
  record Digests
    root: string
    --- `root` with its links resolved.
    real_root: string
    --- Build directory for `root` ([`internal.build.paths`]), outside the tree, referenced by a declaration of `o`,
    --- along with its resolved path.
    output: string
    real_output: string
    --- Maps each file's absolute path to `signature` .. "\0" .. hex sha256. `signature` is what `lstat` returned when
    --- the file was hashed.
    hashed: mut {string:string}
    --- Paths in `hashed` that this run looked up, returned by `kept`.
    used: mut {string:boolean}
    --- Keys for `program` entries too fresh to store in `hashed`, in the same format as `hashed`, kept for this run
    --- only.
    this_run: mut {string:string}
    --- Launcher identity seeded by the parent run ([`seed_launcher`]): the program's `lstat` signature .. "\0" .. its
    --- launcher identity, at whatever path this run finds it. Nil if none.
    mut seeded?: string
    --- Program identity ([`program`]) in the same format as `seeded`. Nil if the seed held none.
    mut seeded_program?: string
    --- When set, caches each lookup result by its request key while the run keys its selected tests before any test
    --- starts, so one result serves them all. Nil afterward, when lookups run again.
    mut snapshot?: mut {string:string}
    --- How many files were read to be hashed, and the time spent keying.
    mut read: integer
    mut spent_ns: integer
  end

  --- Result returned by [`program_parts`].
  record ProgramParts
    --- The program's identity as [`program`] builds it, except what `rows` holds: everything every run reads, or
    --- could read without reporting it (its cores, its database schema, and the rest of its meta).
    rest: string
    --- Digest of each part a process reports by name (`watch_binary` in core/store.c): a module's rows in
    --- `by_name_tables` by module name, the listing of a module table ("list modules"), a whole table ("table docs"),
    --- and each meta row that changes with the tool's own code ("meta compiled_by", [`meta_keys.moving`]). Also holds
    --- the modules' compile keys under "keys of modules", which no process reports reading; only the program's
    --- identity depends on them.
    rows: {string:string}
  end

  --- What one test's key is made of.
  record Spec
    id: string
    --- Module path shared by all tests whose specs are identical except for `id`.
    group: string
    --- The module's `graph_key` ([`internal.build.module`]), covering the sources of every module it reaches (whereas
    --- its compile key holds only what the module names). Set to "pure" for a test given the pure store, because the
    --- store's address is in `closure_store` and `graph_key` changes with comments.
    module_key: string
    runtime: string
    --- Identity of the compiler code and the code that compiled the running tool (`compiled_by` in its `meta`) if the
    --- module's closure reads it ([`reads_compiler`]), or "" otherwise.
    compiler: string
    --- The harness's epoch (internal/build/harness_epoch.tl) and the digest
    --- of its code ([`internal.build.test_key`]'s `harness_part`): what every
    --- worker runs of the tree beside its closure, what makes its sandbox,
    --- and what computes this key.
    epoch: string
    --- The timeout its worker runs under, in nanoseconds.
    timeout_ns: integer
    --- Identity of the running program ([`program_identity`]) for tests that invoke it: the tree's tool, the
    --- sanitized tool, or a portable cosmic, whichever is running.
    program?: string
    --- The host's identity ([`host_identity`]), which every key holds.
    host: string
    --- Processor features ([`host_cpu`]), included only when the module declares `cpu_features`. Nil otherwise.
    mut cpu?: string
    --- What the host has installed ([`system_identity`]), included only when the module declares `system`. Nil
    --- otherwise.
    system?: string
    --- When an artifact runs the tests (`runtime_context` "portable-v1" in Store.meta: the tree's tool or a portable
    --- cosmic), the identity of what runs its core ([`launcher_identity`]). For a worker run on a sealed database
    --- (which no launcher starts), the identity of the core it runs. Nil when a host program ("host-v1") or a core
    --- run against its own database ("database-v1") runs the tests, because its core is all there is ahead of its
    --- database.
    launcher?: string
    --- The digest of the modules and declarations that the running program carries and the tree lacks
    --- ([`internal.build.test_key`]'s `library_digest`). In a project's tree, this is the digest of the standard
    --- library that workers load from the program. For a worker on a sealed database, which holds no declaration, it
    --- is the digest of the modules alone.
    library: string
    --- The module's declaration, as [`test_inputs.canonical`] spells it.
    declaration: string
    --- What the host found for each requirement the module declares ([`internal.build.host_requires`]), mapped by
    --- name to the key text of a `present` result. Only a module whose requirements are all present is keyed. Nil or
    --- empty if the module declares no requirements, in which case the key omits this part.
    requires?: mut {string:string}
    effective: test_inputs.Effective
    --- The environment its worker is given.
    environment: {string:string}
    --- Whether the worker may run this program even though its module does not declare `tool`
    --- ([`internal.build.test_key`]'s `can_forbid`). If true, o/bin is keyed as if the module declared `tool`.
    runs_tool?: boolean
    --- Whether `program` and each program of o/bin are keyed by everything they carry except their modules' own rows
    --- ([`program_parts`]), producing a key that holds only what a test's runs read of them.
    program_rest?: boolean
    --- The address of the store of the module's import closure given to the worker at o/cosmic.db if the module does
    --- not declare `store` ([`internal.build.closure_store`]'s `address`). Nil if the worker is given the whole
    --- projection, which is keyed by its contents.
    closure_store?: string
    --- The format of the checks that a checked run (`cosmic test --check-types`) writes during compilation
    --- ([`internal.build.test_key`]'s `checks_part`), or nil for an ordinary run. Held by name, so a checked key
    --- never matches an ordinary key regardless of the bytes.
    checks?: string
    --- The build-directory file given to the worker at o/cosmic.db if its module declares `store`. Nil defaults to
    --- `cosmic.db` (the tree's projection); a checked run uses `cosmic.checked.db`, the projection it was compiled
    --- into. Under the name o/cosmic.db, the key holds that file's rows except the meta rows that
    --- [`internal.build.meta_keys`] leaves out.
    projection_file?: string
    --- The path to the tree for an unsandboxed worker ([`internal.build.test_key`]'s `prepare`), which sees the tree
    --- at its real path rather than at /tree. Its verdict may depend on that path, so the verdict stands only in a
    --- checkout at that path. Nil for a sandboxed worker, whose key does not include the tree's location.
    tree?: string
  end

  --- Sources for [`host_identity`] and [`system_identity`] in a test. Each field is a path except `sysname`,
  --- `machine`, `own_proc` (whether a sandbox gets its own /proc), `host_id` (the value of `host_variable`),
  --- `system_id` (the value of `system_variable`), and the ids.
  record HostSources
    packages?: {string}
    --- The system the host reports, followed by its kernel release and version. [`system_identity`] reads the first,
    --- [`host_identity`] reads the second (its series, [`host_kernel`]), and nothing reads the third. Defaults to
    --- `system_sources(sysname)`.
    mut system?: mut {string}
    --- The kernel name from `uname`, which chooses where `system` looks when `system` is nil ([`system_sources`]).
    mut sysname?: string
    mut system_id?: string
    mut status?: string
    --- The processor's features, as [`sys.cpu_features`] names them,
    --- which [`host_cpu`] reads.
    mut cpu_features?: {string}
    --- The machine whose features `cpu_features` keys (`dispatched`).
    machine?: string
    mut own_proc?: boolean
    --- The Landlock ABI this host gives, 0 for none
    --- ([`confine.landlock_abi`]).
    mut landlock?: integer
    mut host_id?: string
    mut uid?: integer
    --- The group and supplementary groups this process runs with, as returned by [`sys.getgid`] and
    --- [`sys.getgroups`]. A host without /proc/self/status (`status`) is keyed by these instead of its Gid and Groups
    --- lines.
    gid?: integer
    groups?: {integer}
  end
end

-- Key parts that workers also format live in internal.build.key_parts so workers do not load this module. Re-export
-- the compiler's readers here so existing callers do not need to move.
local key_part, tree_name = key_parts.key_part, key_parts.tree_name
declared_key.reads_compiler = key_parts.reads_compiler

--- The prefix of every key, identifying how its parts are computed. Bump this by hand when fixing how a part is
--- computed by code not covered by any key's own code, such as the build code that computes a module's graph key
--- ([`internal.build.importer`]). Otherwise, a verdict cached under a wrongly computed key would remain valid. A
--- change to this module's bytecode changes every key automatically through the harness digest above.
--- internal/build/declared_key_pins_test.tl pins that graph key over a fixed tree and fails, naming this constant,
--- when an edit changes it.
local version <const> = "declared-5"

--- A file modified within this window may be modified again in the same timestamp tick without `lstat` showing a
--- change, so its digest is recomputed rather than cached, as in [`internal.build.work`].
local settle_ns <const> = 2 * 1000 * 1000 * 1000

--- Returns the `lstat` metadata used to cache a file's hash: size, modification time, change time, inode, and device.
--- No write can set back the change time, unlike `touch -r` or `cp -p` setting back the modification time over a
--- same-size rewrite.
local function signature(st: sys.Stat): string
  return tostring(st.size) .. " " .. tostring(file_time.ns(st.mtime, st.mtime_ns)) .. " " ..
    tostring(file_time.ns(st.ctime, st.ctime_ns)) .. " " .. tostring(st.ino) .. " " ..
    tostring(st.dev)
end

--- Returns a run's digests for the tree at `root`, seeded with `remembered` from an earlier call to `kept` (each
--- entry holds an absolute path, its `lstat` signature, and its sha256). The build's staged hashes are not used
--- because staging does not record change time, so a file rewritten in place with its modification time set back
--- would return its old hash.
function declared_key.digests(root: string, remembered?: {{string}}): declared_key.Digests
  local hashed: mut {string:string} = {}
  for _, row in ipairs(remembered or {}) do
    local path, said, hash = row[1], row[2], row[3]
    if path == nil or said == nil or hash == nil then
      error("declared_key: a remembered row is a path, what lstat said and a hash", 2)
    end
    hashed[path] = said .. "\0" .. hash
  end
  local real, _ = sys.realpath(root)
  local output = build_directory(root)
  local real_output, _ = sys.realpath(output)
  return { root = root, real_root = real or root, output = output,
    real_output = real_output or output, hashed = hashed, used = {}, this_run = {},
    read = 0, spent_ns = 0 }
end

--- Returns the entries from `digests` to save for a later run, in the format `digests` accepts: each looked-up file
--- that has a cached hash, sorted by path.
function declared_key.kept(digests: declared_key.Digests): {{string}}
  local out: mut {{string}} = {}
  local paths: mut {string} = {}
  for path in pairs(digests.used) do
    paths[#paths + 1] = path
  end
  table.sort(paths)
  for _, path in ipairs(paths) do
    local was = digests.hashed[path]
    -- A file digest, or a carried database's row digest ("rows\n" and a digest, from [`projection`]).
    local said, hash = (was or ""):match("^([^\0]*)\0(%x+)$")
    if said == nil then said, hash = (was or ""):match("^([^\0]*)\0(rows\n%x+)$") end
    -- Or a program's parts ([`spelled_parts`]). The reason a program has no parts is not kept, because a later run
    -- may find parts.
    if said == nil then said, hash = (was or ""):match("^([^\0]*)\0(parts\n[^\0]+)$") end
    if said ~= nil and hash ~= nil then out[#out + 1] = { path, said, hash } end
  end
  return out
end

--- Freezes `digests` so each lookup returns one consistent result for a selection of a run.
function declared_key.freeze(digests: declared_key.Digests)
  digests.snapshot = {}
end

--- Ends the snapshot so lookups query the tree again.
function declared_key.thaw(digests: declared_key.Digests)
  digests.snapshot = nil
end

--- Returns the hex sha256 of the regular file at `path` described by `st`, reusing the hash from `digests` if it was
--- hashed with the same `lstat` metadata.
local function contents(digests: declared_key.Digests, path: string, st: sys.Stat): string
  local said = signature(st)
  digests.used[path] = true
  local was = digests.hashed[path]
  if was ~= nil and was:sub(1, #said + 1) == said .. "\0" then return was:sub(#said + 2) end
  local data, _ = Fs.read(path)
  digests.read = digests.read + 1
  if data == nil then return "unreadable" end
  local hash = hex_sha256(data)
  if file_time.ns(st.mtime, st.mtime_ns) < now_ns() - settle_ns then
    digests.hashed[path] = said .. "\0" .. hash
  end
  return hash
end

--- The `meta` rows of a carried database or projection that a key includes: all except those
--- [`internal.build.meta_keys`] omits. The omitted rows change with the whole tree (`boot_hash`, `projected`,
--- `projected_code`) or name the checkout path (`built_from`, except when it is "/tree"), and each notes why no
--- reader's verdict depends on it.
local held_meta <const> = meta_keys.held()

--- Tables in a program's carried database whose rows each belong to one module, stub, or declaration by `path`
--- ([`program_parts`]). True if a process reports reads of the table's listing (`path`, `kind`, `file`) separately;
--- false if it reports a query of the table as a whole.
local by_name_tables <const>: {string:boolean} = {
  modules = true, stubs = true, decls = true, imports = false, decl_imports = false,
}

--- A cell longer than this is spelled as its SHA-256 rather than hex bytes. A module's source and bytecode make up
--- most of a program, and hashing them is several times faster; below this limit, a digest costs more than it saves.
local spelled_most <const> = 64

--- Returns the SQL expression that spells the column `quoted` (a quoted column name) in a row's digest: its type
--- followed by its bytes. Text is spelled as a blob because quote() ends text at its first NUL. A value longer than
--- [`spelled_most`] follows `#` and any other follows `:`, so no two forms spell the same.
local function spelled_cell(quoted: string): string
  local kind = "typeof(" .. quoted .. ")"
  return kind .. " || CASE WHEN " .. kind .. " IN ('text', 'blob') AND octet_length(" .. quoted .. ") > " ..
    tostring(spelled_most) .. " THEN '#' || hex(sha256(" .. quoted .. ")) ELSE ':' || quote(CASE WHEN " .. kind ..
    " = 'text' THEN CAST(" .. quoted .. " AS BLOB) ELSE " .. quoted .. " END) END"
end

--- Returns the digest of the rows in table `quoted` (quoted for `"..."`) that match `where`, with each row spelled by
--- `parts` and sorted by the spelled result. Returns nil and an error message if the query fails.
local function digest_of(db: Sqlite.Handle, parts: {string}, quoted: string, where: string): string?, string
  local digest, trouble = db:rows(
    "SELECT lower(hex(sha256(coalesce(group_concat(r, char(10) ORDER BY r), '')))) " ..
      "FROM (SELECT " .. table.concat(parts, " || ',' || ") .. ' AS r FROM "' .. quoted .. '"' .. where .. ")")
  if digest == nil then return nil, tostring(trouble) end
  local row = assert(digest[1], "a query of aggregates alone returns one row")
  return row:text(1), ""
end

--- Returns the digest of virtual table `name`, computed from the entries in `apart` for its shadow tables among
--- `names`. Shadow tables hold the virtual table's rows, which it partly reads outside any query a process can report
--- (such as fts5 using blob handles).
local function shadows_digest(name: string, names: {string}, apart: {string:string}): string
  local held: mut {string} = {}
  local prefix = name .. "_"
  for _, shadow in ipairs(names) do
    if shadow:sub(1, #prefix) == prefix then
      held[#held + 1] = shadow .. " " .. (apart["table " .. shadow:lower()] or "none")
    end
  end
  return hex_sha256(table.concat(held, "\n"))
end

--- Records in `apart` the row digests of table `name` in a program's database, with columns spelled by `parts`, keyed
--- by the names a process reports for reads ([`carried_digest`]). Returns the digest of what stays with the rest of
--- the program, "" if nothing stays, or nil and an error message if a query fails. `kept` is the SQL condition for
--- the `meta` rows that a key holds.
local function split_table(db: Sqlite.Handle, name: string, with_rowid: boolean, parts: {string}, kept: string,
                           apart: mut {string:string}): string?, string
  local quoted = name:gsub('"', '""')
  local whole, whole_trouble = digest_of(db, parts, quoted, if name == "meta" then (" WHERE " .. kept) else "" end)
  if whole == nil then return nil, whole_trouble end
  apart["table " .. name:lower()] = whole
  if name == "meta" then
    local moving, trouble = db:rows("SELECT key, lower(hex(sha256(value))) FROM meta WHERE " .. meta_keys.moving())
    if moving == nil then return nil, tostring(trouble) end
    for _, row in ipairs(moving) do
      apart["meta " .. row:text(1)] = row:text(2)
    end
    -- Record which moving `meta` rows are present in the rest digest: a program without its stamps computes them, and
    -- a process that finds a stamp absent or only checks whether it is stamped ([`Store.stamped`]) reports no read of
    -- that row.
    local present, present_trouble = digest_of(db, { "quote(key)", "value = ''" }, quoted,
      " WHERE " .. meta_keys.moving())
    if present == nil then return nil, present_trouble end
    local held, held_trouble = digest_of(db, parts, quoted, " WHERE " .. kept .. " AND NOT (" .. meta_keys.moving() .. ")")
    if held == nil then return nil, held_trouble end
    return held .. " " .. present, ""
  end
  local listed = by_name_tables[name]
  if listed == nil then return "", "" end
  local each, trouble = db:rows("SELECT path, lower(hex(sha256(group_concat(r, char(10) ORDER BY r)))) FROM (SELECT path, " ..
      table.concat(parts, " || ',' || ") .. ' AS r FROM "' .. quoted .. '") GROUP BY path')
  if each == nil then return nil, tostring(trouble) end
  for _, row in ipairs(each) do
    local module = row:text(1)
    apart[module] = (apart[module] or "") .. name .. " " .. row:text(2) .. "\n"
  end
  if not listed then return "", "" end
  local columns, columns_trouble = db:rows(
    "SELECT name FROM pragma_table_info(?1) WHERE name IN ('path', 'kind', 'file') ORDER BY cid", { { text = name } })
  if columns == nil then return nil, tostring(columns_trouble) end
  local spelled: mut {string} = if with_rowid then { "quote(rowid)" } else {} end
  for _, column in ipairs(columns) do
    local column_name = column:text(1)
    spelled[#spelled + 1] = 'quote("' .. column_name .. '")'
  end
  local list, list_trouble = digest_of(db, spelled, quoted, "")
  if list == nil then return nil, list_trouble end
  apart["list " .. name] = list
  return "", ""
end

--- Returns the digest of the schema and every row in the SQLite database `database`, except `meta` rows where the
--- condition `kept` (over `key` and `value`) is false. Each table's rows are ordered by their spelled cells
--- ([`spelled_cell`]), so the digest depends on row contents rather than page layout. Virtual tables are left to the
--- shadow tables that hold their rows. Returns nil and an error message if the database cannot be read.
---
--- If `apart` is given, each table's rows are omitted from the digest (its schema line stays) and stored in `apart`
--- by the name a process reports for reads ([`ProgramParts.rows`]), except `meta` rows not named by any list, which
--- stay in the digest.
local function carried_digest(database: string, kept: string, apart?: mut {string:string}): string?, string
  -- TODO: read the database in place, through a VFS over a range of a
  -- file other than the running artifact's, once cosmic.sqlite opens
  -- one (core/vfs.c opens the running artifact's alone): today it is
  -- copied out to a scratch file, as cmd.cosmic.refresh does.
  local scratch, scratch_trouble = Fs.mkdtemp("cosmic-program-")
  if scratch == nil then return nil, tostring(scratch_trouble) end
  local path = scratch .. "/carried.db"
  local answer: string? = nil
  local trouble = ""
  local written, write_trouble = Fs.write(path, database)
  if not written then
    trouble = tostring(write_trouble)
  else
    local db, open_trouble = Sqlite.open(path)
    if db == nil then
      trouble = open_trouble.message
    else
      local lines: mut {string} = {}
      local schema, schema_trouble = db:rows(
        "SELECT type, name, coalesce(sql, '') FROM sqlite_schema ORDER BY type, name")
      if schema == nil then trouble = tostring(schema_trouble) end
      for _, row in ipairs(schema or {}) do
        lines[#lines + 1] = row:text(1) .. " " .. row:text(2) .. " " .. row:text(3)
        if row:text(1) == "table" and row:text(2):sub(1, 7) ~= "sqlite_" and
            row:text(3):upper():sub(1, 20) ~= "CREATE VIRTUAL TABLE" then
          local quoted = row:text(2):gsub('"', '""')
          local columns, columns_trouble = db:rows(
            "SELECT name FROM pragma_table_info(?1) ORDER BY cid", { { text = row:text(2) } })
          if columns == nil then
            trouble = tostring(columns_trouble)
            break
          end
          local parts: mut {string} = {}
          -- Include a rowid table's rowids alongside its cells, because an unordered read (such as ca_roots or
          -- zoneinfo) depends on them. When splitting into parts, a row named by its path is read by that path, and
          -- adding a module shifts the rowid of every row after it; their list holds those ([`split_table`]).
          local with_rowid = row:text(3):upper():find("WITHOUT%s+ROWID") == nil
          local by_path = apart ~= nil and by_name_tables[row:text(2)] ~= nil
          if with_rowid and not by_path then parts[1] = "quote(rowid)" end
          for _, column in ipairs(columns) do
            -- A module's compile key changes with the compiler regardless of its bytecode. A process reads it only in
            -- a query reported as a read of every module, which does not depend on parts.
            local unread = apart ~= nil and row:text(2) == "modules" and column:text(1) == "key"
            local named = '"' .. column:text(1):gsub('"', '""') .. '"'
            if not unread then
              parts[#parts + 1] = spelled_cell(named)
            elseif apart ~= nil then
              -- Store module keys separately under a name no process reports as a read, for the digest of the whole
              -- program ([`program`]).
              local keys, keys_trouble = digest_of(db, { "quote(path)", spelled_cell(named) }, quoted, "")
              if keys == nil then trouble = keys_trouble else apart["keys of modules"] = keys end
            end
          end
          local where = if row:text(2) == "meta" then (" WHERE " .. kept) else "" end
          if apart == nil then
            local digest, digest_trouble = digest_of(db, parts, quoted, where)
            if digest == nil then
              trouble = digest_trouble
              break
            end
            lines[#lines + 1] = "rows " .. row:text(2) .. " " .. digest
          else
            local rest, rest_trouble = split_table(db, row:text(2), with_rowid, parts, kept, apart)
            if rest == nil then
              trouble = rest_trouble
              break
            end
            if rest ~= "" then lines[#lines + 1] = "rows " .. row:text(2) .. " " .. rest end
          end
        end
      end
      if apart ~= nil and schema ~= nil then
        local names: mut {string} = {}
        for _, row in ipairs(schema) do
          if row:text(1) == "table" then names[#names + 1] = row:text(2) end
        end
        for _, row in ipairs(schema) do
          if row:text(3):upper():sub(1, 20) == "CREATE VIRTUAL TABLE" then
            apart["table " .. row:text(2):lower()] = shadows_digest(row:text(2), names, apart)
          end
        end
      end
      local _, _ = db:close()
      if trouble == "" then answer = hex_sha256(table.concat(lines, "\n")) end
    end
  end
  local _, _ = Fs.remove_tree(scratch)
  if answer == nil then return nil, trouble end
  return answer, ""
end

--- Returns the value that `digests` remembers under `name` for the file `st` describes, matched by its `lstat`
--- signature (as `contents` remembers a file's hash), or nil if none matches.
local function recalled(digests: declared_key.Digests, name: string, st: sys.Stat): string?
  local said = signature(st)
  digests.used[name] = true
  -- Check this run's cache first so a file rewritten since an earlier run reuses what this run already read instead
  -- of reading it on every lookup.
  for _, was in ipairs({ digests.this_run[name] or "", digests.hashed[name] or "" }) do
    if was:sub(1, #said + 1) == said .. "\0" then return was:sub(#said + 2) end
  end
  return nil
end

--- Remembers `hash` in `digests` under `name` for the file `st` describes, for later lookup by [`recalled`].
local function remember(digests: declared_key.Digests, name: string, st: sys.Stat, hash: string)
  local kept = signature(st) .. "\0" .. hash
  if file_time.ns(st.mtime, st.mtime_ns) < now_ns() - settle_ns then
    digests.hashed[name] = kept
  else
    -- Too recent to save for a later run, but a freshly rebuilt program is keyed again as each test ends. This run
    -- reuses it when `lstat` matches, because a rebuild publishes a new file rather than rewriting it.
    digests.this_run[name] = kept
  end
end

--- Returns the bytes of the program at `path`, or nil if reading fails. Reads inside [`artifact.copied`] so a test
--- that started this run is not recorded as having read every module of the program if `path` is that program; the
--- bytes are read only to compute a digest for this run's keys.
local function bytes_of(digests: declared_key.Digests, path: string): string?
  local held: string? = nil
  local _ = artifact.copied(function(): boolean
    local read, _ = Fs.read(path)
    held = read
    return read ~= nil
  end)
  digests.read = digests.read + 1
  return held
end

--- Returns the digest that `compute` produces for the regular file described by `st`, whose path follows the first
--- NUL in `name`, and remembers it in `digests` under `name`. Returns "unreadable" if the file cannot be read.
local function remembered(digests: declared_key.Digests, name: string, st: sys.Stat,
                          compute: function(data: string): string): string
  local known = recalled(digests, name, st)
  if known ~= nil then return known end
  local file = assert(name:match("^[^\0]*\0(.*)$"), "a remembered name holds a NUL before its file's path")
  local data = bytes_of(digests, file)
  if data == nil then return "unreadable" end
  local hash = compute(data)
  remember(digests, name, st, hash)
  return hash
end

--- Returns the name under which `digests` remembers the parts of the program at `path`. Its version changes the same
--- way "program-v5" does.
local function parts_name(path: string): string
  return "program-parts-v2\0" .. path
end

--- Returns the program parts ([`declared_key.program_parts`]) for the program whose bytes are `data`. Returns nil and
--- a reason if `data` is not an artifact, its database cannot be read, or a carried name contains a newline.
local function parts_of_data(data: string): declared_key.ProgramParts?, string
  local split, _ = artifact.split(data)
  if split == nil then return nil, "no artifact" end
  local rows: mut {string:string} = {}
  local carried, trouble = carried_digest(split.database, held_meta, rows)
  if carried == nil then return nil, trouble end
  for name, value in pairs(rows) do
    -- Each part is stored on its own line in [`spelled_parts`].
    if name:find("\n", 1, true) ~= nil then
      return nil, "a name of what it carries holds a newline"
    end
    rows[name] = hex_sha256(value)
  end
  return { rest = hex_sha256("parts-v4\n" .. tostring(split.host) .. "\n" ..
      hex_sha256(artifact.keyed_head(split.head)) .. "\n" .. carried), rows = rows }, ""
end

--- Returns `parts` formatted for `digests`, for [`parsed_parts`] to read back: a line for `rest`, then one line for
--- each name with its digest first.
local function spelled_parts(parts: declared_key.ProgramParts): string
  local names: mut {string} = {}
  for name in pairs(parts.rows) do
    names[#names + 1] = name
  end
  table.sort(names)
  local lines: mut {string} = { "parts", parts.rest }
  for _, name in ipairs(names) do
    lines[#lines + 1] = tostring(parts.rows[name]) .. " " .. name
  end
  return table.concat(lines, "\n")
end

--- Parses and returns the parts formatted by [`spelled_parts`], or nil if `spelled` does not hold formatted parts.
local function parsed_parts(spelled: string): declared_key.ProgramParts?
  local rest, listed = spelled:match("^parts\n(%x+)(.*)$")
  if rest == nil or listed == nil then return nil end
  local rows: mut {string:string} = {}
  for digest, name in listed:gmatch("\n(%x+) ([^\n]*)") do
    rows[name] = digest
  end
  return { rest = rest, rows = rows }
end

--- Returns the parts of the program at `path` (described by `st`), formatted by [`spelled_parts`], or nil if the file
--- cannot be read. If the file has no parts, returns "whole " followed by the digest it is keyed by and, on the next
--- line, the reason (not an artifact, unreadable database, or a carried name with a newline). Parts are remembered
--- across runs, so a run after an edit to a test that does not change the program does not digest it again.
local function spelled_program(digests: declared_key.Digests, path: string, st: sys.Stat): string?
  local name = parts_name(path)
  local known = recalled(digests, name, st)
  if known ~= nil then return known end
  local data = bytes_of(digests, path)
  if data == nil then return nil end
  -- TODO: remember this beyond one tree's build.db, keyed by the program's bytes, in the shared verdicts,
  -- for a run no seed reaches ([`launcher_seed`]): the first run of a fresh
  -- checkout, or a nested run whose parent keyed no program.
  local parts, trouble = parts_of_data(data)
  local spelled: string
  if parts ~= nil then
    spelled = spelled_parts(parts)
  else
    -- Key a core that carries debug information (such as the checked core) by its image (internal.build.core_image).
    -- Key an artifact whose database cannot be read by its bytes alone, like any other file, not by the error
    -- message, which may name a scratch path no other run shares.
    local split, _ = artifact.split(data)
    local image = if split == nil then core_image.digest(data) else nil end
    spelled = "whole " .. hex_sha256(if image ~= nil then ("image\n" .. image) else ("file\n" .. data) end) ..
      "\n" .. trouble
  end
  remember(digests, name, st, spelled)
  return spelled
end

--- Returns the parts of the program at `path`, described by `st` ([`declared_key.program_parts`]). Returns nil and a
--- reason if the file cannot be read or has no parts.
local function remembered_parts(digests: declared_key.Digests, path: string,
                                st: sys.Stat): declared_key.ProgramParts?, string
  local spelled = spelled_program(digests, path, st)
  if spelled == nil then return nil, "unreadable" end
  local parts = parsed_parts(spelled)
  if parts == nil then return nil, (spelled:gsub("^whole %x+\n", "")) end
  return parts, ""
end

--- Returns the execution identity of the regular file at `path` (described by `st`) for use in a key, remembered in
--- `digests` under its own name like a file hash. If the file is an artifact ([`artifact.split`]), this is the digest
--- of everything before its database (the launcher, the cores and their manifest, with each core that carries debug
--- information keyed by its image via [`artifact.keyed_head`]), whether it is a host program, and the rows it carries
--- ([`carried_digest`]). That is all a run of the artifact can depend on, as stored in its parts
--- ([`spelled_program`]). Otherwise, this is the digest of the file's contents, or of its image
--- (internal.build.core_image) if it is a core that carries debug information (such as an extracted checked core).
---
--- As a result, a program rebuilt from a tree whose edit changed nothing it carries gets the same key, even though
--- the rows [`held_meta`] leaves out changed every byte of its database's meta. A tool does not carry `projected`,
--- which changes when a test is edited ([`internal.build.writer`]'s `carried`), so a boot after a test edit writes
--- the same bytes. `boot_hash` changes with any other file in the tree, carried or not. [`internal.build.meta_keys`]
--- explains what reads those rows and why none can affect a verdict.
---
--- Every sandboxed worker runs this same core. A worker whose module declares neither `store` nor `tool` runs it on a
--- sealed database of its closure (internal.build.test_key's `sealed_for`), which holds none of these rows. A worker
--- that declares `store` or `tool` can reach the program's database, which its key captures by the projection's
--- contents or by this identity, except these rows.
-- The names "program-v5", "launcher-v2" and "projection-v3" version the formulas below. Give a changed formula a new
-- name so values remembered under the old one are not read.
local function program(digests: declared_key.Digests, path: string, st: sys.Stat): string
  local name = "program-v5\0" .. path
  local seeded = digests.seeded_program
  local said = signature(st)
  -- A run that keys the program and runs no test of it keeps its parts for the run that does.
  digests.used[parts_name(path)] = true
  if seeded ~= nil and seeded:sub(1, #said + 1) == said .. "\0" then
    digests.this_run[name] = seeded
    digests.used[name] = true
    return seeded:sub(#said + 2)
  end
  local known = recalled(digests, name, st)
  if known ~= nil then return known end
  -- Derive the whole digest from its parts so a run that needs both digests the database once.
  local spelled = spelled_program(digests, path, st)
  if spelled == nil then return "unreadable" end
  local whole = spelled:match("^whole (%x+)\n") or hex_sha256(spelled)
  remember(digests, name, st, whole)
  return whole
end

--- Returns the execution identity of the program at `path` (described by `st`), as [`program`] keys it, except its
--- modules' own rows ([`declared_key.program_parts`]). A key that includes only the modules a test's runs read uses
--- this identity. A file that is not an artifact, or whose database cannot be read, is keyed by [`program`].
local function program_rest(digests: declared_key.Digests, path: string, st: sys.Stat): string
  local parts, _ = remembered_parts(digests, path, st)
  return if parts ~= nil then parts.rest else program(digests, path, st) end
end

--- Returns the runtime identity ([`Spec.runtime`]) of the running core for a key, given its hex byte digest
--- `host_image` (from [`Store.meta`]), the binary's own identity `raw` (`Store.meta("runtime")`), and its runtime
--- basis `basis`. Returns `raw` if the core is keyed by its whole bytes (as every release core is); otherwise returns
--- an identity derived from its image ([`core_image.runtime`]), as for the checked core, which carries DWARF. The
--- result is remembered in `digests` by `host_image`, so a later run on the same core does not read its bytes again.
function declared_key.runtime_identity(digests: declared_key.Digests, raw: string,
                                       host_image: string, basis: string): string
  local name = "runtime-image\0" .. host_image
  digests.used[name] = true
  local said, image = "", ""
  local was_known = false
  local was = digests.hashed[name]
  if was ~= nil then
    local was_said, was_image = was:match("^([^\0]*)\0(%x+)$")
    if was_said ~= nil and was_image ~= nil then
      said, image, was_known = was_said, was_image, true
    end
  end
  if not was_known then
    local core, _ = artifact.trusted_core()
    if core == nil or hex(core.digest) ~= host_image then return raw end
    local digest = core_image.digest(core.bytes)
    if digest == nil then
      said, image = "whole", host_image
    else
      said, image = string.format("image %d %d", core.target_id, core.configuration_id),
        hex(digest)
    end
    digests.hashed[name] = said .. "\0" .. image
  end
  local target, configuration = said:match("^image (%d+) (%d+)$")
  if target == nil or configuration == nil then return raw end
  return core_image.runtime(image, math.tointeger(tonumber(target)) or 0,
    math.tointeger(tonumber(configuration)) or 0, basis)
end

--- Returns a digest of the part of the artifact at `path` that runs every test in a run it starts, whether the test
--- runs the program or not: everything before its database (the launcher that selects and checks a core, the cores
--- and their manifest, with a core carrying debug information keyed by its image via [`artifact.keyed_head`]) and
--- whether it is a host program. Returns the digest of the file's contents if `path` is not an artifact, or "missing"
--- if `path` is not a regular file. Remembered in `digests` as `program` is. The runtime identity ([`Spec.runtime`])
--- holds the core a run selects, not what selected it, so a key for a run started by an artifact holds this too
--- ([`Spec.launcher`]).
function declared_key.launcher_identity(digests: declared_key.Digests, path: string): string
  local st, _ = sys.stat(path)
  if st == nil or st.kind ~= "file" then return "missing" end
  local seeded = digests.seeded
  local said = signature(st)
  if seeded ~= nil and seeded:sub(1, #said + 1) == said .. "\0" then
    digests.this_run["launcher-v2\0" .. path] = seeded
    digests.used["launcher-v2\0" .. path] = true
    return seeded:sub(#said + 2)
  end
  return remembered(digests, "launcher-v2\0" .. path, st, function(data: string): string
    local split, _ = artifact.split(data)
    if split == nil then return hex_sha256("file\n" .. data) end
    return hex_sha256("head\n" .. tostring(split.host) .. "\n" ..
        artifact.keyed_head(split.head))
  end)
end

--- Returns a one-line seed for [`seed_launcher`] so a `cosmic test` started by a worker can reuse this run's launcher
--- identity for `path` ([`launcher_identity`]) and program identity for `program_path` (the program a key holds,
--- [`program_identity`]'s first path; defaults to `path`). The line contains the file's `lstat` signature when this
--- run keyed it, the launcher identity, and the program identity ([`program`]) if this run also keyed it under that
--- same `lstat` signature. Returns nil if this run has not keyed the launcher.
---
--- Without a seed, a nested run keys the same program in its own tree, reading and hashing 30 MB again (~9 s of a
--- whole run's CPU, 2026-12) and digesting its carried database again (~0.25 s per run whose tests run it). The seed
--- omits the path because a sandboxed worker reaches the program at its own path.
function declared_key.launcher_seed(digests: declared_key.Digests, path: string,
                                    program_path?: string): string?
  -- Returns the `lstat` signature and digest that this run keyed `name` as on one line, or nil if unknown.
  local function known(name: string): string?
    local was = digests.this_run[name] or digests.hashed[name]
    if was == nil then return nil end
    local said, identity = was:match("^([^\0]*)\0(%x+)$")
    if said == nil or identity == nil then return nil end
    return said .. " " .. identity
  end
  local launcher = known("launcher-v2\0" .. path)
  if launcher == nil then return nil end
  local program_known = known("program-v5\0" .. (program_path or path))
  local said = launcher:match("^(.*) %x+$")
  if program_known ~= nil and said ~= nil and program_known:sub(1, #said + 1) == said .. " " then
    return launcher .. program_known:sub(#said + 1)
  end
  return launcher
end

--- Records `seed` from a parent run ([`launcher_seed`]) in `digests` for this run only. Any path whose `lstat`
--- signature matches (size, times, inode and device, meaning the same file) uses that launcher identity, as if
--- remembered from an earlier run, and that program identity if `seed` includes one. A seed of any other shape is
--- ignored.
function declared_key.seed_launcher(digests: declared_key.Digests, seed: string)
  local said_shape <const> = "(%d+ %d+ %d+ %d+ %d+)"
  local digest_shape <const> = "(" .. ("%x"):rep(64) .. ")"
  local said, identity = seed:match("^" .. said_shape .. " " .. digest_shape .. "$")
  local program_identity: string? = nil
  if said == nil then
    said, identity, program_identity = seed:match("^" .. said_shape .. " " .. digest_shape .. " " ..
        digest_shape .. "$")
  end
  if said == nil or identity == nil then return end
  digests.seeded = said .. "\0" .. identity
  digests.seeded_program = nil
  if program_identity ~= nil then digests.seeded_program = said .. "\0" .. program_identity end
end

--- Returns the kind and key description of the entry at `path`: "missing", "file" and its contents' hash ("file+x"
--- when anyone may run it), "link" and its unfollowed target, "dir", or "other". When `follow` is true, describes
--- what a link at `path` itself leads to, as a bind of it does. Keys a file as a `program` when `programs` is true.
local function entry(digests: declared_key.Digests, path: string, follow: boolean,
                     programs?: boolean, rest?: boolean): string, string
  local st, _ = (if follow then sys.stat else sys.lstat end)(path)
  if st == nil then return "missing", "missing" end
  if st.kind == "file" then
    local runnable = (st.mode & 73) ~= 0 -- 0o111
    return "file", (if runnable then "file+x " else "file " end) ..
      (if programs == true and rest == true then ("program rest " .. program_rest(digests, path, st))
        elseif programs == true then ("program " .. program(digests, path, st)) else contents(digests, path, st) end)
  elseif st.kind == "link" then
    local target, _ = sys.readlink(path)
    return "link", "link " .. (target or "unreadable")
  elseif st.kind == "dir" then
    return "dir", "dir"
  end
  return "other", "other"
end

--- Returns `compute()`, caching the result in `digests.snapshot` under `tag` while a snapshot is active.
local function once(digests: declared_key.Digests, tag: string,
                    compute: function(): string): string
  local snapshot = digests.snapshot
  if snapshot == nil then return compute() end
  local answer = snapshot[tag]
  if answer == nil then
    answer = compute()
    snapshot[tag] = answer
  end
  return answer
end

--- Returns a reason if the link at `path` (in `directory`) leads where a key does not follow it: outside the tree,
--- where a sandbox finds the target if that path was given too (including the system's own paths). Returns nil if the
--- link leads within the tree, where it is keyed by its target (what is there is keyed if given, and is nothing if
--- not). Judged by where the link resolves, or by its target as written if it does not resolve. If `bounds` is given,
--- it stands for the tree: the host path a variable names and where it resolves, all of which a sandbox gives and a
--- key holds.
local function leads_out(digests: declared_key.Digests, path: string,
                         directory: string, bounds?: {string}): string?
  local within = bounds or { digests.root, digests.real_root, digests.output, digests.real_output }
  local what = (if bounds ~= nil then within[1] else nil end) or "the tree"
  local function inside(candidate: string): boolean
    for _, bound in ipairs(within) do
      if Fs.within(candidate, bound) then return true end
    end
    return false
  end
  local real, _ = sys.realpath(path)
  if real ~= nil then
    if inside(real) then return nil end
    return path .. " leads out of " .. what .. ", to " .. real
  end
  local target, _ = sys.readlink(path)
  if target == nil then return nil end
  local lexical = test_inputs.plain(if target:sub(1, 1) == "/" then target else
    directory .. "/" .. target end)
  if inside(lexical) then return nil end
  return path .. " leads out of " .. what .. ", to " .. target
end

--- Returns what `path` holds, following it if it is a link as a sandbox binds it. For a non-directory, this is
--- `entry`'s result. For a directory, it is "dir" and the digest of every entry beneath it in name order, without
--- following links. Each entry is keyed by its name beneath `path`, its kind and what it holds, with each file keyed
--- as a `program` if `programs` is true. Each link is checked against `bounds` ([`leads_out`]), or the tree if
--- `bounds` is nil.
local function tree(digests: declared_key.Digests, path: string, programs?: boolean,
                    bounds?: {string}, rest?: boolean): string
  local tag = (if programs == true and rest == true then "q\0" elseif programs == true then "p\0"
    elseif bounds ~= nil then "v\0" else "t\0" end) .. path
  return once(digests, tag, function(): string
    local kind, answer = entry(digests, path, true, programs, rest)
    if kind ~= "dir" then return answer end
    local lines: mut {string} = {}
    -- The reason for the first link that leads out of `bounds`, if any.
    local refused: mut {string} = {}
    local function walk(directory: string, prefix: string, depth: integer)
      local listed, trouble = sys.readdir(directory)
      if listed == nil then
        lines[#lines + 1] = prefix .. "\0unlisted " .. trouble
        return
      end
      local names: mut {string} = {}
      for name in pairs(listed) do
        names[#names + 1] = name
      end
      table.sort(names)
      for _, name in ipairs(names) do
        local here = directory .. "/" .. name
        local named = if prefix == "" then name else prefix .. "/" .. name end
        local what, said = entry(digests, here, false, programs, rest)
        lines[#lines + 1] = named .. "\0" .. said
        if what == "link" and refused[1] == nil then
          local leads = leads_out(digests, here, directory, bounds)
          if leads ~= nil then refused[1] = leads end
        end
        if said == "dir" then
          -- Entries past the depth limit are keyed as unseen.
          if depth >= 128 then
            lines[#lines + 1] = named .. "\0too deep"
          else
            walk(here, named, depth + 1)
          end
        end
      end
    end
    walk(path, "", 0)
    if refused[1] ~= nil then return "refused " .. refused[1] end
    return "dir " .. hex_sha256(table.concat(lines, "\n"))
  end)
end

--- Returns the key for `path` (o/cosmic.db as given to a `store` worker): the digest of its rows, except the `meta`
--- rows that [`held_meta`] omits, just like a program. This lets the same tree key the same when written at another
--- path, or rewritten after an edit that changed no row except its signatures and `boot_hash` (a C file, a pin, or a
--- file the writer does not project). A store test is keyed by rows rather than bytes, so two projections with the
--- same rows on different pages key the same. This is sound because a worker reads the file through SQLite, which
--- reads rows, and the digest includes each row's rowid, type and bytes in order. A file that is not a database is
--- keyed by its bytes, like any other file. The result is cached in `digests` under its own name.
local function projection(digests: declared_key.Digests, path: string): string
  local st, _ = sys.stat(path)
  if st == nil or st.kind ~= "file" then return tree(digests, path) end
  local runnable = (st.mode & 73) ~= 0 -- 0o111
  return (if runnable then "file+x " else "file " end) ..
    remembered(digests, "projection-v3\0" .. path, st, function(data: string): string
      local carried, _ = carried_digest(data, held_meta)
      return if carried ~= nil then ("rows\n" .. carried) else hex_sha256(data) end
    end)
end

--- Returns the key for `path`, a path outside the tree: a file is keyed by its contents, and anything else by its
--- kind. A declared host path is a file or /proc ([`cosmic.test`]'s `host`), which every worker gets and which cannot
--- be keyed by its contents. Directories are refused before any key is made ([`test_inputs.resolve`]). The system's
--- own directories, given to a module that declares `system`, are keyed by the package database and the system the
--- host reports ([`system_identity`]).
local function host(digests: declared_key.Digests, path: string): string
  return once(digests, "h\0" .. path, function(): string
    local _, answer = entry(digests, path, true)
    return answer
  end)
end

--- Returns `relative` (a declared tree path) normalized by [`test_inputs.plain`], and its path under the tree.
--- Returns "" as the second value if `relative` names no place in the tree, which a sandbox does not give either.
local function of_tree(digests: declared_key.Digests, relative: string): string, string
  local plain = test_inputs.plain(relative)
  if plain == "." then return plain, digests.root end
  if plain:sub(1, 1) == "/" or plain == ".." or plain:sub(1, 3) == "../" then return plain, "" end
  -- `o` in a declaration names the build directory, wherever it is. What the sandbox gives there is digested at its
  -- host path.
  if plain == "o" then return plain, digests.output end
  if plain:sub(1, 2) == "o/" then
    return plain, digests.output .. plain:sub(2)
  end
  return plain, digests.root .. "/" .. plain
end

--- Digests the inputs of a key.
local record Inputs
end

--- Returns the key for the test described by `spec` from the current state in `digests`. Returns nil and an error
--- message if a declared directory contains a link out of the tree ([`leads_out`]).
function declared_key.compute(digests: declared_key.Digests,
                              spec: declared_key.Spec): string?, string
  local started = monotonic_ns()
  -- Everything except the test name belongs to the module and is the same for each of its tests, so it is digested
  -- once while a snapshot holds. The digest is also cached per host (named by `spec`) and per program: a key with the
  -- program's modules omitted ([`program_parts`]) has different inputs.
  local inputs = once(digests, "m\0" .. spec.group .. "\0" .. spec.host .. "\0" .. tostring(spec.cpu) .. "\0" ..
      tostring(spec.program), function(): string
        return Inputs.inputs_of(digests, spec)
      end)
  digests.spent_ns = digests.spent_ns + (monotonic_ns() - started)
  if inputs:sub(1, 8) == "refused " then return nil, inputs:sub(9) end
  return hex_sha256(version .. "\n" .. key_part("i", spec.id, "") .. "\n" ..
      inputs), ""
end

--- Returns `value` as a key stores it. Each `:`-separated part that is a path in the tree or its build directory (as
--- in PATH) is replaced by its relative name (`tree_name`). What lives there is keyed by its contents, so its
--- location is no more an input than the tree's location.
local function held_value(value: string, digests: declared_key.Digests): string
  local parts: mut {string} = {}
  for part in (value .. ":"):gmatch("([^:]*):") do
    parts[#parts + 1] = tree_name(part, digests.root, digests.output)
  end
  return table.concat(parts, ":")
end

--- Environment variables that name a cache, pinned for workers ([`internal.build.test_inputs`]'s `pinned_env`). Cache
--- contents are content-addressed ([`internal.build.caches`]), so the path itself is not an input. An absolute path
--- is stored as a sentinel no value can spell (`absolute_cache`). Anything else (empty or relative), which the
--- launcher refuses, is stored by its value.
local cache_places <const>: {string:boolean} = { COSMIC_PORTABLE_CACHE = true }

--- Sentinel that [`environment_value`] uses for an absolute cache path. It starts with a NUL byte, like a tree name
--- ([`internal.build.key_parts`]'s `tree_marker`), so no real variable value can match it.
local absolute_cache <const> = "\0absolute cache path"

--- Returns how the key represents `value` for the environment variable `name`: an absolute path for a cache variable
--- ([`cache_places`]) becomes `absolute_cache`, and any other value is normalized by [`held_value`].
local function environment_value(name: string, value: string, digests: declared_key.Digests): string
  if cache_places[name] == true and value:sub(1, 1) == "/" then return absolute_cache end
  return held_value(value, digests)
end

--- Returns the lines that describe what `spec`'s test receives (except its name), whose digest `compute` uses as the
--- key. Each line is a `key_part` that frames its fields so no two specs produce the same preimage. Returns nil and
--- an error message if a declared directory contains a link out of the tree ([`leads_out`]).
--- internal/build/declared_key_fuzz_test.tl checks that distinct specs produce distinct preimages, and
--- internal/build/declared_key_test.tl checks that every field of [`Spec`] changes the key returned by `compute`.
function declared_key.preimage(digests: declared_key.Digests,
                               spec: declared_key.Spec): string?, string
  local part = key_part
  local effective = spec.effective
  local lines: mut {string} = {
    part("m", spec.module_key, ""),
    part("runtime", spec.runtime, ""),
    part("compiler", spec.compiler, ""),
    part("epoch", spec.epoch, ""),
    part("timeout", tostring(spec.timeout_ns), ""),
    part("host", spec.host, ""),
    part("library", spec.library, ""),
    part("declaration", spec.declaration, ""),
  }
  local cpu = spec.cpu
  if cpu ~= nil then lines[#lines + 1] = part("cpu", cpu, "") end
  local checks = spec.checks
  if checks ~= nil then lines[#lines + 1] = part("checks", checks, "") end
  local answers = spec.requires or {}
  local required: mut {string} = {}
  for name in pairs(answers) do
    required[#required + 1] = name
  end
  table.sort(required)
  for _, name in ipairs(required) do
    -- `required` lists the keys of `answers`, which nothing changes here.
    local answer = assert(answers[name], "a name listed from the keys of answers has an answer")
    lines[#lines + 1] = part("requires", name, answer)
  end
  if effective.noexec == true then
    lines[#lines + 1] = part("noexec", if effective.noexec_ready == true then "granted" else "unavailable" end, "")
  end
  local launcher = spec.launcher
  if launcher ~= nil then lines[#lines + 1] = part("launcher", launcher, "") end
  local spec_tree = spec.tree
  if spec_tree ~= nil then lines[#lines + 1] = part("tree", spec_tree, "") end
  local files: mut {string} = {}
  for file in pairs(effective.files) do
    files[#files + 1] = file
  end
  table.sort(files)
  for _, file in ipairs(files) do
    local plain, path = of_tree(digests, file)
    local answer = if path ~= "" then once(digests, "f\0" .. path, function(): string
      local _, said = entry(digests, path, true)
      return said
    end) else "outside" end
    lines[#lines + 1] = part("f", plain, answer)
  end
  local reads: mut {string} = {}
  for _, read in ipairs(effective.reads) do
    reads[#reads + 1] = read
  end
  if effective.tool or spec.runs_tool == true then
    -- Key o/bin as the sandbox provides it, with each program keyed by what it runs as rather than its bytes
    -- (`program`), so a rebuild that changes only what whole-tree edits change leaves it unchanged.
    local _, bin = of_tree(digests, "o/bin")
    local answer = tree(digests, bin, true, nil, spec.program_rest)
    if answer:sub(1, 8) == "refused " then return nil, answer:sub(9) end
    lines[#lines + 1] = part("tool", "o/bin", answer)
    -- And what actually runs, which need not be the tree's tool.
    lines[#lines + 1] = part("program", spec.program or "", "")
  end
  -- The store given to the worker at o/cosmic.db. If the module declares `store`, this is the whole projection keyed
  -- by its contents. Otherwise it is the closure store keyed by its address, which determines all its bytes and does
  -- not change when a module outside the closure is edited, added or removed ([`internal.build.closure_store`]'s
  -- `address`). The names of tree modules that the worker refuses to `require` are not part of it, because such a
  -- name only turns a `require` into a refusal, never into a load.
  local closure_store = spec.closure_store
  if effective.store then
    reads[#reads + 1] = "o/cosmic.db"
  elseif closure_store ~= nil then
    lines[#lines + 1] = part("store", closure_store, "")
  end
  table.sort(reads)
  local seen: mut {string:boolean} = {}
  for _, read in ipairs(reads) do
    local plain, path = of_tree(digests, read)
    local projection_file = spec.projection_file
    if plain == "o/cosmic.db" and projection_file ~= nil and projection_file ~= "cosmic.db" then
      path = digests.output .. "/" .. projection_file
    end
    if seen[plain] ~= true then
      seen[plain] = true
      local answer = if path == "" then "outside" elseif plain == "o/cosmic.db" then projection(digests, path) else
        tree(digests, path) end
      if answer:sub(1, 8) == "refused " then return nil, answer:sub(9) end
      lines[#lines + 1] = part("r", plain, answer)
    end
  end
  local hosts: mut {string} = {}
  for _, path in ipairs(effective.host) do
    hosts[#hosts + 1] = test_inputs.plain(path)
  end
  table.sort(hosts)
  -- What the host has installed, for a module given the system's paths:
  -- the package database stands for what they hold.
  local installed = effective.system
  for _, path in ipairs(hosts) do
    if seen[path] ~= true then
      seen[path] = true
      lines[#lines + 1] = part("h", path, host(digests, path))
    end
  end
  if installed == true then lines[#lines + 1] = part("system", spec.system or "", "") end
  -- Each file above the project by its relative path and contents, never
  -- by where the project is.
  local parents: mut {string} = {}
  for _, relative in ipairs(effective.parent or {}) do
    parents[#parents + 1] = relative
  end
  table.sort(parents)
  if #parents > 0 then
    local above = test_inputs.parent_directory(digests.root)
    for _, relative in ipairs(parents) do
      lines[#lines + 1] = part("up", relative, host(digests, above .. "/" .. relative))
    end
  end
  local names: mut {string} = {}
  for name in pairs(spec.environment) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    -- `names` lists the keys of `spec.environment`, which nothing changes here.
    local value = assert(spec.environment[name], "a name listed from the keys of the environment has a value")
    lines[#lines + 1] = part("e", name, environment_value(name, value, digests))
  end
  return table.concat(lines, "\n"), ""
end

--- Returns the digest of what `spec`'s test receives (except its name), or "refused " followed by the error message
--- if the preimage cannot be built.
function Inputs.inputs_of(digests: declared_key.Digests, spec: declared_key.Spec): string
  local preimage, why = declared_key.preimage(digests, spec)
  if preimage == nil then return "refused " .. why end
  return hex_sha256(preimage)
end

--- Processor features that a core running on `machine` dispatches on. A key keeps only these from
--- [`sys.cpu_features`] ([`host_cpu`]). An audit of the vendored C and disassembled cores found them, and
--- internal/build/dispatched_features_test.tl keeps the dispatch sites in sync with this table:
---
--- - AWS-LC's cpucap/: on x86_64 `adx`, `aes`, `avx`, `avx2`, `avx512*`, `bmi1`, `bmi2`, `movbe`, `pclmulqdq`,
---   `sha_ni`, `vaes` and `vpclmulqdq`. On aarch64 `aes`, `pmull`, `sha1`, `sha2`, `sha3` and `sha512` (it also
---   reports Neoverse and Apple models, which no code reads).
--- - Wuffs' checksums and image decoders: `avx2` and `pclmulqdq`.
--- - The core's int8 dot product in core/vector.c: uses VNNI when the CPU has it (`avx512f`, `avx512vl`,
---   `avx512_vnni`, `avx_vnni`).
--- - simdutf's base64 kernels: Haswell uses `avx2`, `bmi1` and `bmi2`; Ice Lake adds `avx512bw`, `avx512cd`,
---   `avx512vl`, `avx512_vbmi2` and `avx512_vpopcntdq`.
---
--- AWS-LC and core/vector.c both keep an AVX or AVX-512 bit only when the system saves that state: `osxsave` (cpuid's
--- OSXSAVE), `xcr0_ymm` and `xcr0_zmm` (XCR0's AVX and AVX-512 state) name what they test. AWS-LC also selects some
--- code only on an Intel processor (`genuine_intel`, cpuid's vendor) and by cpuid's XSAVE bit (`xsave`), which turns
--- ADX off and picks ChaCha20's Silvermont path.
---
--- No Linux core links a libm that dispatches: every core, including the checked core, is static musl, and the libm
--- that zig and musl carry does not dispatch by processor. A glibc host's libm would select variants of pow, asin,
--- acos and atan2 by `fma`, `avx2` and `fma4`, and no verdict from such a core could stand for another because every
--- key includes the core's digest (`runtime`).
---
--- Nothing else in the core or its build dispatches, so processor model and microcode are not keyed either. Keeping
--- the full list would split GitHub's hosted runners in one leg on unread flags (the other avx512* bits, hypervisor
--- bits, md_clear). If a vendored library starts dispatching on another feature, add it here and to
--- [`sys.cpu_features`] (core/syscalls.c). A machine not listed here has not been audited and keys its full list.
local dispatched: {string:{string:boolean}} = {
  x86_64 = { adx = true, aes = true, avx = true, avx2 = true, avx512_vbmi2 = true,
    avx512_vnni = true, avx512_vpopcntdq = true, avx512bw = true, avx512cd = true, avx512dq = true,
    avx512f = true, avx512ifma = true, avx512vl = true, avx_vnni = true, bmi1 = true, bmi2 = true, movbe = true,
    genuine_intel = true, osxsave = true, pclmulqdq = true, sha_ni = true, ssse3 = true, sse4_1 = true, vaes = true,
    vpclmulqdq = true, xcr0_ymm = true, xcr0_zmm = true, xsave = true },
  aarch64 = { asimd = true, aes = true, pmull = true, sha1 = true, sha2 = true,
    sha3 = true, sha512 = true },
}

--- Returns the features a core on `machine` dispatches on (`dispatched`) in byte order, or nil if `machine` has not
--- been audited (in which case the key includes every feature).
function declared_key.dispatched(machine: string): {string}?
  local kept = dispatched[machine]
  if kept == nil then return nil end
  local sorted: mut {string} = {}
  for flag in pairs(kept) do
    sorted[#sorted + 1] = flag
  end
  table.sort(sorted)
  return sorted
end

--- Returns the audited machines ([`dispatched`]) in byte order.
function declared_key.audited(): {string}
  local sorted: mut {string} = {}
  for name in pairs(dispatched) do
    sorted[#sorted + 1] = name
  end
  table.sort(sorted)
  return sorted
end

--- Returns the unique processor features from `listed` (defaulting to [`sys.cpu_features`]) in byte order, excluding
--- features that a core on `machine` (defaulting to this host) does not dispatch on (`dispatched`).
local function features(listed?: {string}, machine?: string): {string}
  local seen: mut {string:boolean} = {}
  for _, flag in ipairs(listed or sys.cpu_features()) do
    seen[flag] = true
  end
  if machine == nil then
    local names, _ = sys.uname()
    machine = if names ~= nil then names.machine else nil end
  end
  local kept = if machine ~= nil then dispatched[machine] else nil end
  local sorted: mut {string} = {}
  for flag in pairs(seen) do
    if kept == nil or kept[flag] == true then sorted[#sorted + 1] = flag end
  end
  table.sort(sorted)
  return sorted
end

--- The files that say which packages this host has installed: dpkg's,
--- apk's and rpm's databases, where each keeps them.
local package_databases: {string} = {
  "/var/lib/dpkg/status", "/lib/apk/db/installed", "/var/lib/rpm/rpmdb.sqlite",
  "/usr/lib/sysimage/rpm/rpmdb.sqlite", "/var/lib/rpm/Packages",
}

--- Files that [`host_identity`] and [`system_identity`] read for the system the host reports and its kernel release
--- and version ([`HostSources`]' `system`). No key reads the version, which is only logged by CI.
local default_system: {string} = { "/etc/os-release", "/proc/sys/kernel/osrelease",
  "/proc/sys/kernel/version" }

--- The same on macOS, where there is no /proc or /etc/os-release: the system volume's SystemVersion.plist for both
--- the system it reports and its kernel, an empty third entry, and the OS cryptex's SystemVersion.plist fourth. The
--- volume's ProductBuildVersion identifies the whole sealed system volume (including the kernel, /System, /usr/bin
--- and /bin), which System Integrity Protection keeps as built, so it covers everything there a worker can read. A
--- Rapid Security Response updates the cryptex rather than the sealed volume and records itself only in the cryptex's
--- plist (ProductVersionExtra). [`kernel_text`] includes that beside the volume's, as internal/ci/host_id.tl does.
local darwin_system: {string} = { "/System/Library/CoreServices/SystemVersion.plist",
  "/System/Library/CoreServices/SystemVersion.plist", "",
  "/System/Cryptexes/OS/System/Library/CoreServices/SystemVersion.plist" }

--- Returns the paths ([`HostSources`]' `system`) where [`host_identity`], [`system_identity`] and [`host_kernel`]
--- read the system the host reports and its kernel release (and version, which no key reads). `sysname` is the kernel
--- name from `uname`. Returns `darwin_system` for "Darwin", and /etc/os-release and /proc paths elsewhere.
function declared_key.system_sources(sysname: string): {string}
  local chosen = if sysname == "Darwin" then darwin_system else default_system end
  local out: mut {string} = {}
  for _, path in ipairs(chosen) do
    out[#out + 1] = path
  end
  return out
end

--- Returns `from`'s `system` paths. If `from` does not set `system`, returns [`system_sources`] for `from`'s
--- `sysname`, or for this host's kernel if `sysname` is nil.
local function system_of(from: declared_key.HostSources): {string}
  local system = from.system
  if system ~= nil then return system end
  local sysname = from.sysname
  if sysname == nil then
    local names, _ = sys.uname()
    return declared_key.system_sources(if names ~= nil then names.sysname else "" end)
  end
  return declared_key.system_sources(sysname)
end

--- The environment variable where a host records host details beyond what [`host_identity`] reads. CI's Linux legs
--- record how their container is started here (the seccomp profile and options, and the container engine's version);
--- no file inside the container reports those settings, and they decide what a sandbox may do. The container's image
--- belongs in `system_variable`.
local host_variable <const> = "COSMIC_HOST_ID"

--- The environment variable where a host records installed software beyond what [`system_identity`] finds in its
--- files. On macOS, which has no package database, this covers what the sealed system volume does not hold: Xcode and
--- its command line tools (which /usr/bin's git, make and cc are shims for), /opt/homebrew and /usr/local. CI's macOS
--- leg sets this variable to its runner image, and CI's Linux legs set it to their container image. Only
--- [`system_identity`] reads it, so only a module given the system's paths is keyed by it. Those paths are not
--- walked, so a Linux runner outside a container may set it as the macOS leg does ("$ImageOS $ImageVersion") for its
--- verdicts to move with its image.
local system_variable <const> = "COSMIC_SYSTEM_ID"

--- Returns the kernel text that a key holds ([`host_kernel`]), read from `from`'s `system` (its second path, the
--- release) or from `uname`. On Linux, returns only the release series (`7.0` of `7.0.0-1017-azure`), or the whole
--- release if it has no series. On macOS, returns the system volume's SystemVersion.plist whole, followed by the OS
--- cryptex's (`system`'s fourth path) if present, which a Rapid Security Response changes. A missing file is read as
--- empty. If `from` sets neither `system` nor `sysname` on Linux, this host's release comes from `uname` in the same
--- form as the file, so a sandboxed process whose /proc has no /proc/sys still identifies its kernel.
---
--- The kernel's build and version are left out: hosted runners of one CI leg run builds of one series from more than
--- one cloud. Every key holds the other kernel traits a test can observe (Landlock's ABI, whether a sandbox gets its
--- own /proc) in [`host_identity`], and a module declares the rest that [`internal.build.host_requires`] names (a
--- user namespace, nesting). A key does not distinguish anything not covered there, such as a flavor's config or a
--- backport within the series.
local function kernel_text(from: declared_key.HostSources): string
  local names, _ = sys.uname()
  local sysname = from.sysname
  if sysname == nil then
    sysname = if names ~= nil then names.sysname else "" end
  end
  local release = ""
  if from.system == nil and from.sysname == nil and sysname == "Linux" then
    -- Use `uname` for this Linux host's release (the text in /proc/sys/kernel/osrelease without its trailing
    -- newline): a sandbox's own /proc has no /proc/sys, and reading the file there would find no kernel.
    release = if names ~= nil then names.release .. "\n" else "" end
  else
    local path = system_of(from)[2] or ""
    -- Treat an empty path ("") as empty, not as the working directory "" would open.
    if path ~= "" then
      local read, _ = Fs.read(path)
      release = read or ""
    end
  end
  if sysname == "Darwin" then
    local cryptex_path = system_of(from)[4] or ""
    local cryptex = ""
    if cryptex_path ~= "" then
      local read, _ = Fs.read(cryptex_path)
      cryptex = read or ""
    end
    -- Without a cryptex, the text is the system volume's alone.
    if cryptex == "" then return release end
    return release .. "\0cryptex\0" .. cryptex
  end
  return release:match("^(%d+%.%d+)") or release
end

--- Returns the host identity that every key includes: the host traits that affect every sandboxed worker, regardless
--- of what its module declares. Each part decides what the core does or what a sandbox allows a worker to do:
---
--- - the kernel series (from `uname`'s release, matching /proc/sys/kernel/osrelease, [`host_kernel`]; on macOS, the
---   system volume's SystemVersion.plist, which names its build, and the OS cryptex's, `darwin_system`) and its
---   Landlock ABI ([`confine.landlock_abi`]): the kernel determines the syscalls the core makes and what a sandbox
---   can enforce. The build and version strings are left out: hosted runners of one CI leg run builds of one series
---   from more than one cloud. A module declares the other kernel traits a test can observe (whether a user namespace
---   is allowed or may nest) via [`internal.build.host_requires`], and its key includes them;
--- - the system name and machine (`uname`): these decide which core a run selects;
--- - not the processor features a core uses to choose code ([`sys.cpu_features`], each once, `dispatched`):
---   [`host_cpu`] keys them only for a module that declares `cpu_features`;
--- - the user, groups and capabilities this process (and therefore every worker) runs with, plus whether no_new_privs
---   and a seccomp filter apply (/proc/self/status; on macOS, which has no /proc/self/status, the user and the groups
---   from [`sys.getgid`] and [`sys.getgroups`], each group once, sorted): these decide whether file permissions
---   refuse a read, whether a sandbox may map ids or nest another, and which calls a filter refuses;
--- - whether a sandbox gets its own /proc ([`confine.own_proc_given`]), which changes what a sandbox test expects;
---   and
--- - extra host details from `host_variable`: CI records the container's seccomp profile and engine there, which
---   decide what a sandbox may do. The container's image belongs in [`system_identity`].
---
--- What the host has installed (its packages and the system it reports) belongs in [`system_identity`]. Only the key
--- of a module given the system's paths includes [`system_identity`]: a worker without those paths reads none of
--- them. The host's identity is computed once per run. `sources` overrides where this function reads, for tests; any
--- nil field uses this host's own value. Of these traits, the kernel (which differs between runners of one CI leg)
--- also names the leg's verdict cache ([`host_kernel`], internal/ci/host_id.tl): changing how the kernel is keyed
--- changes both functions and that command.
function declared_key.host_identity(digests: declared_key.Digests,
                                    sources?: declared_key.HostSources): string
  local started = monotonic_ns()
  local from: declared_key.HostSources = sources or {}
  local lines: mut {string} = {}
  lines[#lines + 1] = "kernel " .. kernel_text(from)
  local names, _ = sys.uname()
  if names ~= nil then lines[#lines + 1] = "uname " .. names.sysname .. " " .. names.machine end
  lines[#lines + 1] = "uid " .. tostring(from.uid or sys.getuid())
  local status, _ = Fs.read(from.status or "/proc/self/status")
  for line in (status or ""):gmatch("[^\n]+") do
    local name = line:match("^(%a+):")
    if name == "Uid" or name == "Gid" or name == "Groups" or (name ~= nil and
        name:sub(1, 3) == "Cap") or name == "NoNewPrivs" or name == "Seccomp" then
      lines[#lines + 1] = line
    end
  end
  if status == nil then
    -- Without /proc/self/status (macOS), read the Gid and Groups from the system bindings. Deduplicate and sort the
    -- groups, because the system lists them in its own order. An unreadable group list keys differently from every
    -- readable list.
    local groups: {integer}? = from.groups
    local trouble: string?
    if groups == nil then groups, trouble = sys.getgroups() end
    lines[#lines + 1] = "gid " .. tostring(from.gid or sys.getgid())
    if groups == nil then
      lines[#lines + 1] = "groups unread: " .. tostring(trouble)
    else
      local seen: mut {integer:boolean} = {}
      local sorted: mut {integer} = {}
      for _, group in ipairs(groups) do
        if seen[group] ~= true then seen[group], sorted[#sorted + 1] = true, group end
      end
      table.sort(sorted)
      local named: mut {string} = {}
      for i, group in ipairs(sorted) do
        named[i] = tostring(group)
      end
      lines[#lines + 1] = "groups " .. table.concat(named, " ")
    end
  end
  local own = from.own_proc
  if own == nil then own = confine.own_proc_given() end
  lines[#lines + 1] = "own proc " .. tostring(own)
  local abi = from.landlock
  if abi == nil then
    local given, _ = confine.landlock_abi()
    abi = given or 0
  end
  lines[#lines + 1] = "landlock " .. tostring(abi)
  local host_id = from.host_id or sys.getenv(host_variable) or ""
  lines[#lines + 1] = "host " .. host_id
  digests.spent_ns = digests.spent_ns + (monotonic_ns() - started)
  return hex_sha256(table.concat(lines, "\n"))
end

--- Returns the identity of what the host has installed, included in the key of any module given the system's paths
--- (the "system" profile of [`Test.policy`]). It combines:
---
--- - the installed-package database (`package_databases`), by contents if present, rehashed only when its `lstat`
---   changes;
--- - the system the host reports (/etc/os-release; on macOS, the system volume's SystemVersion.plist,
---   `darwin_system`); and
--- - extra host details from `system_variable`.
---
--- The contents beneath the system's paths are not walked: a GitHub-hosted runner's image holds millions of files
--- under /usr, which takes minutes to walk on every fresh runner with no build.db to remember it. Changes under /usr
--- or /lib made by hand or outside the package manager, packages installed from source into /usr/local, and a
--- container image's own layers do not change the key; a host with those records them in COSMIC_SYSTEM_ID. `sources`
--- overrides where this function reads (`packages`, `system`'s first path, `system_id`), for tests.
---
--- On macOS, the system's paths belong to the sealed system volume, which the OS build identifies. Software installed
--- beyond that volume on a developer's Mac (Xcode or its command line tools, /opt/homebrew, /usr/local) is not keyed
--- here; CI's macOS leg records its runner image in COSMIC_SYSTEM_ID. Neither that extra software on a developer's
--- Mac nor the clock is keyed, by choice: either would rerun tests often for little benefit. A `system` test on a
--- Mac, or a test whose verdict depends on the date, stands until a forced run (CI's scheduled run).
function declared_key.system_identity(digests: declared_key.Digests,
                                      sources?: declared_key.HostSources): string
  local started = monotonic_ns()
  local from: declared_key.HostSources = sources or {}
  local lines: mut {string} = {}
  for _, path in ipairs(from.packages or package_databases) do
    local st, _ = sys.stat(path)
    if st ~= nil and st.kind == "file" then
      lines[#lines + 1] = "packages " .. path .. " " .. contents(digests, path, st)
      break
    end
  end
  local release = system_of(from)[1]
  if release ~= nil then
    local text, _ = Fs.read(release)
    lines[#lines + 1] = release .. " " .. (text or "missing")
  end
  local system_id = from.system_id or sys.getenv(system_variable) or ""
  lines[#lines + 1] = "system " .. system_id
  digests.spent_ns = digests.spent_ns + (monotonic_ns() - started)
  return hex_sha256(table.concat(lines, "\n"))
end

--- Returns the first 16 hex digits of the sha256 of the part of [`host_identity`] that can differ between runners of
--- one CI leg: the kernel series ([`kernel_text`]), with a missing release treated as empty (on macOS, the system
--- volume's SystemVersion.plist and the OS cryptex's, `darwin_system`). This matches what internal/ci/host_id.tl's
--- `kernel` returns to name a leg's verdict cache, so a run restores a cache whose keys its host can match. Processor
--- features are not part of this hash: runners with different processors share a cache, and rows for modules that
--- declare `cpu_features` are keyed apart inside that cache ([`host_cpu`]). `sources` overrides what this function
--- reads from this host (`sysname` and `system`'s second path), for tests.
function declared_key.host_kernel(sources?: declared_key.HostSources): string
  return hex_sha256(kernel_text(sources or {})):sub(1, 16)
end

--- Returns the digest of the processor features included in the key of a module that declares `cpu_features`
--- ([`Spec`]'s `cpu`). Each feature a core on this machine uses to choose code (`dispatched`) is included once, in
--- byte order, taken from `sources`' `cpu_features` (defaulting to this processor's [`sys.cpu_features`]) on
--- `sources`' `machine` (defaulting to this host's). Processor features are the only host trait that can differ
--- between two runners of one CI leg on the same kernel, so a key with them applies only to the same processor, while
--- every other key applies across processors.
function declared_key.host_cpu(sources?: declared_key.HostSources): string
  local from: declared_key.HostSources = sources or {}
  return hex_sha256("cpu " .. table.concat(features(from.cpu_features, from.machine), " "))
end

--- Returns a digest of the modules listed in `names`, each paired with its entry in `sources`
--- ([`internal.build.test_key`]'s `harness`: the hash of its stripped bytecode). Entries are sorted, so the order of
--- `names` does not affect the digest. Modules they require are not walked, and any module absent from `sources` is
--- omitted.
function declared_key.harness(names: {string}, sources: {string:string}): string
  local seen: mut {string:boolean} = {}
  local lines: mut {string} = {}
  for _, name in ipairs(names) do
    local source = sources[name]
    if source ~= nil and seen[name] ~= true then
      seen[name] = true
      lines[#lines + 1] = name .. " " .. source
    end
  end
  table.sort(lines)
  return hex_sha256(table.concat(lines, "\n"))
end

--- Returns the program at `path` split into two parts ([`ProgramParts`]): what every run reads, and the rest of what
--- the program carries keyed by the names a process uses to report reads of it. Returns nil and an error message if
--- `path` is not a regular file, is not an artifact, or its parts cannot be determined ([`parts_of_data`]). Results
--- are cached in `digests` (and across runs via [`declared_key.kept`]) by the file's `lstat`.
function declared_key.program_parts(digests: declared_key.Digests, path: string): declared_key.ProgramParts?, string
  local st, stat_trouble = sys.stat(path)
  if st == nil then return nil, path .. ": " .. stat_trouble end
  if st.kind ~= "file" then return nil, path .. ": not a regular file" end
  local parts, trouble = remembered_parts(digests, path, st)
  if parts == nil then return nil, path .. ": " .. trouble end
  return parts, ""
end

--- Returns the first name in `names` that is a table not held by `parts`, or nil if every table in `names` is held.
--- What a process read from an unheld table is not known, so its test has no basis. The schema table
--- (`sqlite_master`, also named `sqlite_schema`) is never returned, because the rest of the program holds it whole.
function declared_key.unheld(parts: declared_key.ProgramParts, names: {string}): string?
  for _, name in ipairs(names) do
    if name:match("^table ") ~= nil and parts.rows[name] == nil and name ~= "table sqlite_master" and
        name ~= "table sqlite_schema" then
      return name
    end
  end
  return nil
end

--- Returns the digest of what `parts` holds for the modules in `names`, in the order given: each module's rows, or
--- that it has none.
function declared_key.names_digest(parts: declared_key.ProgramParts, names: {string}): string
  local lines: mut {string} = {}
  for _, name in ipairs(names) do
    lines[#lines + 1] = name .. "\0" .. (parts.rows[name] or "none")
  end
  return hex_sha256(table.concat(lines, "\n"))
end

--- Returns the identity of this program for a test that runs it, combining each path in `paths`
--- (internal.build.confine's `itself()`: the program and its core). Each path is identified by `program` (an artifact
--- by its image and the rows it carries, anything else by its contents), recomputed only when its `lstat` changes.
---
--- The stamp that marks a core as verified (`.verified-<core>`) is skipped, because its presence depends on whether a
--- run has verified the core yet, not on what runs.
---
--- If `first` is given, it replaces the first path's `program` identity. It represents the rest of the program apart
--- from its modules ([`program_parts`]), for a key that includes only the modules a test read.
function declared_key.program_identity(digests: declared_key.Digests, paths: {string}, first?: string): string
  local lines: mut {string} = {}
  for index, path in ipairs(paths) do
    if index == 1 and first ~= nil then
      lines[#lines + 1] = "rest " .. first
    elseif path:match("/%.verified%-[^/]*$") == nil then
      local st, _ = sys.stat(path)
      lines[#lines + 1] = if st ~= nil and st.kind == "file" then program(digests, path, st) else
        "missing" end
    end
  end
  return hex_sha256(table.concat(lines, "\n"))
end

return declared_key
