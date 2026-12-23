--- A test's verdict key: a digest of what the test was given
--- ([`internal.build.test_sandbox`]), computed before it runs, from its declared
--- inputs alone ([`internal.build.test_inputs`]), rather than of what it was seen
--- to read, and a verdict under it stands with no observation to replay.
--- Every run keys so, sandboxed or not; unsandboxed, the key holds
--- where the tree is too ([`Spec.tree`]).
---
--- A sandboxed worker reads its declared inputs, and besides them what
--- every worker is given (internal.build.confine's `worker_unveil`): /proc, the
--- devices a program takes for granted (/dev/null, /dev/zero,
--- /dev/urandom) and /dev/full, the program's core -- and the program
--- itself only where its module declares `tool` -- and a store at
--- o/cosmic.db, held as below -- and the system's own paths (/usr,
--- /bin, /lib, /etc and the like) only where its module declares
--- `system`; and it runs as whoever runs the tests, with their
--- capabilities. The key holds the rest by the host's identity
--- ([`host_identity`]), the system's where the module declares `system`
--- ([`system_identity`]), and the runtime's, not by their contents: what
--- is left out is in the TODOs on each. It may not run this program
--- unless it declares `tool` (internal/build/test_hold.tl), which
--- runs the tool's own modules, which no key of the test holds but
--- o/bin's.
---
--- The key is the digest of
---
--- - the test: its module's path and its name (`id`);
--- - `version`, which names how the rest are computed;
--- - the test harness's epoch (internal/build/harness_epoch.tl) and a digest of
---   the harness's own code ([`internal.build.test_key`]'s `harness_part`): each module a worker loads besides its
---   test's closure ([`internal.build.test_worker`]'s [`worker.loads`]), the plan of
---   its sandbox's maker ([`internal.build.test_key`]'s `harness_own`), and the code
---   that makes a key and looks a verdict up under one ([`internal.build.test_key`]'s
---   `key_code`: internal.build.test_key, and this module's closure and
---   internal.build.shared_verdicts'), each by its bytecode without debug
---   information -- COSMIC_TEST_HARNESS_EPOCH, for a test alone, stands in for a
---   bump -- and the timeout its worker runs under (`timeout_ns`);
--- - what runs it: the runtime identity -- the core's digest, its
---   platform and configuration, and the Teal and Lua pins -- the
---   digest of the binary's data tables and the `sandboxed` mark
---   (`runtime`); and, where an artifact runs it (the tree's tool, or a
---   portable cosmic), what runs that core ([`launcher_identity`]);
--- - the modules, and for a worker on no sealed database the
---   declarations, that program carries that are none of the tree's: the
---   standard library, in a project's tree, which a worker loads from
---   the program and no part of its closure holds (`library`);
--- - the host it runs on ([`host_identity`]): its kernel, the user and
---   capabilities the tests run with, which /proc a sandbox gets and
---   what the host says of itself; only for a module that declares
---   `cpu_features`, the processor's features a core chooses code by
---   ([`host_cpu`]); and, only for a module that declares `system`, what
---   the host has installed ([`system_identity`]): its packages, the
---   system it says it is, and the name it gives its system;
--- - the module's graph key ([`internal.build.positions`]' `graph_key`), over its
---   import graph's kinds and sources, the standard library's included;
--- - the compiler's identity ([`internal.build.identity`]'s `Identities`), as the
---   running tool names it, only where the module's import closure holds
---   a module that reads it ([`internal.build.key_parts`]' `meta_readers`), which a worker's
---   [`Store.meta`] returns from the tool's own database --
---   COSMIC_TEST_COMPILER_SALT, for a test alone, stands in for a
---   compiler of another identity that makes the same bytecode;
--- - the declaration itself, as [`test_inputs.canonical`] spells it;
--- - what the host found for each requirement the module declares
---   ([`internal.build.host_requires`]), by name and what the
---   result holds (a Landlock ABI, the digest of a program): one line per
---   present result, none for a module that has none. A module with an
---   absent requirement is not run and so has no key;
--- - the contents of every input it declares or is given by default:
---   each file of its import closure; each path of the tree it `reads`
---   and the fuzz corpora, a file by its contents and a directory by
---   its listing and every entry's contents beneath it; o/bin when it
---   declares `tool`, each program in it -- and the program that runs
---   it ([`program_identity`]) -- by its image and the rows it carries,
---   but for those every edit of the tree moves, and the path it was
---   built at (`program`); the projection, o/cosmic.db, when it declares
---   `store`, by its rows but for those of its meta that a program's key
---   leaves out too, and else the
---   address of the store of its closure it is given there in the
---   projection's place; each `host` path; and each file above the
---   project a `/parent/` grant names, by its relative path (`parent`);
--- - the environment its worker is given ([`test_sandbox.environment`]):
---   the pinned variables and the declared ones, but for where a cache
---   is, which is no input ([`cache_places`]). A sandboxed worker's PATH
---   and how it boots and sandboxes are one value on every host, not the
---   runner's, and so is any worker's HOME, sandboxed or not, where its
---   module declares no host cache, so they move no key;
--- - where the tree is, only for a worker no sandbox gives it at /tree
---   ([`Spec`]'s `tree`).
---
--- The compiler is held by what it made, not by its identity. Its
--- identity digests every module a compile or a parse runs to decide
--- what it stores ([`internal.build.identity`]'s `compiler_identity`), most of whose
--- edits change nothing it makes (a refactor, a comment, a faster
--- path): holding it would run every test again for an edit to any of
--- them. What a worker runs of the
--- compiler's making is the bytecode of its closure's modules, which
--- its store holds, keyed by its bytes ([`store_digest`]; the store
--- carries each module's bytecode and the rows it has of it) as the
--- projection is by its contents; the compiler Teal itself compiles
--- to (`vendor.tl`) is carried by its bytecode too. Whether a module compiles at all is
--- no verdict of a test: a build that refuses one runs none. So what a
--- worker runs of the tree is keyed exactly when it is of its closure,
--- and else stands under the epoch as the rest of the harness does;
--- [`internal.build.test_worker`]'s `judge` fails a test whose worker loaded a
--- module the tool carries that is of neither its closure nor the
--- harness -- a top-level require added to internal.build.test_worker, a lazy
--- one a worker reaches -- naming it, so the harness's digest
--- ([`internal.build.test_key`]'s `harness`) is over all a worker runs. The harness
--- is what a worker loads, not every module its modules require: a
--- `local type` require is erased by Teal and loads nothing, and what
--- an imported type does at run time (an `is` against a record's
--- `where`, an enum's membership) is compiled into the importer's
--- bytecode.
---
--- A test's closure is walked by the same rule ([`internal.build.test_key`]'s
--- `type_only_imports`): a module an importer of it requires only by
--- type is none of its closure, and so none of its key, its store or
--- the modules its worker may `require`. An edit to one that leaves the
--- importer's bytecode as it was runs no test again; one the importer's
--- bytecode depends on moves the importer's. A test module's own
--- `local type` requires are followed, which is how a test that
--- type-checks a snippet brings the sources the checker reads into its
--- closure.
---
--- The harness -- what a worker loads, the sandbox's maker, and the
--- code that computes a key -- is held by a digest of its bytecode
--- without debug information, beside the epoch, so an edit that changes
--- what it does runs every test again and a comment's or a doc's runs
--- none. A version of this code that maps a test's inputs to the key
--- another version computes for other inputs -- a digest that misses a
--- rewrite of the same size and times -- would keep its verdict under
--- that key, in build.db and in the verdicts every checkout shares,
--- were the digest not in the key; so, too, would a pass a test earned
--- through a hole in its sandbox, where a fix that tightens a hold or a
--- bind moves no other part of its key.
---
--- The digest holds what internal.build.test_key decides of a worker's
--- holds as well -- the names of the tree's modules and declarations a
--- `require` or a lookup in the store refuses -- which it hands a
--- worker and no other part of a key names. It would be unsound to
--- read the compiler's identity by any means but [`Store.meta`]'s
--- `compiler` and `compiled_by`.
---
--- The host caches it declares are not: they are content-addressed,
--- and never change a result ([`internal.build.caches`]). Nor are the variables
--- the runner adds to start a worker at all ([`Proc.relaunch`]'s, and
--- COSMIC_COVERAGE_STARTUP): they name where the core is and which
--- descriptors it is handed, which the runtime identity holds already,
--- and would name where this host keeps its cache in every key. A test
--- that reads a declared directory holding a link that leads out of the
--- tree has no key, and always runs: a sandbox follows the link to what
--- the key would not hold. One that declares `network` names loopback
--- addresses alone ([`cosmic.test`]), which its worker's own loopback
--- serves offline: they are keyed with the declaration.
---
--- Nothing in a sandboxed key names where the tree is -- a path of it
--- is keyed by its name there, and a variable's value, each of its
--- `:`-separated parts, by `tree_name` -- so another checkout of the
--- same content reaches the same key, and a verdict is shared by it
--- alone ([`internal.build.shared_verdicts`]). A worker no sandbox holds sees the
--- tree where it is, not at /tree, so its key holds that path too
--- ([`Spec`]'s `tree`): it shares only with a checkout at the same path.
---
--- Files are hashed once a run, and a file whose `lstat` says the same
--- as when a run last hashed it is not read at all: [`Digests`] remembers
--- each hash by what `lstat` said of the file, its change time included,
--- and build.db keeps them from run to run.

local Fs = require("cosmic.fs")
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

-- Hashed and spelled through internal.build.digest and internal.build.key_parts, and
-- timed through the binding, not cosmic.hash, cosmic.codec or
-- cosmic.clock: a key's value turns on no library module outside the
-- harness (internal.build.test_key's `harness`).
local hex, hex_sha256 = key_parts.hex, hashing.hex_sha256

--- The realtime clock, in nanoseconds since the epoch, straight from
--- the binding.
local function now_ns(): integer
  local reading, trouble = sys.clock_gettime(sys.CLOCK_REALTIME)
  if reading == nil then error("clock_gettime(CLOCK_REALTIME): " .. trouble, 2) end
  return reading
end

--- The monotonic clock, in nanoseconds, straight from the binding.
local function monotonic_ns(): integer
  local reading, trouble = sys.clock_gettime(sys.CLOCK_MONOTONIC)
  if reading == nil then error("clock_gettime(CLOCK_MONOTONIC): " .. trouble, 2) end
  return reading
end

local build_directory = build_paths.required

local record declared_key
  --- internal.build.key_parts', exported as this module's own.
  mut reads_compiler: function(closure: {string}): boolean

  --- What a run knows of the files it keys, kept for the run.
  record Digests
    root: string
    --- `root` with its links resolved.
    real_root: string
    --- `root`'s build directory ([`internal.build.paths`]), outside the tree,
    --- which a declaration of `o` names, and where it resolves.
    output: string
    real_output: string
    --- Each file's hash by its absolute path, with what `lstat` said of
    --- it when it was hashed: `signature` .. "\0" .. hex sha256.
    hashed: mut {string:string}
    --- The paths of `hashed` this run looked up, which `kept` returns.
    used: mut {string:boolean}
    --- Each program's key (`program`) too fresh to keep in `hashed`, as
    --- `hashed` holds it, for this run alone.
    this_run: mut {string:string}
    --- What the run that started this one keyed its program as
    --- ([`seed_launcher`]): what `lstat` said of it .. "\0" .. its launcher
    --- identity, at whatever path this run finds it; nil for none.
    mut seeded?: string
    --- And its program identity ([`program`]), the same way: nil where
    --- the seed held none.
    mut seeded_program?: string
    --- While set, each result by what asked for it: the whole
    --- selection of a run keys its tests before any of them starts, so
    --- one result serves them all. Nil after, when each asks again.
    mut snapshot?: mut {string:string}
    --- How many files were read to be hashed, and the time spent keying.
    mut read: integer
    mut spent_ns: integer
  end

  --- What [`program_parts`] answers.
  record ProgramParts
    --- The program's identity as [`program`] makes it, but for what `rows` holds: what every run of it reads, or could
    --- with nothing told of it (its cores, its database's schema, the rest of its meta).
    rest: string
    --- The digest of each part a process tells of by name (core/store.c's `watch_binary`): a module's rows of
    --- `by_name_tables` by its name; the list of a table of modules ("list modules"); a table whole ("table docs");
    --- and each meta row that moves with the tool's own code ("meta compiled_by", [`meta_keys.moving`]).
    --- And the modules' compile keys, under "keys of modules", which no process tells a read of: only the program's
    --- identity turns on them.
    rows: {string:string}
  end

  --- What one test's key is made of.
  record Spec
    id: string
    --- What names the tests whose specs are the same but for `id`:
    --- their module's path.
    group: string
    --- The module's `graph_key` ([`internal.build.positions`]): the sources of every
    --- module it reaches, of which its compile key holds only what the module names. For a test given the pure store, "pure": the store's bytes
    --- are in `closure_store`, and the graph's key moves with a comment.
    module_key: string
    runtime: string
    --- The compiler's identity as the running tool's `meta` names it --
    --- its `compiler` and `compiled_by` -- where the module's closure
    --- reads it ([`reads_compiler`]), and "" elsewhere.
    compiler: string
    --- The harness's epoch (internal/build/harness_epoch.tl), which stands for
    --- the code every worker runs, the tree's or not, and for the code
    --- that computes this key.
    epoch: string
    --- The timeout its worker runs under, in nanoseconds.
    timeout_ns: integer
    --- The program a test that runs this program runs
    --- ([`program_identity`]): the tree's tool, or the sanitized one, or a
    --- portable cosmic, whichever is running.
    program?: string
    --- The host's identity ([`host_identity`]), which every key holds.
    host: string
    --- The processor's features ([`host_cpu`]), which only the key of a
    --- module that declares `cpu_features` holds; nil for none.
    mut cpu?: string
    --- What the host has installed ([`system_identity`]), which only the
    --- key of a module that declares `system` holds; nil for none.
    system?: string
    --- Where an artifact runs the tests (Store.meta's
    --- `runtime_context` "portable-v1": the tree's tool, or a portable
    --- cosmic), what runs its core ([`launcher_identity`]); for a worker
    --- run on a sealed database, which no launcher starts, the identity of
    --- the core it runs; nil where a host program ("host-v1") or a core run
    --- against a database of its own ("database-v1") does, whose core is
    --- all there is ahead of its database.
    launcher?: string
    --- The digest of the modules and declarations the running program carries that the tree lacks
    --- ([`internal.build.test_key`]'s `library_digest`): the standard library's, in a project's tree, which its workers
    --- load from the program. Of the modules alone for a worker on a sealed database, which holds no declaration.
    library: string
    --- The module's declaration, as [`test_inputs.canonical`] spells it.
    declaration: string
    --- What the host found for each requirement the module declares
    --- ([`internal.build.host_requires`]), by name: the key text
    --- of a result that is `present`. Only a module whose requirements
    --- were all present is keyed at all, so it holds those, and nil or empty
    --- for a module that declares none, whose key has no such part.
    requires?: mut {string:string}
    effective: test_inputs.Effective
    --- The environment its worker is given.
    environment: {string:string}
    --- Whether its worker may run this program though its module does
    --- not declare `tool` ([`internal.build.test_key`]'s `can_forbid`): o/bin is keyed
    --- as if it did.
    runs_tool?: boolean
    --- Whether `program`, and each program of o/bin, is keyed by all it carries but its modules' own rows
    --- ([`program_parts`]): a key that holds only what a test's runs read of those.
    program_rest?: boolean
    --- The digest of the bytes of the store of its module's import
    --- closure its worker is given at o/cosmic.db where its module does
    --- not declare `store` ([`store_digest`]), or nil where it is given
    --- the whole projection, keyed by its contents.
    closure_store?: string
    --- What a checked run (`cosmic test --check-types`) holds in its key, and an ordinary run
    --- leaves nil: the format of the checks its compile writes and the digest of the harness
    --- module that defines the hooks they call ([`internal.build.test_key`]'s `checks_part`). Held by
    --- name, so that no checked key is an ordinary one whatever the bytes are.
    checks?: string
    --- The file of the build directory that the worker is given at o/cosmic.db where its module
    --- declares `store`: nil for `cosmic.db`, the tree's projection, and `cosmic.checked.db` for a
    --- checked run, whose worker is given the projection it was compiled into. The key holds
    --- that file's rows, but for the meta rows [`internal.build.meta_keys`] leaves out, under the name o/cosmic.db.
    projection_file?: string
    --- Where the tree is, for a worker no sandbox gives it at /tree
    --- ([`internal.build.test_key`]'s `prepare`, unsandboxed),
    --- which sees it where it is: its verdict may turn on that path, so
    --- it stands only in a checkout there. Nil for a sandboxed worker,
    --- whose key names no place of the tree.
    tree?: string
  end

  --- A host's identity and the digest of the rest of it but its kernel
  --- ([`host_split`]).
  record Split
    identity: string
    rest: string
  end
  --- Where [`host_identity`] and [`system_identity`] look, for a test: each
  --- a path, but `sysname`, `machine`, `own_proc`, whether a sandbox gets
  --- a /proc of its own, `host_id`, the value of `host_variable`,
  --- `system_id`, the value of `system_variable`, and the ids.
  record HostSources
    packages?: {string}
    --- The system the host says it is, then its kernel's release and
    --- version: [`system_identity`] reads the first, [`host_identity`] the
    --- second (its series, [`host_kernel`]); the third is read by none.
    --- Where it is nil, `system_sources(sysname)`.
    mut system?: mut {string}
    --- The kernel `uname` names, which chooses where `system` looks
    --- when it is nil ([`system_sources`]).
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
    --- The group and the supplementary groups this process runs with,
    --- as [`sys.getgid`] and [`sys.getgroups`] return them, which a host
    --- with no /proc/self/status (`status`) is keyed by in place of its
    --- Gid and Groups lines.
    gid?: integer
    groups?: {integer}
  end
end

-- The parts of a key a worker spells too, which internal.build.key_parts holds
-- so a worker loads none of this module: taken here, and the compiler's
-- readers exported as this module's own, so no caller of them moves.
local key_part, tree_name = key_parts.key_part, key_parts.tree_name
declared_key.reads_compiler = key_parts.reads_compiler

--- What every key begins with, which names how its parts are computed:
--- bumped by hand for a fix to how one is computed by code no key
--- holds by its code -- the build's, which computes a module's graph
--- key ([`internal.build.importer`]) -- which would otherwise leave standing a
--- verdict kept under a key computed wrong. A change to this code moves
--- no key by itself: one that can alter a verdict bumps the harness's
--- epoch (internal/build/harness_epoch.tl), which every key holds (above).
--- internal/build/declared_key_pins_test.tl pins that graph key over a fixed
--- tree, and fails, naming this, when an edit moves it.
local version <const> = "declared-4"

--- A file modified this recently may be modified again within the same
--- timestamp tick, which `lstat` would not tell: hashed again rather
--- than remembered, as [`internal.build.work`] stages it.
local settle_ns <const> = 2 * 1000 * 1000 * 1000

--- What `lstat` says of a file that its hash is remembered by: its
--- size, modification and change times, inode and device. The change
--- time is what no write can set back, as `touch -r` or `cp -p` sets
--- the modification time back over a rewrite of the same size.
local function signature(st: sys.Stat): string
  return tostring(st.size) .. " " .. tostring(st.mtime * 1000000000 + st.mtime_ns) .. " " ..
    tostring(st.ctime * 1000000000 + st.ctime_ns) .. " " .. tostring(st.ino) .. " " ..
    tostring(st.dev)
end

--- What `stat` or `fstat` said of a file, as one line, the one a seed names a file by: its size, modification and
--- change times, inode and device, so a file with the same line is taken to have the same bytes.
function declared_key.said(st: sys.Stat): string
  return signature(st)
end

--- A run's digests of the tree at `root`, seeded with `remembered`, what
--- `kept` returned in an earlier run -- absolute path, what `lstat` said,
--- sha256.
--- The build's staged hashes are not taken: its stage keeps no change
--- time, so a file rewritten in place with its modification time set
--- back would give the hash it had before.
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

--- What of `digests` a later run is to remember, as `digests` takes it:
--- each file this run looked up whose hash it holds, by path, sorted.
function declared_key.kept(digests: declared_key.Digests): {{string}}
  local out: mut {{string}} = {}
  local paths: mut {string} = {}
  for path in pairs(digests.used) do
    paths[#paths + 1] = path
  end
  table.sort(paths)
  for _, path in ipairs(paths) do
    local was = digests.hashed[path]
    -- A digest, or one of a carried database's rows ("rows\n" and a digest, [`projection`]'s).
    local said, hash = (was or ""):match("^([^\0]*)\0(%x+)$")
    if said == nil then said, hash = (was or ""):match("^([^\0]*)\0(rows\n%x+)$") end
    -- Or a program's parts, or why it has none ([`spelled_program`]).
    if said == nil then said, hash = (was or ""):match("^([^\0]*)\0(parts\n[^\0]+)$") end
    if said == nil then said, hash = (was or ""):match("^([^\0]*)\0(whole %x+\n[^\0]*)$") end
    if said ~= nil and hash ~= nil then out[#out + 1] = { path, said, hash } end
  end
  return out
end

--- Starts giving one result for each question, for a selection of a run.
function declared_key.freeze(digests: declared_key.Digests)
  digests.snapshot = {}
end

--- Stops: from here each question is asked of the tree again.
function declared_key.thaw(digests: declared_key.Digests)
  digests.snapshot = nil
end

--- The hex sha256 of the regular file at `path`, which `st` describes,
--- from `digests` where it was hashed at the same `lstat`.
local function contents(digests: declared_key.Digests, path: string, st: sys.Stat): string
  local said = signature(st)
  digests.used[path] = true
  local was = digests.hashed[path]
  if was ~= nil and was:sub(1, #said + 1) == said .. "\0" then return was:sub(#said + 2) end
  local data, _ = Fs.read(path)
  digests.read = digests.read + 1
  if data == nil then return "unreadable" end
  local hash = hex_sha256(data)
  if st.mtime * 1000000000 + st.mtime_ns < now_ns() - settle_ns then
    digests.hashed[path] = said .. "\0" .. hash
  end
  return hash
end

--- The rows of a carried database's or a projection's `meta` a key
--- holds: all but those [`internal.build.meta_keys`] leaves out, which move
--- with the whole tree (`boot_hash`, `projected`, `projected_code`) or name
--- the checkout's path (`built_from`, but where it is "/tree"), each with
--- why no reader turns a verdict on it.
local held_meta <const> = meta_keys.held()

--- The tables of a program's carried database whose rows are each one
--- module's, stub's or declaration's, by its `path` ([`program_parts`]):
--- true for one whose list of them (`path`, `kind`, `file`) a process
--- tells a read of apart, false for one it tells a query of whole.
local by_name_tables <const>: {string:boolean} = {
  modules = true, stubs = true, decls = true, imports = false, decl_imports = false,
}

--- A cell longer than this is spelled by its SHA-256 rather than its bytes in hex: a module's source and bytecode are most
--- of a program, and a sum over them is taken several times faster. Under it a digest costs more than it saves.
local spelled_most <const> = 64

--- How the cell of the column `quoted` (its name, quoted) is spelled in a row's digest: its type, then its bytes. A text
--- is spelled as a blob is, since quote() ends a text at its first NUL. A long one ([`spelled_most`]) follows a `#`,
--- any other a `:`, so none spells as another.
local function spelled_cell(quoted: string): string
  local kind = "typeof(" .. quoted .. ")"
  return kind .. " || CASE WHEN " .. kind .. " IN ('text', 'blob') AND octet_length(" .. quoted .. ") > " ..
    tostring(spelled_most) .. " THEN '#' || hex(sha256(" .. quoted .. ")) ELSE ':' || quote(CASE WHEN " .. kind ..
    " = 'text' THEN CAST(" .. quoted .. " AS BLOB) ELSE " .. quoted .. " END) END"
end

--- The digest of the rows of the table `quoted` (its name, quoted for
--- `"..."`) that `where` keeps, each spelled by the expressions `parts`,
--- in order of what they spell. Nil and why where a query fails.
local function digest_of(db: Sqlite.Handle, parts: {string}, quoted: string, where: string): string?, string
  local digest, trouble = db:rows(
    "SELECT lower(hex(sha256(coalesce(group_concat(r, char(10) ORDER BY r), '')))) " ..
      "FROM (SELECT " .. table.concat(parts, " || ',' || ") .. ' AS r FROM "' .. quoted .. '"' .. where .. ")")
  if digest == nil then return nil, tostring(trouble) end
  local row = assert(digest[1], "a query of aggregates alone answers one row")
  return row:text(1), ""
end

--- The digest of the virtual table `name`, of those its shadow tables
--- (among `names`) have in `apart`: they hold its rows, and it reads them
--- in part past any query a process could tell of (fts5, by blob handles).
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

--- Puts into `apart` the digests of the rows of `name`, a table of a
--- program's database whose columns `parts` spell, by the names a process
--- tells a read of them by ([`carried_digest`]). Returns the digest of
--- what stays with the rest of the program, "" for nothing; nil and why
--- where a query fails. `kept` is the condition of the rows of `meta` a
--- key holds.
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
    -- Which of those rows it has stays in the rest: a program without its stamps works them out, and a process that
    -- finds one absent, or asks only whether it is stamped ([`Store.stamped`]), tells no read of one.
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

--- The digest of every row the SQLite database `database` holds, and
--- its schema, but for the `meta` rows the condition `kept` (over `key`
--- and `value`) is false of: each table's rows in order of
--- how their cells are spelled ([`spelled_cell`]), so the digest turns
--- on what the rows are, not on the pages they were written to. A virtual table is left to the shadow
--- tables that hold its rows. Nil and why where it cannot be read.
---
--- Where `apart` is given, the rows of each table are left out of the
--- digest (its schema line stays), and theirs is put in `apart` instead,
--- by the name a process tells a read of them by ([`ProgramParts.rows`]):
--- all but the rows of `meta` no list names, which stay.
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
      trouble = tostring(open_trouble)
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
          -- Beside its cells, a rowid table's rowids, which a read in no other order
          -- (ca_roots', zoneinfo's) turns on.
          -- Apart, a row named by its path is read by it, and a module added moves the rowid of each after it: the list
          -- of them holds those ([`split_table`]).
          local with_rowid = row:text(3):upper():find("WITHOUT%s+ROWID") == nil
          local by_path = apart ~= nil and by_name_tables[row:text(2)] ~= nil
          if with_rowid and not by_path then parts[1] = "quote(rowid)" end
          for _, column in ipairs(columns) do
            -- A module's compile key moves with the compiler, whatever its bytecode, and a process reads it only in a
            -- query told as a read of every module, which stands on no parts.
            local unread = apart ~= nil and row:text(2) == "modules" and column:text(1) == "key"
            local named = '"' .. column:text(1):gsub('"', '""') .. '"'
            if not unread then
              parts[#parts + 1] = spelled_cell(named)
            elseif apart ~= nil then
              -- Apart, under a name no process tells a read by, for the digest of the program whole ([`program`]).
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

--- What `digests` remembers under `name` of a file `st` describes, by what `lstat` said, as `contents` remembers a
--- file's hash; nil for nothing.
local function recalled(digests: declared_key.Digests, name: string, st: sys.Stat): string?
  local said = signature(st)
  digests.used[name] = true
  -- This run's first: a file rewritten since an earlier run kept its
  -- hash is taken again by what this run read, not read at every look.
  for _, was in ipairs({ digests.this_run[name] or "", digests.hashed[name] or "" }) do
    if was:sub(1, #said + 1) == said .. "\0" then return was:sub(#said + 2) end
  end
  return nil
end

--- Remembers `hash` in `digests` under `name` for [`recalled`], of a file `st` describes.
local function remember(digests: declared_key.Digests, name: string, st: sys.Stat, hash: string)
  local kept = signature(st) .. "\0" .. hash
  if st.mtime * 1000000000 + st.mtime_ns < now_ns() - settle_ns then
    digests.hashed[name] = kept
  else
    -- Too fresh to keep for a later run, but a program just rebuilt is
    -- keyed again as each test ends: this run takes it again by the
    -- same `lstat`, a rebuild publishing a new file, not a rewrite.
    digests.this_run[name] = kept
  end
end

--- The bytes of the program at `path`. Read to be named by a digest alone, so a test that started this run is not told
--- it read every module of the program where `path` is the program's ([`artifact.copied`]): a digest only names it in
--- this run's keys.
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

--- The digest `compute` makes of the regular file `name` names after
--- its first NUL, which `st` describes, remembered in `digests` under
--- `name`.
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

--- The name `digests` remembers the parts of the program at `path` under, whose version moves as "program-v5" does.
local function parts_name(path: string): string
  return "program-parts-v2\0" .. path
end

--- What [`declared_key.program_parts`] returns for the program whose bytes are `data`. Nil and why where it is no
--- artifact, its database cannot be read, or a name of what it carries holds a newline.
local function parts_of_data(data: string): declared_key.ProgramParts?, string
  local split, _ = artifact.split(data)
  if split == nil then return nil, "no artifact" end
  local rows: mut {string:string} = {}
  local carried, trouble = carried_digest(split.database, held_meta, rows)
  if carried == nil then return nil, trouble end
  for name, value in pairs(rows) do
    -- A line each where the parts are kept ([`spelled_parts`]).
    if name:find("\n", 1, true) ~= nil then
      return nil, "a name of what it carries holds a newline"
    end
    rows[name] = hex_sha256(value)
  end
  return { rest = hex_sha256("parts-v4\n" .. tostring(split.host) .. "\n" ..
      hex_sha256(artifact.keyed_head(split.head)) .. "\n" .. carried), rows = rows }, ""
end

--- `parts` as `digests` remembers them, which [`parsed_parts`] reads back: a line of the rest, then one of each name with
--- its digest ahead of it.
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

--- The parts `spelled` spells ([`spelled_parts`]); nil where it spells none.
local function parsed_parts(spelled: string): declared_key.ProgramParts?
  local rest, listed = spelled:match("^parts\n(%x+)(.*)$")
  if rest == nil or listed == nil then return nil end
  local rows: mut {string:string} = {}
  for digest, name in listed:gmatch("\n(%x+) ([^\n]*)") do
    rows[name] = digest
  end
  return { rest = rest, rows = rows }
end

--- The parts of the program at `path`, which `st` describes, as [`spelled_parts`] spells them; or, where it has none,
--- "whole ", the digest of its bytes it is keyed by and, on a line of its own, why: a file that is no artifact, one
--- whose database cannot be read, and one that carries a name of two lines. Nil where it cannot be read. Remembered, so
--- a run after an edit to a test, which moves no program, digests none of it.
local function spelled_program(digests: declared_key.Digests, path: string, st: sys.Stat): string?
  local name = parts_name(path)
  local known = recalled(digests, name, st)
  if known ~= nil then return known end
  local data = bytes_of(digests, path)
  if data == nil then return nil end
  -- TODO: remember this beyond one tree's build.db, keyed by the program's bytes, as shared_verdicts' `stores_v1`
  -- remembers a store's digest by its address, for a run no seed reaches ([`launcher_seed`]): the first run of a fresh
  -- checkout, or a nested run whose parent keyed no program.
  local parts, trouble = parts_of_data(data)
  local spelled: string
  if parts ~= nil then
    spelled = spelled_parts(parts)
  else
    -- A core that carries debug information, as the checked core does, by its image (internal.build.core_image).
    -- An artifact whose database cannot be read is keyed by its bytes alone, as any other file, not by why, which may
    -- name a scratch path no other run shares.
    local split, _ = artifact.split(data)
    local image = if split == nil then core_image.digest(data) else nil end
    spelled = "whole " .. hex_sha256(if image ~= nil then ("image\n" .. image) else ("file\n" .. data) end) ..
      "\n" .. trouble
  end
  remember(digests, name, st, spelled)
  return spelled
end

--- The parts of the program at `path`, which `st` describes ([`declared_key.program_parts`]), or nil and why.
local function remembered_parts(digests: declared_key.Digests, path: string,
                                st: sys.Stat): declared_key.ProgramParts?, string
  local spelled = spelled_program(digests, path, st)
  if spelled == nil then return nil, "unreadable" end
  local parts = parsed_parts(spelled)
  if parts == nil then return nil, (spelled:gsub("^whole %x+\n", "")) end
  return parts, ""
end

--- What the regular file at `path`, which `st` describes, runs as, for
--- a key: where it is an artifact ([`artifact.split`]), the digest of
--- everything ahead of its database -- the launcher, the cores and
--- their manifest, each core that carries debug information by its
--- image ([`artifact.keyed_head`]) -- whether it is a host program, and
--- the rows it carries ([`carried_digest`]), which is all a run of it can
--- turn on, as its parts hold them ([`spelled_program`]); else the digest of its contents, or of its image where it
--- is a core that carries debug information (internal.build.core_image), as
--- the checked core a run extracts is. Remembered in `digests` as a file's
--- hash is, under a name of its own.
---
--- So a program rebuilt from a tree whose edit moved nothing it carries
--- keys the same, though the rows [`held_meta`] leaves out moved every
--- byte of its database's meta. A tool no longer carries `projected`,
--- which moves with an edit to a test ([`internal.build.writer`]'s
--- `carried`), so a boot after one writes the same bytes; `boot_hash`
--- moves with any other file of the tree, carried or not. What reads
--- those rows, and why none can turn a verdict, is in
--- [`internal.build.meta_keys`].
---
--- And every sandboxed worker runs this same core. One whose module
--- declares neither `store` nor `tool` runs it on a sealed database of its
--- closure (internal.build.test_key's `sealed_for`), which holds none of these rows,
--- while one that declares `store` or `tool` has the program's database in
--- reach, which its key holds by the projection's contents or by this
--- identity, but for these.
-- The names "program-v5", "launcher-v2" and "projection-v3" version the formulas below:
-- a change to one takes a new name, so what the old one remembered
-- is not read.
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
  -- Of its parts, so a run that needs both digests the database once.
  local spelled = spelled_program(digests, path, st)
  if spelled == nil then return "unreadable" end
  local whole = spelled:match("^whole (%x+)\n") or hex_sha256(spelled)
  remember(digests, name, st, whole)
  return whole
end

--- What the program at `path`, which `st` describes, runs as, as
--- [`program`] keys it, but for its modules' own rows ([`declared_key.program_parts`]):
--- what a key that holds only the modules a test's runs read holds of it.
--- A file that is no artifact, or whose database cannot be read, is keyed
--- as [`program`] keys it.
local function program_rest(digests: declared_key.Digests, path: string, st: sys.Stat): string
  local parts, _ = remembered_parts(digests, path, st)
  return if parts ~= nil then parts.rest else program(digests, path, st) end
end

--- The runtime identity a key holds ([`Spec.runtime`]) of the running
--- core, whose bytes' digest in hex is `host_image` ([`Store.meta`]'s),
--- given `raw`, the identity the binary names (`Store.meta("runtime")`),
--- and its runtime basis `basis`: `raw` where the core is keyed by its
--- bytes whole, as every release core is; else one of its image
--- ([`core_image.runtime`]), as the checked core, which carries DWARF,
--- is. Remembered in `digests` by `host_image`, so a run on a core an
--- earlier one keyed reads none of its bytes again.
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

--- What of the artifact at `path` runs every test of a run it starts,
--- whether the test runs the program or not: everything ahead of its
--- database -- the launcher that selects and checks a core, the cores
--- and their manifest, a core that carries debug information by its
--- image ([`artifact.keyed_head`]) -- and whether it is a host program,
--- as a digest;
--- its contents' where it is no artifact, "missing" where it is not a
--- regular file. Remembered in `digests` as `program` is. The runtime
--- identity ([`Spec.runtime`]) holds the core a run selects, but not what
--- selected it: a key of a run an artifact starts holds this too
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

--- What a `cosmic test` a worker starts is to take as the launcher
--- identity of the program at `path` ([`launcher_identity`]), and its
--- program identity keyed at `program_path` (the program a key holds,
--- [`program_identity`]'s first path; `path` where nil), as
--- [`seed_launcher`] reads it: what `lstat` said of the file when this run
--- keyed it and the identity, then its program identity ([`program`])
--- where this run keyed that too under what `lstat` said then, one line;
--- nil where this run has not keyed the launcher. Such a run keys the
--- same program, whose 30 MB it would read and hash again in a tree of
--- its own (~9 s of a whole run's CPU, 2026-12), and whose carried
--- database it would digest again (~0.25 s a run whose tests run it).
--- No path: a sandboxed worker reaches the program at a path of its own.
function declared_key.launcher_seed(digests: declared_key.Digests, path: string,
                                    program_path?: string): string?
  -- What this run keyed `name` as: what `lstat` said and the digest,
  -- one line, or nil.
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

--- Takes `seed`, what a run that started this one keyed its program as
--- ([`launcher_seed`]), into `digests` for this run alone: the launcher
--- of any path `lstat` says the same of -- size, times, inode and device,
--- the same file -- is taken to have that identity, as one remembered
--- from an earlier run is, and its program identity where the seed holds
--- one. A seed of any other shape is ignored whole.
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

--- The digest of the bytes of the closure store at `path`
--- ([`internal.build.closure_store`]'s `write`), which a key holds as its
--- [`Spec.closure_store`], or "missing" where it is not a regular file.
--- Remembered in `digests` as `program` is, so a store written this
--- run is read once however many keys hold it. A store's bytes, not its
--- address, since the address digests the code that writes it too: an
--- edit to that code which writes the same bytes -- a comment in
--- internal/build/schema.tl -- moves no key.
function declared_key.store_digest(digests: declared_key.Digests, path: string): string
  local st, _ = sys.stat(path)
  if st == nil or st.kind ~= "file" then return "missing" end
  return remembered(digests, "store\0" .. path, st, hex_sha256)
end

--- What one entry is, for its line in a key: "missing", "file" and its
--- contents' hash -- "file+x" when anyone may run it -- "link" and its
--- target, unfollowed, "dir" or "other". `follow` describes what a link
--- at `path` itself leads to, as a bind of it does. A file is keyed as
--- a `program` where `programs` says to.
local function entry(digests: declared_key.Digests, path: string, follow: boolean,
                     programs?: boolean, rest?: boolean): string, string
  local st, _ = (if follow then sys.stat else sys.lstat end)(path)
  if st == nil then return "missing", "missing" end
  if st.kind == "file" then
    local runnable = st.mode & 73 ~= 0 -- 0o111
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

--- Remembered in `digests.snapshot`, while there is one, under `tag`.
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

--- Why the link at `path`, in `directory`, leads where a key does not
--- follow it -- out of the tree, where a sandbox finds what it leads to
--- if it was given that too (the system's own paths among them) -- or
--- nil: one that leads within the tree is keyed by where it leads, as
--- what is there is keyed where it is given, and is nothing where it is
--- not. Judged by where it resolves, and by its target as written where
--- it resolves nowhere. `bounds`, where given, stand for the tree: the
--- host path a variable names and where it resolves, all of which a
--- sandbox gives and a key holds.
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

--- What `path` holds, followed where it is a link, as a sandbox binds
--- it: `entry`'s result, or for a directory "dir" and the digest of
--- every entry beneath it, links unfollowed, in name order -- each by
--- its name beneath `path`, what it is and what it holds; each file as
--- a `program` where `programs` says to. A link is judged against
--- `bounds` ([`leads_out`]), the tree where nil.
local function tree(digests: declared_key.Digests, path: string, programs?: boolean,
                    bounds?: {string}, rest?: boolean): string
  local tag = (if programs == true and rest == true then "q\0" elseif programs == true then "p\0"
    elseif bounds ~= nil then "v\0" else "t\0" end) .. path
  return once(digests, tag, function(): string
    local kind, answer = entry(digests, path, true, programs, rest)
    if kind ~= "dir" then return answer end
    local lines: mut {string} = {}
    -- What the first link that leads out of the bounds says, if one does.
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
          -- Deeper than a walk goes is keyed as what could not be seen.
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

--- What the file at `path`, o/cosmic.db as a `store` worker is given it,
--- holds, for a key: the digest of its rows, but for the `meta` rows
--- [`held_meta`] leaves out, as a program's are, so the same tree written
--- at another path, or written again for an edit that moved no row of
--- it but its signatures and `boot_hash` (a C file, a pin, a file the
--- writer does not project), keys the same. A store test is keyed by
--- rows, not bytes, so two projections with the same rows on different
--- pages key the same. That is sound: a worker reads the file through
--- SQLite, which reads rows, and the digest holds each row's
--- rowid, type and bytes in order. A file that is no database is keyed
--- by its bytes, as any other file. Remembered in `digests` under a
--- name of its own.
local function projection(digests: declared_key.Digests, path: string): string
  local st, _ = sys.stat(path)
  if st == nil or st.kind ~= "file" then return tree(digests, path) end
  local runnable = st.mode & 73 ~= 0 -- 0o111
  return (if runnable then "file+x " else "file " end) ..
    remembered(digests, "projection-v3\0" .. path, st, function(data: string): string
      local carried, _ = carried_digest(data, held_meta)
      return if carried ~= nil then ("rows\n" .. carried) else hex_sha256(data) end
    end)
end

--- What a path outside the tree holds, as a key keeps it: a file by its
--- contents, and anything else by what it is. A declared one is a file,
--- or /proc ([`cosmic.test`]'s `host`), which every worker is given and no
--- key could hold by what it holds: a directory is refused before any
--- key is made ([`test_inputs.resolve`]). What the system's own
--- directories hold, which a module that declares `system` is given, is
--- keyed by the package database and the system the host says it is
--- ([`system_identity`]).
local function host(digests: declared_key.Digests, path: string): string
  return once(digests, "h\0" .. path, function(): string
    local _, answer = entry(digests, path, true)
    return answer
  end)
end

--- `relative`, a path of the tree as a declaration names it, as
--- [`test_inputs.plain`] spells it, and where it is under the tree: ""
--- for one that names no place in it, which a sandbox does not give
--- either.
local function of_tree(digests: declared_key.Digests, relative: string): string, string
  local plain = test_inputs.plain(relative)
  if plain == "." then return plain, digests.root end
  if plain:sub(1, 1) == "/" or plain == ".." or plain:sub(1, 3) == "../" then return plain, "" end
  -- `o` in a declaration names the build directory, wherever it is;
  -- what the sandbox gives there is digested where the host has it.
  if plain == "o" then return plain, digests.output end
  if plain:sub(1, 2) == "o/" then
    return plain, digests.output .. plain:sub(2)
  end
  return plain, digests.root .. "/" .. plain
end

--- The digest of what a test of `spec` is given, but for its name, or
--- "refused " and why there is none.
local inputs_of: function(declared_key.Digests, declared_key.Spec): string

--- The key of the test `spec` describes, over what `digests` finds now,
--- or nil and why there is none: a declared directory holds a link out
--- of the tree ([`leads_out`]).
function declared_key.compute(digests: declared_key.Digests, -- checked: not_assigned
                              spec: declared_key.Spec): string?, string
  local started = monotonic_ns()
  -- All but the test's name is its module's, and the same for each of
  -- its tests: digested once, while a snapshot holds.
  -- Per host too: a lookup under another host's key (internal/build/test_key.tl's
  -- `lookup`) asks for the same module's inputs under it.
  -- And per program: a key with the program's modules left out ([`program_parts`]) holds another.
  local inputs = once(digests, "m\0" .. spec.group .. "\0" .. spec.host .. "\0" .. tostring(spec.cpu) .. "\0" ..
      tostring(spec.program), function(): string
        return inputs_of(digests, spec)
      end)
  digests.spent_ns = digests.spent_ns + (monotonic_ns() - started)
  if inputs:sub(1, 8) == "refused " then return nil, inputs:sub(9) end
  return hex_sha256(version .. "\n" .. key_part("i", spec.id, "") .. "\n" ..
      inputs), ""
end

--- A variable's value as a key holds it: each of its `:`-separated
--- parts that is a path of the tree by its name there
--- (`tree_name`), as PATH's are, or of its build directory: what is
--- there is keyed by its contents, and its place is no more an input
--- than the tree's.
local function held_value(value: string, digests: declared_key.Digests): string
  local parts: mut {string} = {}
  for part in (value .. ":"):gmatch("([^:]*):") do
    parts[#parts + 1] = tree_name(part, digests.root, digests.output)
  end
  return table.concat(parts, ":")
end

--- The variables that name a cache, which a worker is given pinned ([`internal.build.test_inputs`]'s `pinned_env`): what is
--- there is content-addressed ([`internal.build.caches`]), so which place it names is no input. An absolute path is held as one
--- word no value can spell (`absolute_cache`); anything else (empty, relative), which the launcher refuses, by its
--- value.
local cache_places <const>: {string:boolean} = { COSMIC_PORTABLE_CACHE = true }

--- What [`environment_value`] holds an absolute cache path as: led by a NUL, as a tree's name is
--- ([`internal.build.key_parts`]'s `tree_marker`), so no value a variable holds keys the same.
local absolute_cache <const> = "\0absolute cache path"

--- What the key holds of the variable `name`'s value `value`: a cache's place by its kind ([`cache_places`]), any
--- other value as [`held_value`] holds it.
local function environment_value(name: string, value: string, digests: declared_key.Digests): string
  if cache_places[name] == true and value:sub(1, 1) == "/" then return absolute_cache end
  return held_value(value, digests)
end

--- What `spec`'s test is given, but for its name, as the lines whose
--- digest its key holds (`compute`) -- each a `key_part`, which frames
--- what it names so that no two specs spell one -- or nil and why there
--- is none: a declared directory holds a link out of the tree
--- ([`leads_out`]). internal/build/declared_key_fuzz_test.tl holds distinct specs
--- to distinct preimages, and internal/build/declared_key_test.tl holds every
--- field of a [`Spec`] to moving the key `compute` makes of it.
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
  if effective.tool or spec.runs_tool then -- checked: or_mix
    -- o/bin, as its sandbox gives it, each program in it by what it
    -- runs as rather than its bytes (`program`): a rebuild that moved
    -- only what the whole tree's edits move leaves it.
    local _, bin = of_tree(digests, "o/bin")
    local answer = tree(digests, bin, true, nil, spec.program_rest)
    if answer:sub(1, 8) == "refused " then return nil, answer:sub(9) end
    lines[#lines + 1] = part("tool", "o/bin", answer)
    -- And what actually runs, which need not be the tree's tool.
    lines[#lines + 1] = part("program", spec.program or "", "")
  end
  -- The store its worker is given at o/cosmic.db: the whole projection,
  -- by its contents, where the module declares `store`; else the store
  -- of its closure, by its bytes ([`store_digest`]), which neither an
  -- edit to a module outside the closure nor adding or removing one
  -- moves ([`internal.build.closure_store`]'s `address`), nor an edit to the code
  -- that writes it that writes the same bytes. The names of the tree's modules a worker
  -- refuses a `require` of are no part of it: a name there only turns
  -- such a `require` into a refusal, never into a load.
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

inputs_of = function(digests: declared_key.Digests, spec: declared_key.Spec): string
  local preimage, why = declared_key.preimage(digests, spec)
  if preimage == nil then return "refused " .. why end
  return hex_sha256(preimage)
end

--- The processor's features a core running on `machine` chooses code
--- by, which is all a key holds of what [`sys.cpu_features`] returns
--- ([`host_cpu`]). An audit of the vendored C and the disassembled cores
--- found them, and internal/build/dispatched_features_test.tl holds the sites to
--- it: AWS-LC's cpucap/ (on x86_64 `adx`, `aes`, `avx`, `avx2`,
--- `avx512*`, `bmi1`, `bmi2`, `movbe`, `pclmulqdq`, `sha_ni`, `vaes` and
--- `vpclmulqdq`; on aarch64 `aes`, `pmull`, `sha1`, `sha2`, `sha3` and
--- `sha512`, with the Neoverse and Apple models it also tells, which no
--- code reads); xz's crc_x86_clmul.h (`pclmulqdq`, `ssse3`, `sse4_1`) and
--- crc32_arm64.h (`crc32`), and the core's own int8 dot product in
--- core/vector.c, which takes VNNI where the CPU has it (`avx512f`,
--- `avx512vl`, `avx512_vnni`, `avx_vnni`). AWS-LC and core/vector.c both
--- keep an AVX or AVX-512 bit only where the system saves that state:
--- `osxsave` (cpuid's OSXSAVE), `xcr0_ymm` and `xcr0_zmm` (XCR0's AVX
--- and AVX-512 state) name what they test. AWS-LC also takes some
--- code only on an Intel processor (`genuine_intel`, cpuid's vendor) and
--- by cpuid's XSAVE bit (`xsave`), which turns ADX off and picks
--- ChaCha20's Silvermont path. Then simdutf's base64 kernels
--- (Haswell's by `avx2`, `bmi1` and `bmi2`; Ice Lake's by those with
--- `avx512bw`, `avx512cd`, `avx512vl`, `avx512_vbmi2` and
--- `avx512_vpopcntdq`). No Linux core links a libm that
--- dispatches: every one, the checked core too, is static musl, and
--- the libm zig and musl carry chooses no code by the processor. (A
--- glibc host's libm would choose the variants of pow, asin, acos and
--- atan2 by `fma`, `avx2` and `fma4`; no verdict of such a core could
--- stand for another, since every key holds the core's digest
--- (`runtime`).) Nothing else the core carries dispatches, nor does
--- its build, so the processor's model and microcode, which choose no
--- code, are not keyed either. The whole list would split GitHub's
--- hosted runners of one leg on flags nothing reads (the other
--- avx512* bits, a hypervisor's bits, md_clear). A vendored library that
--- comes to dispatch on another feature adds it here, to what
--- [`sys.cpu_features`] returns (core/syscalls.c) and to
--- ci/host_id.tl alike. A machine not named here, whose cores
--- no audit has read, keys its whole list.
local dispatched: {string:{string:boolean}} = {
  x86_64 = { adx = true, aes = true, avx = true, avx2 = true, avx512_vbmi2 = true,
    avx512_vnni = true, avx512_vpopcntdq = true, avx512bw = true, avx512cd = true, avx512dq = true,
    avx512f = true, avx512ifma = true, avx512vl = true, avx_vnni = true, bmi1 = true, bmi2 = true, movbe = true,
    genuine_intel = true, osxsave = true, pclmulqdq = true, sha_ni = true, ssse3 = true, sse4_1 = true, vaes = true,
    vpclmulqdq = true, xcr0_ymm = true, xcr0_zmm = true, xsave = true },
  aarch64 = { asimd = true, aes = true, pmull = true, crc32 = true, sha1 = true, sha2 = true,
    sha3 = true, sha512 = true },
}

--- The features a core on `machine` chooses code by (`dispatched`), in
--- byte order, or nil for a machine no audit has read, whose key holds
--- every feature.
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

--- The machines an audit has read ([`dispatched`]), in byte order.
function declared_key.audited(): {string}
  local sorted: mut {string} = {}
  for name in pairs(dispatched) do
    sorted[#sorted + 1] = name
  end
  table.sort(sorted)
  return sorted
end

--- The processor's features as `listed` names them -- this processor's
--- own ([`sys.cpu_features`]) by default -- each once, in byte order,
--- less those a core on `machine` (this host's, by default) chooses no
--- code by (`dispatched`).
local function features(listed?: {string}, machine?: string): {string}
  local seen: mut {string:boolean} = {}
  for _, flag in ipairs(listed or sys.cpu_features()) do
    seen[flag] = true
  end
  if machine == nil then
    local names, _ = sys.uname()
    machine = if names ~= nil then names.machine else nil end
  end
  local kept = machine ~= nil and dispatched[machine] or nil -- checked: and_ternary
  local sorted: mut {string} = {}
  for flag in pairs(seen) do
    if kept == nil or kept[flag] then sorted[#sorted + 1] = flag end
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

--- Where [`host_identity`] and [`system_identity`] read the system the
--- host says it is, and its kernel's release and version ([`HostSources`]'
--- `system`); the version is read by no key, only logged by CI.
local default_system: {string} = { "/etc/os-release", "/proc/sys/kernel/osrelease",
  "/proc/sys/kernel/version" }

--- The same on macOS, where there is no /proc and no /etc/os-release:
--- the system volume's SystemVersion.plist for the system it says it is
--- and for its kernel alike, no third, and fourth the OS cryptex's. The
--- volume's ProductBuildVersion names the whole sealed system volume --
--- the kernel, /System, /usr/bin and /bin among it -- which System
--- Integrity Protection keeps as built, so it names everything there a
--- worker can read. A Rapid Security Response updates the cryptex, not
--- the sealed volume, and names itself only in the cryptex's
--- (ProductVersionExtra), which the kernel's text holds beside the
--- volume's ([`kernel_text`]), as ci/host_id.tl's does.
local darwin_system: {string} = { "/System/Library/CoreServices/SystemVersion.plist",
  "/System/Library/CoreServices/SystemVersion.plist", "",
  "/System/Cryptexes/OS/System/Library/CoreServices/SystemVersion.plist" }

--- Where [`host_identity`], [`system_identity`] and [`host_kernel`] read
--- the system the host says it is and its kernel's release (and version,
--- which no key reads)
--- ([`HostSources`]' `system`) on a host whose kernel `uname` names
--- `sysname`: `darwin_system` on "Darwin", and /etc/os-release and
--- /proc's elsewhere.
function declared_key.system_sources(sysname: string): {string}
  local chosen = if sysname == "Darwin" then darwin_system else default_system end
  local out: mut {string} = {}
  for _, path in ipairs(chosen) do
    out[#out + 1] = path
  end
  return out
end

--- `from`'s `system`, or, where it names none, this host's, or the one
--- whose kernel its `sysname` names ([`system_sources`]).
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

--- The variable a host names more of itself in than [`host_identity`]
--- finds there: CI's Linux legs, how the container they run in is
--- started -- the seccomp profile and options, the container engine's
--- version -- which no file inside it tells and which decide what a
--- sandbox may do there. Its image is `system_variable`'s.
local host_variable <const> = "COSMIC_HOST_ID"

--- The variable a host names what it has installed in beyond what
--- [`system_identity`] finds in its files: on macOS, where there is no
--- package database, what the sealed system volume does not hold --
--- Xcode and its command line tools, whose shims /usr/bin's git, make
--- and cc are, and /opt/homebrew and /usr/local -- as CI's macOS leg
--- names its runner image there, and CI's Linux legs their container's
--- image. Only [`system_identity`] reads it, so
--- only a module given the system's paths is keyed by it. The paths
--- themselves are not walked, so a Linux runner outside a container may
--- set it as the macOS leg does ("$ImageOS $ImageVersion") for its
--- verdicts to move with its image.
local system_variable <const> = "COSMIC_SYSTEM_ID"

--- What a key holds of the host's kernel ([`host_kernel`]), as `from`'s
--- `system` (its second path, the release) gives it, or `uname` (below):
--- on Linux, the
--- release's series alone (`7.0` of `7.0.0-1017-azure`), or the whole
--- release where it names none; on macOS, the system volume's
--- SystemVersion.plist whole, and, where there is one, the OS cryptex's
--- after it (`system`'s fourth path), which a Rapid Security Response
--- moves. A missing file is read as empty. Where `from` names neither
--- `system` nor `sysname`, this Linux host's release is `uname`'s, as the
--- file holds it, so a sandboxed process, whose /proc has no /proc/sys,
--- names the kernel it runs on. The
--- kernel's build and version are left out: hosted runners of one CI
--- leg run builds of one series from more than one cloud, and what a
--- test can tell of a kernel -- Landlock's ABI, whether a sandbox gets a
--- /proc of its own -- every key holds ([`host_split`]), and its module
--- declares the rest that [`internal.build.host_requires`] names (a user
--- namespace, nesting). What no name there covers -- a flavor's config,
--- a backport within the series -- a key no longer tells apart.
local function kernel_text(from: declared_key.HostSources): string
  local names, _ = sys.uname()
  local sysname = from.sysname
  if sysname == nil then
    sysname = if names ~= nil then names.sysname else "" end
  end
  local release = ""
  if from.system == nil and from.sysname == nil and sysname == "Linux" then
    -- This Linux host's own release is the kernel's answer to `uname`, the text
    -- /proc/sys/kernel/osrelease holds less its newline: a sandbox's own /proc has
    -- no /proc/sys, where a key read from the file would name no kernel.
    release = if names ~= nil then names.release .. "\n" else "" end
  else
    local path = system_of(from)[2] or ""
    -- None ("") is read as nothing, not as the working directory "" would open.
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
    -- Without a cryptex, the text is the volume's alone, as before one was read.
    if cryptex == "" then return release end
    return release .. "\0cryptex\0" .. cryptex
  end
  return release:match("^(%d+%.%d+)") or release
end

--- [`host_identity`] and, beside it, the digest of every line of it
--- but the kernel's ([`host_kernel`]: its release's series, and the
--- Landlock ABI it gives), in
--- order. Two hosts of one rest differ in their kernel alone, which
--- is what a CI gathering run asks of the hosts whose verdicts it takes
--- (internal/build/shared_verdicts.tl's `hosts_like`). The processor's features
--- are in neither: a key holds them only where its module declares
--- `cpu_features` ([`host_cpu`]).
function declared_key.host_split(digests: declared_key.Digests,
                                 sources?: declared_key.HostSources): declared_key.Split
  local started = monotonic_ns()
  local from: declared_key.HostSources = sources or {}
  local lines: mut {string} = {}
  -- Whether each line is the kernel's ([`host_kernel`]) alone.
  local featured: mut {integer:boolean} = {}
  lines[#lines + 1] = "kernel " .. kernel_text(from)
  featured[#lines] = true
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
    -- No /proc/self/status (macOS): the bindings give its Gid and
    -- Groups, each group once, sorted, since the system lists them in
    -- an order of its own. A list that cannot be read keys apart from
    -- every one that can.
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
  -- The kernel's, as its series is: the rest leaves it out.
  featured[#lines] = true
  local host_id = from.host_id or sys.getenv(host_variable) or ""
  lines[#lines + 1] = "host " .. host_id
  local rest: mut {string} = {}
  for i, line in ipairs(lines) do
    if featured[i] ~= true then rest[#rest + 1] = line end
  end
  digests.spent_ns = digests.spent_ns + (monotonic_ns() - started)
  return { identity = hex_sha256(table.concat(lines, "\n")), rest = hex_sha256(table.concat(rest, "\n")) }
end

--- What of this host every sandboxed worker runs on, whatever its
--- module declares, as every key holds it -- each part because it
--- decides what the core does, or what a sandbox lets a worker do:
---
--- - its kernel's series (of `uname`'s release, as /proc/sys/kernel/osrelease holds it, [`host_kernel`];
---   on macOS, the system volume's SystemVersion.plist, which names its
---   build, and the OS cryptex's, `darwin_system`) and the Landlock ABI it gives
---   ([`confine.landlock_abi`]): the syscalls the core makes, and what a
---   sandbox is, are the kernel's. Not its build or version string:
---   hosted runners of one CI leg run builds of one series from more
---   than one cloud, and the rest of what a test can tell of a kernel --
---   whether a user namespace is allowed, or may nest -- its module
---   declares ([`internal.build.host_requires`]), and its key holds;
--- - its name and machine (`uname`): the core a run selects;
--- - not the processor's features a core chooses code by
---   ([`sys.cpu_features`], each once, `dispatched`): [`host_cpu`] keys
---   them, in the key of a module that declares `cpu_features` alone;
--- - the user, groups and capabilities this process -- and so every
---   worker -- runs with, and whether no_new_privs and a seccomp filter
---   hold it (/proc/self/status; on macOS, which has none, the user and
---   groups [`sys.getgid`] and [`sys.getgroups`] return, each group
---   once, sorted): whether a file's permissions refuse a
---   read, whether a sandbox may map ids or nest another, and which
---   calls a filter refuses are theirs;
--- - whether a sandbox gets a /proc of its own
---   ([`confine.own_proc_given`]), which a test of the sandbox
---   expects different things of; and
--- - what the host says of itself besides (`host_variable`): CI names
---   the container's seccomp profile and engine there, which decide
---   what a sandbox may do; its image is [`system_identity`]'s.
---
--- What the host has installed -- its packages and the system it says
--- it is -- is [`system_identity`]'s, which only the key of a module given
--- the system's paths holds: a worker that is not given them reads
--- nothing of them. Worked out once a run. `sources` moves where it
--- looks, for a test; a field it leaves nil is this host's own. Of
--- these, what differs between runners of one CI leg -- the kernel --
--- names the leg's verdict cache too ([`host_kernel`],
--- ci/host_id.tl): a change to how it is keyed changes both,
--- and the command.
function declared_key.host_identity(digests: declared_key.Digests,
                                    sources?: declared_key.HostSources): string
  return declared_key.host_split(digests, sources).identity
end

--- What the host has installed, as the key of a module given the
--- system's paths (the profile "system" of [`Test.policy`]) holds it: the database of
--- the packages it has installed (`package_databases`), by contents,
--- where there is one, hashed only when its `lstat` moves; the system
--- it says it is (/etc/os-release; on macOS, the system volume's
--- SystemVersion.plist, `darwin_system`); what it names of itself
--- besides (`system_variable`). What the system's paths hold beneath
--- them is not walked: a GitHub-hosted runner's image holds millions of
--- files under /usr, a walk of minutes on every fresh runner, with no
--- build.db to remember it. A file under /usr or /lib changed by hand or
--- by a tool other than the package manager, a package installed from
--- source into /usr/local, a container image's own layers, moves no key;
--- a host that has them names them in COSMIC_SYSTEM_ID.
--- `sources` moves where it looks (`packages`, `system`'s first path,
--- `system_id`), for a test.
---
--- On macOS, the system's paths are the sealed system volume's, which
--- the OS build names; what a developer's Mac has installed beyond
--- it -- Xcode or its command line tools, /opt/homebrew, /usr/local --
--- is keyed by nothing here. CI's
--- macOS leg names its runner image in COSMIC_SYSTEM_ID.
--- Neither what a developer's Mac has installed beyond the sealed
--- volume nor the clock is keyed, by choice: either would run
--- tests again often for little; a `system` test there, or one whose
--- verdict turns on the date, stands until a forced run (CI's scheduled
--- one).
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

--- What of [`host_identity`] can differ between runners of one CI leg,
--- as the first 16 hex digits of a sha256: the kernel's series
--- ([`kernel_text`]), a missing release as empty -- on macOS, the system
--- volume's SystemVersion.plist and the OS cryptex's (`darwin_system`).
--- It is what ci/host_id.tl's `kernel` returns, which names a
--- leg's verdict cache, so a run restores one whose keys its host
--- reaches. The processor's features are no part of it: runners of
--- other processors share a cache, and the rows of the modules that
--- declare `cpu_features` are keyed apart inside it ([`host_cpu`]).
--- `sources` stands in for what it reads of this host (`sysname`, and
--- `system`'s second path), for a test.
function declared_key.host_kernel(sources?: declared_key.HostSources): string
  return hex_sha256(kernel_text(sources or {})):sub(1, 16)
end

--- The processor's features a key holds for a module that declares
--- `cpu_features` ([`Spec`]'s `cpu`): the digest of each feature a core
--- on this machine chooses code by (`dispatched`), once, in byte order,
--- of `sources`' `cpu_features` (this processor's own, by default,
--- [`sys.cpu_features`]) on its `machine` (this host's). The features
--- are the only part of the host that can differ between two runners of
--- one CI leg and one kernel, so a key that holds them stands on the same
--- processor alone, and every other key stands across processors.
function declared_key.host_cpu(sources?: declared_key.HostSources): string
  local from: declared_key.HostSources = sources or {}
  return hex_sha256("cpu " .. table.concat(features(from.cpu_features, from.machine), " "))
end

--- A digest of the modules `names` names, each by its name and what
--- `sources` says it is ([`internal.build.test_key`]'s `harness`: its stripped
--- bytecode's hash for the harness's digest, and its source's hash and
--- whole bytecode's beside it for the closure store's salt), sorted, so their order is no part of it.
--- Nothing they require is walked. A module no source names is left
--- out.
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

--- The program at `path` in two parts: what every run of it reads, and the rest of what it carries by the names a
--- process tells a read of it by ([`ProgramParts`]). Nil and why where it is no regular file, no artifact, or its
--- parts cannot be told ([`parts_of_data`]). Remembered in `digests`, from run to run too ([`declared_key.kept`]), by
--- what `lstat` says of the file.
function declared_key.program_parts(digests: declared_key.Digests, path: string): declared_key.ProgramParts?, string
  local st, stat_trouble = sys.stat(path)
  if st == nil then return nil, path .. ": " .. stat_trouble end
  if st.kind ~= "file" then return nil, path .. ": not a regular file" end
  local parts, trouble = remembered_parts(digests, path, st)
  if parts == nil then return nil, path .. ": " .. trouble end
  return parts, ""
end

--- The first of `names` that is a table no part of `parts` holds, nil for none: what a process read of it is not known,
--- so its test stands on nothing. The schema's own is held whole by the rest.
function declared_key.unheld(parts: declared_key.ProgramParts, names: {string}): string?
  for _, name in ipairs(names) do
    if name:match("^table ") ~= nil and parts.rows[name] == nil and name ~= "table sqlite_master" and
        name ~= "table sqlite_schema" then
      return name
    end
  end
  return nil
end

--- The digest of what `parts` holds of the modules `names`: each one's
--- rows, or that it has none, in the order given.
function declared_key.names_digest(parts: declared_key.ProgramParts, names: {string}): string
  local lines: mut {string} = {}
  for _, name in ipairs(names) do
    lines[#lines + 1] = name .. "\0" .. (parts.rows[name] or "none")
  end
  return hex_sha256(table.concat(lines, "\n"))
end

--- What this very program is, for a test that runs it: each of `paths`
--- (internal.build.confine's `itself()`: the program and its core) by what it runs
--- as (`program`) -- an artifact by its image and the rows it carries,
--- anything else by contents -- worked out only when its `lstat` moves.
--- The stamp that says a core was verified (`.verified-<core>`) is left
--- out: it is there or not by whether a run has verified the core yet,
--- not by what runs.
--- With `first`, the first path is held by it in place of its program: the rest of it, apart from its modules
--- ([`program_parts`]), for a key that holds only the modules a test read.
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
