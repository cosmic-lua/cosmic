--- The tool's input policy, fingerprints and semantic identities.
--- These read the staged rows; [`internal.build.work`] owns how they are staged.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local analysis_schema = require("lang.analysis_schema")
local bind = require("internal.build.bind")
local CodeHash = require("internal.build.code_hash")
local CodeText = require("internal.build.code_text")
local CodeWalk = require("internal.build.code_walk")
local tree = require("internal.build.tree")
local type Failure = require("cosmic.failure")
local type work_schema = require("internal.build.work_schema")
local type Database = work_schema.Database

--- A row of the `meta` table the identity is recorded in.
local record MetaRow
  key: string
  value: string
end

local record identity
  --- The module the tool starts in: cmd/cosmic's main.
  tool_main: string

  --- What the tool is made of, as two hashes: everything (`boot`), and
  --- the part the C core is built from (`image`). A binary carries both.
  --- A tree whose `boot` differs but whose `image` matches needs only a
  --- new database combined with the exact portable prefix the binary
  --- carries, which the tool can do to itself.
  record Fingerprint
    boot: string
    image: string
  end

  --- What a compile and a verdict are functions of, beyond their own inputs. All are computed over the tree being
  --- built and carried by its portable projection, so a tool always names what it actually is.
  ---
  --- All fields except `runtime_basis` hold only modules reached by walking `require`, as the binary records them
  --- ([`CodeHash.staged`]). None includes a C module declaration (`.d.tl`), which is not code. What a declaration
  --- decides about the Lua a module compiles to is in that module's compile key.
  ---
  --- What turns source into bytecode is not here: a compile is keyed by the code that compiles
  --- ([`internal.build.code_identity`]'s `coded`), and a parse by the analyzer's modules
  --- ([`internal.build.importer`]'s `analyzer_identity`).
  ---
  --- `runtime_basis` is the host-independent hash of the pins and patches Lua is built from and the declarations the
  --- checker types a program with (lang/prelude.d.tl, lang/stdlib.d.tl). Portable startup combines it with the
  --- validated target, configuration and exact raw-core digest.
  ---
  --- `writer` is what turns compiled rows into a projection: internal.build.writer, this module and what they require
  --- ([`identity.writer_modules`], less `writer_left_out`, the standard library's included), and the core image, down
  --- to the SQLite that vacuums it and the codec that decodes the CA roots into it. A projection is signed with the
  --- identity of the writer that wrote it ([`internal.build.writer`]), so a tool whose writer has not moved writes
  --- the same bytes as the tree's own tool, and a tool whose writer has moved is told apart.
  ---
  --- `stamper` is the code that computes the stamps a tool's database carries ([`internal.build.stamps`]): that
  --- module and everything it requires ([`identity.modules`]), each by its code text, and the core image. A stale
  --- tool that rebuilds a tree writes stamps into its database only if the tree's stamping code matches its own by
  --- this identity, so editing a comment in the stamping code does not cause a rebuilt tool to write its database
  --- again.
  record Identities
    runtime_basis: string
    writer: string
    stamper: string
  end
end

local text = bind.text

--- What is never a build input: `o` (the checkout-local build directory that older tools wrote, which a checkout may
--- still hold, stale), upstream sources and the records that patch them, prose, and anything hidden. `doc` is handled
--- on its own: almost all of it is prose with no examples, but doc/writing.md's grammar applies to guides
--- (`doc/guides/*.md`, `doc/guides/internal/*.md`), and the build must see those files to run
--- [`internal.build.doctest`] over them. In cosmic's own tree, the patches, vendor pins and zig wrapper are still
--- walked as inputs to the tool rather than to the build. `.github/` is walked only for TODOs and is never an input,
--- even if it holds Teal.
local not_input: {string:boolean} = {
  ["o"] = true,
  ["vendor"] = true,
  ["patch"] = true,
  ["bin"] = true,
  [".github"] = true,
}

--- The trees and files the tool is made of in cosmic's own tree, besides the Teal it carries from anywhere else in
--- the tree ([`carried_teal`]).
local tool_trees: {string:boolean} = {
  ["internal"] = true,
  ["core"] = true,
  ["cosmic"] = true,
  ["cmd"] = true,
  ["patch"] = true,
  ["lang"] = true,
}

local tool_files: {string:boolean} = {
  ["build.zig"] = true,
  ["build.zig.zon"] = true,
  ["bin/zig"] = true,
  ["bin/zig.pin"] = true,
  ["lang/prelude.d.tl"] = true,
  ["lang/stdlib.d.tl"] = true,
}

--- The files in cosmic's own tree that the tool carries as text for the checker's globals
--- ([`lang.checker_declarations`]) and that are not modules.
local global_declarations: {string:boolean} = {
  ["lang/prelude.d.tl"] = true,
  ["lang/stdlib.d.tl"] = true,
}

--- The directory the `bin/` files above sit in, walked for them and,
--- one level deep, for the TODOs its other scripts hold.
local tool_dirs: {string:boolean} = {
  ["bin"] = true,
}

--- Returns true if `file` (a path in cosmic's own tree) is one of the CI driver's modules. The tree builds, checks
--- and tests these modules, but the tool never carries them: they run on the release named by
--- internal/ci/cosmic-driver.pin, from a copy of themselves and `cmd/ci/` alone (internal/ci/stage.tl). So an edit
--- under `internal/ci/` moves no fingerprint and rebuilds no tool.
local function not_carried(file: string): boolean
  return String.starts_with(file, "internal/ci/")
end

--- Returns the directories from the root that `file` (a path in cosmic's own tree) runs alone from a copy of (the CI
--- driver's), or nil if `file` runs as part of the tree. A link in `file` may name only what that copy holds.
function identity.runs_apart(file: string): {string}?
  if not_carried(file) or String.starts_with(file, "cmd/ci/") then
    return { "internal/ci/", "cmd/ci/" }
  end
  return nil
end

--- Returns true if `file` (a path in cosmic's own tree) is a fixture of the CI driver: a test under
--- `internal/ci/fixtures/`. The tree builds and checks each fixture as its own module, but runs it only in the
--- fixture project the driver places it in ([`internal.ci.orchestration.fixture_project`]), where the variables it
--- reads are set. So `cosmic test` in the tree never runs these fixtures.
function identity.is_driver_fixture(file: string): boolean
  return file:sub(1, #"internal/ci/fixtures/") == "internal/ci/fixtures/"
end

--- Returns the top-level directory `entry` sits under, or `entry` itself if it is at the top. Uses a plain find
--- because this runs for every entry walked.
function identity.first_of(entry: string): string
  local slash = entry:find("/", 1, true)
  if slash == nil then
    return entry
  end
  return entry:sub(1, slash - 1)
end

--- Returns true if `entry` under `vendor/` is a tree's pin, or the tree's own directory on the way to it.
local function is_vendor_pin(entry: string): boolean
  local second = entry:find("/", 8, true)
  if second == nil then
    return true
  end
  return entry:sub(second) == "/PIN"
end

--- Returns true if `file` is a doc that this tree extracts runnable examples from. Matches only `doc/guides/*.md`,
--- `doc/guides/internal/*.md` and a program's own `cmd/<name>/doc/guides/*.md`, never a markdown file anywhere else
--- in the tree. [`doc/design.md`] and [`doc/writing.md`] are prose with no examples and stay out of scope on purpose.
local function is_doc_guide(file: string): boolean
  return file:match("^doc/guides/[^/]+%.md$") ~= nil or file:match("^doc/guides/internal/[^/]+%.md$") ~= nil or
    file:match("^cmd/[^/]+/doc/guides/[^/]+%.md$") ~= nil
end

--- The walk's predicates take the entry's bare name second, so checking whether an entry is hidden is a one-byte
--- comparison. The top-level rules run on the top-level component alone.
function identity.skip_input(entry: string, name: string): boolean
  if name:sub(1, 1) == "." then
    return true
  end
  local first = identity.first_of(entry)
  if first == "doc" then
    if entry == "doc" or entry == "doc/guides" or entry == "doc/guides/internal" then
      return false
    end
    return not is_doc_guide(entry)
  end
  return not_input[first] == true
end

function identity.skip_in_own_tree(entry: string, name: string): boolean
  local first = identity.first_of(entry)
  -- `.github/` is walked, for `scanned` alone: its workflows, actions
  -- and scripts carry TODOs the build never reads. Hidden names under
  -- it are skipped like any other.
  if first == ".github" then
    return entry ~= first and name:sub(1, 1) == "."
  end
  if name:sub(1, 1) == "." then
    return true
  end
  if first == "vendor" then
    return not is_vendor_pin(entry)
  end
  if tool_trees[first] == true or tool_files[entry] == true or tool_dirs[entry] == true then
    return false
  end
  -- The rest of `bin/` is walked too, for `scanned`: its scripts carry
  -- TODOs the build otherwise never reads.
  if tool_dirs[first] == true and entry:find("/", #first + 2, true) == nil then
    return false
  end
  return identity.skip_input(entry, name)
end

--- Returns true if `file` is a static asset ([`cosmic.layout`]'s `static`), under `static/` or a program's
--- `cmd/<name>/static/` ([`analysis_schema.static_asset`]). The project carries a static asset verbatim, whatever its
--- extension, and never as a module.
function identity.is_static(file: string): boolean
  return analysis_schema.static_asset(file) ~= nil
end

--- The maximum number of bytes of a static asset that the build embeds. The cost is memory at run time, when an
--- embedded file is read whole.
local static_limit <const> = 16 * 1024 * 1024

--- The longest path of a static asset, relative to its `static/`.
local static_path_limit <const> = 255

--- Returns the reason why `file`, a static asset of `size` bytes, cannot be carried, or nil if it can. A file is
--- refused if it is too large, its path is too long, or its name needs escaping in every URL and tag the app writes
--- (a control byte, `\`, `%`, `?` or `#`). The reason starts with the file's own path.
function identity.static_refusal(file: string, size: integer): string?
  local asset = analysis_schema.static_asset(file)
  local name = if asset ~= nil then asset.path else file end
  if size > static_limit then
    return ("%s: %d MiB is past the %d MiB limit for an embedded asset; serve it from disk " ..
      "or object storage"):format(file, (size + 1048575) // 1048576, static_limit // 1048576)
  end
  if name:find("[\0-\31\127\\%%?#]") then
    return file .. ": the name holds a control byte, a backslash or one of % ? #, which " ..
      "every URL and tag that names it would have to escape; rename it"
  end
  if #name > static_path_limit then
    return ("%s: the path is %s, past the %d-byte limit for an asset"):format(
      file, String.counted(#name, "byte"), static_path_limit)
  end
  return nil
end

--- Returns true if `file`, found by the walk, is consumed by the build: Teal source and declarations, a template, a
--- doc guide or a static asset. [`internal.build.work`] adds generated header inputs. Returns false for anything
--- under the trees the tool alone is made of and for the declarations of the checker's globals
--- (`global_declarations`).
function identity.is_input(file: string, own_tree: boolean): boolean
  local first = identity.first_of(file)
  if not_input[first] == true or (own_tree and global_declarations[file] == true) then
    return false
  end
  if identity.is_static(file) then
    return true
  end
  if String.ends_with(file, ".tl") or String.ends_with(file, ".tmpl") then
    return true
  end
  if first == "doc" or first == "cmd" then
    return is_doc_guide(file)
  end
  return false
end

--- Returns true if `file`, a path in cosmic's own tree, is built by the tree but never part of the tool. This covers
--- a file at the root (a scratch script) or under `cmd/` outside `cmd/cosmic/` (another program's app). Static assets
--- are excluded: the tool's payload carries them wherever they sit. An edit to such a file does not rebuild the tool,
--- and a checker refusal on it does not keep the tool from being written ([`internal.build.refusals`]). The root is
--- open to every importer ([`lang.positions`]), so a carried module may still require a root module. The tool's
--- carried database refuses that ([`internal.build.writer`]'s `apart_required`).
function identity.apart_from_tool(file: string): boolean
  if identity.is_static(file) then return false end
  if file:find("/", 1, true) == nil then return true end
  return file:sub(1, 4) == "cmd/" and file:sub(1, 11) ~= "cmd/cosmic/"
end

identity.tool_main = "cmd.cosmic.main"

--- Returns [`identity.apart_from_tool`] as an SQL condition on the path `column`, for a statement over a projection's
--- modules.
function identity.apart_from_tool_sql(column: string): string
  return "(" .. column .. " NOT GLOB '*/*' OR (" .. column .. " GLOB 'cmd/*' AND " .. column ..
    " NOT GLOB 'cmd/cosmic/*'))"
end

--- Returns true if `file` is a Teal or template file that the tool carries wherever it sits in the tree. This covers
--- every module the `inputs` view reads ([`lang.analysis_schema`]): Teal outside a `testdata/` directory and
--- templates, whose modules the tool carries like Teal's. [`is_tool`] has already left out tests. The tool carries
--- every module of the tree except its tests and examples ([`internal.build.writer`]'s `dropped_modules`), so
--- test/portable's are carried as much as internal/build/'s. A tree that holds none of the tool's C still moves
--- `boot_hash` when one of its modules changes. An example outside the tool trees is taken too, like an example
--- inside them: a carried module may require it, and one more reboot costs less than a stale tool.
local function carried_teal(file: string, own_tree: boolean): boolean
  if not (String.ends_with(file, ".tl") or String.ends_with(file, ".tmpl")) or
      identity.is_static(file) or not identity.is_input(file, own_tree) then
    return false
  end
  return file:sub(1, 9) ~= "testdata/" and file:find("/testdata/", 1, true) == nil
end

--- Returns true if `file` is part of the tool in cosmic's own tree: a file under one of the tool's trees, one of its
--- named files, a module it carries from elsewhere ([`carried_teal`]), or a vendored tree's pin. A Teal test
--- (`*_test.tl`, the `inputs` view's `test` kind) is never part of the tool. No binary carries a test
--- ([`internal.build.writer`]'s `carried`), and in cosmic's own tree only a test may require a test
--- ([`lang.positions`]), so no test is carried for being required either. An edit to a test moves neither fingerprint
--- ([`identity.record_fingerprint`]) and never rebuilds the tool, though the test is still staged as an input. The
--- native host in `core/native/` is a program of its own around the wasm core, and no tool holds it.
function identity.is_tool(file: string, own_tree: boolean): boolean
  if not own_tree then
    return false
  end
  local first = identity.first_of(file)
  if first == "vendor" then
    return file:sub(-4) == "/PIN"
  end
  if String.ends_with(file, "_test.tl") or not_carried(file) or String.starts_with(file, "core/native/") or
      (identity.apart_from_tool(file) and tool_files[file] ~= true) then
    return false
  end
  return tool_trees[first] == true or tool_files[file] == true or
    carried_teal(file, own_tree)
end

--- The core's own C files (and its headers and Lua under core/). Of what the image hash holds
--- ([`identity.record_fingerprint`]), this is the part a C-only edit moves.
local core_sources <const> = "(path GLOB 'core/*' AND NOT path GLOB 'core/*.tl')"

--- Core C files that no byte of a projection passes through as it is written, listed by name up to the first dot
--- without any `_wuffs` suffix. These cover networks and TLS, child programs and the sandbox, program startup, and
--- parsers of formats the build does not write. Every other core C file counts as one that a projection's bytes pass
--- through: the SQLite bindings and the SQL functions they add, hashes and compressors, JSON and base64 decoders,
--- regular expressions, and the headers they share. A C-only edit to any of those other files moves
--- [`identity.writer_code`], so no projection is reused across it. An edit to a file listed here does not. A new file
--- counts until it is listed here, so forgetting to list a file costs time, never a stale projection.
local apart_from_projections <const>: {string} = {
  "assertions", "bigint", "boot", "cache_owner", "cache_owner_test", "chunks", "cipher", "coverage",
  "coverage_map", "coverage_map_empty", "csv", "delta", "dns", "entry", "environment", "environment_test", "exec_mdwe",
  "executable", "fault", "fields", "hook", "hpack", "html", "image", "lexer", "main", "namespace_calls", "portable",
  "process", "profile", "promises", "promises_calls", "protobuf", "sandbox", "sandbox_root", "sandbox_rules", "sign",
  "socket", "spawn", "startup", "startup_hook", "strnlen", "strnlen_test", "surface", "syscalls", "syscalls_basic", "syscalls_fs", "tags",
  "testing", "testing_checked", "tls", "trust", "watch", "xml",
}

--- Matches a row whose `path` (a core C file) is a file that a projection's bytes pass through.
local projection_core <const> = "(path NOT GLOB 'core/*.*' OR " ..
  "replace(substr(path, 6, instr(path, '.') - 6), '_wuffs', '') NOT IN ('" ..
  table.concat(apart_from_projections, "', '") .. "'))"

--- The rest of what the image hash holds beside the seed: how the core is built (build.zig, the zig pin) and laid
--- out, and the vendored trees' pins and patches (the SQLite and zstd whose bytes a projection holds).
local image_rest <const> = "path IN ('build.zig', 'internal/build/aws_lc.zig', 'internal/build/vendor_libs.zig', 'internal/build/wasm.zig', " ..
  "'build.zig.zon', 'bin/zig', 'bin/zig.pin', 'internal/build/artifact.tl', 'internal/build/launcher.tl', " ..
  "'internal/build/patch.tl', 'internal/build/tree.tl', 'internal/build/seed.txt', " ..
  "'internal/cosmic/artifact_layout.tl') OR " ..
  "path GLOB 'vendor/*/PIN' OR " ..
  "path GLOB 'patch/*'"

--- Returns the hash over the rows of `tool` that match `where`, in path order.
function identity.hash_over(db: Sqlite.Handle, where: string): string?, string
  local rows, trouble = db:rows(
    "SELECT lower(hex(sha256(group_concat(path || ' ' || sha256, char(10) " ..
      "ORDER BY path)))) FROM tool WHERE " .. where)
  if rows == nil then
    return nil, tostring(trouble)
  end
  local row = assert(rows[1], "a hash query returns one row")
  return row:text(1), ""
end

--- Returns true if the seed file `path` is part of the standard library. An edit to a standard library file does not
--- start a boot. Each such file is in the writer's identity ([`identity.writer_modules`]), so a tool rebuilt after an
--- edit to its code is unsettled and writes itself once more with the edited file at work. That produces the tool a
--- boot makes.
local function is_library(path: string): boolean
  return path:sub(1, 7) == "cosmic/" or path:sub(1, 16) == "internal/cosmic/"
end

--- Returns the compiler files that the seed compiles, as listed one per line in [`internal/build/seed.txt`] under
--- `root`, except standard library files ([`is_library`]). Returns an empty list in a tree with no seed list (a
--- project tree), whose tool uses the compiler it was given.
local function seed_paths(root: string): {string}?, string
  local path = root .. "/internal/build/seed.txt"
  local present_status, missing = Fs.status(path)
  if present_status == nil then return nil, "seed list: " .. tostring(missing) end
  local present = present_status.exists
  if not present then return {}, "" end
  local listed, trouble = Fs.read(path)
  if listed == nil then return nil, "seed list: " .. tostring(trouble) end
  local paths: mut {string} = {}
  for line in listed:gmatch("[^\n]+") do
    if not is_library(line) then paths[#paths + 1] = line end
  end
  return paths, ""
end

--- Returns the hash of a seed file's code text ([`internal.build.code_text`]), cached in `lexed_code` by the hash of
--- its bytes, like a module's hash. Without this cache, each stage would lex every seed file, taking about half a
--- second.
local function seed_code_hash(db: Database, bytes: string, path: string): string
  local by = CodeHash.lexed_by()
  local key = "seed " .. Hash.hex_sha256(bytes)
  if by ~= nil then
    local rows, _ = db:rows("SELECT code_hash FROM lexed_code WHERE source_hash = ?1 AND by = ?2", { text(key), text(by) })
    local row = if rows ~= nil then rows[1] else nil end
    if row ~= nil then return row:text(1) end
  end
  local made = CodeHash.text_hash(bytes, path)
  if by ~= nil then
    -- This is only a cache, so a read-only database keeps no entry and loses nothing. No walk asks what a seed row
    -- requires.
    local _, _ = db:run("INSERT OR REPLACE INTO lexed_code (source_hash, by, code_hash, requires) VALUES (?1, ?2, ?3, '')",
      { text(key), text(by), text(made) })
  end
  return made
end

--- Computes and records the tool's fingerprints over `tool` (which holds no tests; see [`is_tool`]): `boot` over
--- every row, and `image` over what the C core is built from. The `image` fingerprint covers `core/` except the Teal
--- files beside its C (no core is built from them), the zig build and wrapper, every vendored tree's pin and patches,
--- and [`internal/build/patch.tl`], which applies those patches. Only `bin/zig build boot` applies a patch record to
--- a pin, so a change under `patch/*` or to [`internal/build/patch.tl`] needs a boot. A change to
--- [`internal.build.tree`] also needs a boot. It decides which tree a tool is built from based on what the tool
--- records, and a rebuild by a tool that decided otherwise writes a tool that records the wrong thing. The bridge,
--- core/bridge.lua, is under `core/` and is therefore in `image`. [`internal/build/launcher.tl`] also belongs to the
--- retained portable prefix: a database-only rebuild reuses its existing shell bytes. [`internal/build/artifact.tl`]
--- and [`internal/cosmic/artifact_layout.tl`] lay the artifact out, and a rebuild uses the running tool's own copies,
--- so an edit to either also needs a boot.
---
--- The seed ([`internal/build/seed.txt`] and each compiler file it lists) is in `image` too. A boot compiles the
--- tool's carried compiler from those files alone (core/bridge.lua's `bootstrap`), and a rebuild by the running tool
--- carries its own compiler on, so an edit to a seed compiler file (lang/check/init.tl, for example) produces a tool
--- that only a boot makes. The seed's standard library files are excluded ([`is_library`]). `check-islands`
--- (internal/ci/islands.tl) checks that the pinned release still compiles them.
---
--- Writes both fingerprints into `meta` for the projection to carry into the binary. That is how a binary knows what
--- it was built from, so a project reads them instead of computing them. Also writes `built_from`, the root the
--- binary is built from ([`internal.build.tree`]'s `built_from`). Only a boot or a rebuild, the acts that write a
--- tool, record it. Returns the written fingerprint. [`identity.recorded_boot_hash`] reads it back.
function identity.record_fingerprint(db: Database, root: string): identity.Fingerprint?, string
  local boot, boot_trouble = identity.hash_over(db, "1")
  if boot == nil then
    return nil, boot_trouble
  end
  local seed, seed_trouble = seed_paths(root)
  if seed == nil then
    return nil, seed_trouble
  end
  local image, image_trouble = identity.hash_over(db, core_sources .. " OR " .. image_rest)
  if image == nil then
    return nil, image_trouble
  end
  -- Hash each seed file by its code text ([`internal.build.code_text`]), not its bytes: an edit to a comment in a
  -- seed file moves no fingerprint, so it does not boot the tool.
  local lines: mut {string} = {}
  for _, path in ipairs(seed) do
    local rows, rows_trouble = db:rows("SELECT data FROM files WHERE path = ?1", { text(path) })
    if rows == nil then
      return nil, tostring(rows_trouble)
    end
    local row = rows[1]
    if row == nil then
      lines[#lines + 1] = path .. " missing"
    else
      lines[#lines + 1] = path .. " " .. seed_code_hash(db, row:blob(1), path)
    end
  end
  local seeded = table.concat(lines, "\n")
  if seeded ~= "" then seeded = "\n" .. seeded end
  image = Hash.hex_sha256(image .. seeded)
  local built_from, built_trouble = tree.built_from(root)
  if built_from == nil then
    return nil, built_trouble
  end
  local fingerprints: {MetaRow} = { { key = "boot_hash", value = boot }, { key = "image_hash", value = image },
    { key = "built_from", value = built_from } }
  for _, pair in ipairs(fingerprints) do
    local ok, why = db:run(
      "INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2)",
      { text(pair.key), text(pair.value) })
    if not ok then
      return nil, tostring(why)
    end
  end
  return { boot = boot, image = image }, ""
end

--- Returns the `boot` fingerprint that [`identity.record_fingerprint`] wrote into `meta` at the last stage, read back
--- rather than recomputed. Use this when you only want to know whether the running tool still matches the tree
--- (paired with [`internal.build.work.tool_moved`] to know the `tool` table is accurate), without restaging anything.
--- Returns `nil, ""` if the database holds no such row yet, such as a fresh build directory or a directory nothing
--- has staged for.
function identity.recorded_boot_hash(db: Sqlite.Handle): string?, string
  local rows, trouble = db:rows(
    "SELECT value FROM meta WHERE key = 'boot_hash'")
  if rows == nil then
    return nil, tostring(trouble)
  end
  if #rows == 0 then
    return nil, ""
  end
  -- Read on a file whose tables are not held to the schema: the value may be of any type.
  return rows[1]:as_text(1), ""
end

--- The pins and declarations of the compiler's basis, as one text: Lua's pin, the declarations the checker types a
--- program against ([`lang/prelude.d.tl`], [`lang/stdlib.d.tl`]), and Lua's patches. This is the whole of
--- `runtime_basis`, which the identity of the code that compiles holds ([`internal.build.code_identity`]).
---
--- [`internal/ci/cosmic-driver.pin`], which names the release that seeds a boot, is excluded. A boot loads the seed's
--- source compiled twice (core/bridge.lua's `bootstrap`), and the compiler it carries is the second stage, a function
--- of that source alone, so no release's emitter is part of it.
local pins <const> =
  "coalesce((SELECT group_concat(path || ' ' || sha256, char(10) " ..
  "ORDER BY path) FROM tool WHERE path = 'vendor/lua/PIN' " ..
  "OR path IN ('lang/prelude.d.tl', 'lang/stdlib.d.tl') OR path GLOB 'patch/lua/*'), '')"

--- What `lexed_code` keeps of a source.
local record Lexed
  code_hash: string
  requires: string
end

--- Returns the hash of the code text ([`CodeHash.text_hash`]) for each name in `names` that the tree holds, keyed by
--- name. Each name maps to one file: no tool is built from a tree that holds both a module and a declaration of the
--- same name.
---
--- Each module's hash and what the module requires ([`CodeHash.staged`]) are cached in `lexed_code` by its source
--- hash and the key of the tool whose lexer produced the hash ([`CodeHash.lexed_by`]), so a build of an unchanged
--- tree lexes nothing. Writing new hashes drops rows that no staged source holds.
local function hashed_code(db: Database, names: {string}): {string:string}?, string
  local slots: mut {string} = {}
  local by = CodeHash.lexed_by()
  local values: mut {Sqlite.Value} = { text(by or "") }
  for index, name in ipairs(names) do
    slots[#slots + 1] = "?" .. tostring(index + 1)
    values[#values + 1] = text(name)
  end
  -- A source is read only if no code hash is kept for it.
  local rows, trouble = db:rows("SELECT i.path, i.file, i.source_hash, coalesce(c.code_hash, ''), " ..
      "CASE WHEN c.code_hash IS NULL THEN i.source END FROM inputs i " ..
      "LEFT JOIN lexed_code c ON c.source_hash = i.source_hash AND c.by = ?1 WHERE i.path IN (" ..
      table.concat(slots, ", ") .. ") ORDER BY i.path, i.file", values)
  if rows == nil then
    return nil, tostring(trouble)
  end
  local hashes: mut {string:string} = {}
  local found: mut {string:Lexed} = {}
  local missed = false
  for _, row in ipairs(rows) do
    local file, source_hash = row:text(2), row:text(3)
    local code_hash = row:text(4)
    if code_hash == "" then
      local source = row:text(5)
      code_hash = CodeHash.text_hash(source, file)
      found[source_hash] = { code_hash = code_hash, requires = table.concat(CodeText.requires(source, file) or {}, "\n") }
      missed = true
    end
    hashes[row:text(1)] = code_hash
  end
  if by ~= nil and missed then
    -- This is only a cache: a database held by another process or opened read-only caches nothing and loses nothing.
    -- A failed write rolls back to the savepoint, leaving no partial write and touching nothing else of the caller's.
    local began, begin_trouble = db:exec("SAVEPOINT lexed_code")
    if not began then
      return nil, tostring(begin_trouble)
    end
    -- Drop rows from another lexer, rows for sources no input holds, and rows for seed file bytes no staged file
    -- holds. Otherwise an edit leaves its old source's row behind, and a long-lived checkout would keep them all.
    local kept, _ = db:run("DELETE FROM lexed_code WHERE by <> ?1 OR (source_hash NOT LIKE 'seed %' AND " ..
        "source_hash NOT IN (SELECT source_hash FROM inputs)) OR (source_hash LIKE 'seed %' AND " ..
        "source_hash NOT IN (SELECT 'seed ' || sha256 FROM files))", { text(by) })
    for source_hash, one in pairs(found) do
      if kept then
        kept, _ = db:run("INSERT OR REPLACE INTO lexed_code (source_hash, by, code_hash, requires) VALUES (?1, ?2, ?3, ?4)",
          { text(source_hash), text(by), text(one.code_hash), text(one.requires) })
      end
    end
    if not kept then
      local _, _ = db:exec("ROLLBACK TO lexed_code")
    end
    local released, release_trouble = db:exec("RELEASE lexed_code")
    if not released then
      return nil, tostring(release_trouble)
    end
  end
  return hashes, ""
end

--- The single `require` walk that the identities use ([`internal.build.code_walk`]'s `walk`).
local reach = CodeWalk.walk

--- The starting modules for the writer's identity ([`identity.writer_modules`]): the modules that determine a
--- projection's bytes besides the rows it is filled from. Each row is already in the projection's signature by value
--- or key ([`internal.build.writer`]'s `signature_sql`). These roots are internal.build.writer, which fills and
--- vacuums the projection, and this module, which computes the fingerprint and the identities carried in `meta`. A
--- tool rebuilt by a stale tool carries the values that the stale tool's code computed. Including this module in the
--- writer's identity is what distinguishes that tool from a tool written by the tree's code
--- ([`internal.build.reboot`]'s `unsettled`).
local writer_roots <const>: {string} = { "internal.build.writer", "internal.build.identity" }

--- Modules required by a writer root that the writer's identity excludes, mapped to why each does not affect a
--- projection's bytes besides its rows. Only direct requires from a root are excluded: if another module in the
--- writer's identity requires one of these modules, it is still included.
local writer_left_out <const>: {string:string} = {
  ["internal.build.importer"] = "internal.build.writer requires it for its `Result` type alone " ..
    "(`local type`), which `requires` still records; what its " ..
    "compiles and parses store reaches a projection as rows the code " ..
    "that compiles keys",
  ["internal.build.work"] = "internal.build.writer uses its transaction lifecycle; staging, scans " ..
    "and history do not decide projection bytes beside the staged rows",
}

--- Returns the sorted list of modules in the writer's identity, using `requires` to look up each module's
--- dependencies. It includes every module reachable by `require` from `writer_roots` except direct requires of a root
--- listed in `writer_left_out`. Standard library modules are included, down to [`cosmic.sqlite`], which vacuums a
--- projection, and the codec that decodes the CA roots into the projection. internal/build/importer_test.tl's
--- `test_the_writer_modules_are_closed_under_require` checks that `writer_left_out` matches the roots' requires.
function identity.writer_modules(requires: CodeWalk.Requires): ({string}) | (nil, Failure)
  local roots: mut {string:boolean} = {}
  for _, name in ipairs(writer_roots) do
    roots[name] = true
  end
  return reach(writer_roots, requires, function(name: string, next_name: string): boolean
    return roots[name] == true and writer_left_out[next_name] ~= nil
  end)
end

--- The core image's hash, which the writer's and the stamping code's identities hold: its SQLite writes a projection's
--- bytes.
local image <const> = "coalesce((SELECT value FROM meta WHERE key = 'image_hash'), '')"

--- One identity [`identity.record_identities`] records ([`Identities`]): the modules it holds, each by its code text
--- ([`CodeHash.identity`]), then `extra`, an SQL expression.
local record Recorded
  key: string
  modules: function(requires: CodeWalk.Requires): ({string}) | (nil, Failure)
  extra: string
end

--- The recorded code identities. The writer's identity includes the core image because its SQLite writes the
--- projection bytes, and the stamping code's identity ([`internal.build.stamps`] and everything it requires) includes
--- the core image as well. An edit to a module outside the writer's identity (such as lang.todo_scan or the analyzer)
--- writes the same projection from the same rows, so it does not change any signature.
local recorded <const>: {Recorded} = {
  { key = "writer", modules = identity.writer_modules, extra = image },
  -- TODO: name the stamping code by only the modules that compute a stamp, once test_key.harness and
  -- importer.analyzer_identity live in modules that require only what they run. Today the stamping code's identity
  -- includes everything internal.build.stamps requires, so editing any of those modules makes the rebuilt tool
  -- rewrite its database.
  { key = "stamper", modules = function(requires: CodeWalk.Requires): ({string}) | (nil, Failure)
    return reach({ "internal.build.stamps" }, requires)
  end, extra = image },
}

--- Returns the sorted list of modules in the [`Identities`] entry named `key` (writer or stamper), using `requires`
--- to look up each module's dependencies. Returns nil and a failure if the walk fails. Raises for any other key.
function identity.modules(key: string, requires: CodeWalk.Requires): ({string}) | (nil, Failure)
  for _, each in ipairs(recorded) do
    if each.key == key then return each.modules(requires) end
  end
  error("no identity is named " .. key, 2)
end

--- Computes and returns the identity `each` over the current working database without recording it.
local function identity_of(db: Database, each: Recorded, requires: CodeWalk.Requires): string?, string
  local names, trouble = each.modules(requires)
  if names == nil then
    return nil, tostring(trouble)
  end
  local hashes, hashes_trouble = hashed_code(db, names)
  if hashes == nil then
    return nil, hashes_trouble
  end
  local tail, tail_trouble = db:rows("SELECT " .. each.extra)
  if tail == nil then
    return nil, tostring(tail_trouble)
  end
  local function hash(name: string): string?, string return hashes[name], "" end
  return CodeHash.identity({ names = names, hash = hash,
    tail = assert(tail[1], "a select of one expression returns one row"):text(1) })
end

--- Returns the identity of the tree's link-finding code without recording it: the [`CodeHash.identity`] of each
--- module reachable by `require` from [`internal.build.link_files`] ([`internal.build.code_walk`]'s `links`), hashed
--- from staged sources via [`CodeHash.staged`] just as the binary hashes carried code ([`CodeHash.carried`]).
---
--- A tool computes this same identity from the code it carries ([`internal.build.work`]'s `links_finder`), so a boot
--- running the tree's own code uses this function instead. An edit to the core's C or another module does not re-read
--- file links, and neither does the next tool if the tree's link-finding code is unchanged.
function identity.links_code(db: Database): string?, string
  local staged = CodeHash.staged(db)
  local names, trouble = CodeWalk.reach(CodeWalk.links, staged.requires)
  if names == nil then
    return nil, tostring(trouble)
  end
  return CodeHash.identity({ names = names, hash = CodeHash.of(staged.source) })
end

--- Returns a copy of `writer_left_out`, which internal/build/importer_test.tl checks against the roots' requires.
function identity.writer_left_out(): {string:string}
  local copy: mut {string:string} = {}
  for name, why in pairs(writer_left_out) do
    copy[name] = why
  end
  return copy
end

--- Returns the hash of every tool file that affects a projection besides its rows, excluding most of the core's own
--- C. This hashes `tool` (the Teal of the writer and checker, the core build, the vendored pins and patches, and the
--- bill of materials records) without `core_sources`, plus the core C that a projection's bytes pass through
--- (`projection_core`). Two writes with the same code identity differ at most in core C that writes no byte of a
--- projection ([`internal.build.writer`]'s `usable_base`). Returns nil and an error message if the hash cannot be
--- computed.
function identity.writer_code(db: Database): string?, string
  return identity.hash_over(db, "NOT " .. core_sources .. " OR " .. projection_core)
end

--- Returns the runtime basis ([`Identities.runtime_basis`]) over the current working database without recording it:
--- the hash of Lua's pin, Lua's patches, and the declarations the checker types a program with.
function identity.runtime_basis(db: Database): string?, string
  local rows, trouble = db:rows("SELECT lower(hex(sha256(" .. pins .. ")))")
  if rows == nil then
    return nil, tostring(trouble)
  end
  return assert(rows[1], "a hash query returns one row"):text(1), ""
end

--- Computes the identities over the tree, writes them into `meta` for the projections to carry, and returns them. See
--- [`Identities`] for what each identity covers. A module generated from a template or a C header is reached by the
--- walks only after [`internal.build.importer.derive`] has created it.
function identity.record_identities(db: Database): identity.Identities?, string
  local requires = CodeHash.staged(db).requires
  local found: mut {string:string} = {}
  local rows: mut {MetaRow} = {}
  for _, each in ipairs(recorded) do
    local value, trouble = identity_of(db, each, requires)
    if value == nil then
      return nil, trouble
    end
    found[each.key] = value
    rows[#rows + 1] = { key = each.key, value = value }
  end
  local basis, basis_trouble = identity.runtime_basis(db)
  if basis == nil then
    return nil, basis_trouble
  end
  rows[#rows + 1] = { key = "runtime_basis", value = basis }
  for _, row in ipairs(rows) do
    local ok, why = db:run(
      "INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2)",
      { text(row.key), text(row.value) })
    if not ok then
      return nil, tostring(why)
    end
  end
  return {
    runtime_basis = basis,
    writer = found["writer"]!,
    stamper = found["stamper"]!,
  }, ""
end

return identity
