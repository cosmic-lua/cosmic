--- The tool's input policy, fingerprints and semantic identities.
--- These read the staged rows; [`internal.build.work`] owns how they are staged.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local analysis_schema = require("internal.build.analysis_schema")
local bind = require("internal.build.bind")
local CodeHash = require("internal.build.code_hash")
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

  --- What a compile and a verdict are functions of, beyond their own
  --- inputs. All three are computed over the tree being built and carried
  --- by its portable projection, so a tool always names what it actually
  --- is.
  ---
  --- `compiler` is what turns source into bytecode: the build's own
  --- modules a compile or a parse runs to decide what it stores
  --- ([`identity.compiler_identity`]), among them [`internal.build.withheld`], which names
  --- the globals the checker is stripped of, the declarations of the
  --- Lua standard library the new checker types a program with
  --- (lang/prelude.d.tl, lang/stdlib.d.tl), and the pins and patches
  --- Lua is built from. The checker's own source (`lang/`) is not in it:
  --- a compile is keyed by the code that reads ([`internal.build.code_identity`]'s
  --- `coded`) and a parse by the analyzer's modules ([`internal.build.importer`]'s
  --- `analyzer_identity`), each of which holds the modules of `lang/` it runs.
  --- The rest of the standard library the importer runs on is plumbing,
  --- not transformation (a bug there breaks the build loudly rather than
  --- changing bytecode quietly), and is left out, as is the rest of the
  --- build. That keeps an edit to either from recompiling everything.
  ---
  --- `runtime_basis` is the host-independent hash of the same pins, patches
  --- and checker source. Portable startup combines it with the validated target,
  --- configuration and exact raw-core digest.
  ---
  --- `writer` is what turns compiled rows into a projection: internal.build.writer,
  --- this module and what they require ([`identity.writer_modules`], less
  --- `writer_left_out`, the standard library's included), and the core
  --- image, down to the SQLite that vacuums it and the codec that decodes
  --- the CA roots into it. A projection is signed with the identity of the
  --- writer that wrote it ([`internal.build.writer`]), so a tool whose writer has not
  --- moved writes the same bytes as the tree's own, and one whose writer
  --- has is told apart.
  ---
  --- `stamper` is the code that works out the stamps a tool's database
  --- carries ([`internal.build.stamps`]): that module and everything it requires
  --- ([`identity.stamper_modules`]), each by its code text, and the core
  --- image. A tool writes stamps into the database of a tree only where the
  --- tree's stamping code is its own by this identity, so an edit to a
  --- comment in it has no rebuilt tool write its database again.
  record Identities
    compiler: string
    runtime_basis: string
    writer: string
    stamper: string
    linker: string
  end

  --- What names the lexer this process runs, which the code hashes `code_hashes` keeps are of: the image hash of the
  --- tool and the hash of its internal.build.code_text, or nil where none is carried (a boot, a test's worker), which keeps
  --- none. A test sets it to reach the cache.
  mut lexed_by: function(): string?
end

local text = bind.text

--- What is never an input: `o`, the checkout-local build directory
--- older tools wrote, which a checkout may still hold, stale; the upstream
--- sources and the records that patch them, prose, and anything
--- hidden. `doc` is handled on its own: almost all of it is prose with
--- no examples, but a guide (`doc/guides/*.md`, `doc/guides/internal/*.md`) is where doc/writing.md's
--- grammar applies, and the build has to see those files to run
--- [`internal.build.doctest`] over them. In cosmic's own tree the patches, the
--- vendor pins and the zig wrapper are walked after all, as inputs to
--- the tool rather than to the build, and `.github/` for the TODOs
--- alone, never as an input even where it holds Teal.
local not_input: {string:boolean} = {
  ["o"] = true,
  ["vendor"] = true,
  ["patch"] = true,
  ["bin"] = true,
  [".github"] = true,
}

--- The trees and files the tool is made of, in cosmic's own tree,
--- beside the Teal it carries from anywhere else in the tree
--- ([`carried_teal`]).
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

--- The files of cosmic's own tree that the tool carries as text for the new checker's globals ([`internal.build.checker_declarations`])
--- and that no module is: they declare globals, and the fork, which compiles every declaration file of the tree, reads
--- Teal and not the new grammar they are written in.
local global_declarations: {string:boolean} = {
  ["lang/prelude.d.tl"] = true,
  ["lang/stdlib.d.tl"] = true,
}

--- The directory the `bin/` files above sit in, walked for them and,
--- one level deep, for the TODOs its other scripts hold.
local tool_dirs: {string:boolean} = {
  ["bin"] = true,
}

--- Directories of cosmic's own tree whose modules the tree builds, checks
--- and tests but the tool never carries: `ci/`, the CI driver, which runs
--- on the release ci/cosmic-driver.pin names from a copy of `ci/` alone
--- (.github/scripts/cosmic-driver.sh), never as part of the tool. So an
--- edit under `ci/` moves no fingerprint and rebuilds no tool.
local not_carried: {string:boolean} = {
  ["ci"] = true,
}

--- The directory, from the root, that `file`, a path in cosmic's own tree,
--- runs alone from a copy of (`ci/` for a file under it, a directory
--- [`not_carried`] names), or nil where it runs as part of the tree. A
--- link there may name only what that copy holds.
function identity.runs_apart(file: string): string?
  local first = identity.first_of(file)
  if first ~= file and not_carried[first] == true then return first .. "/" end
  return nil
end

--- Whether `file`, a path in cosmic's own tree, is a fixture of the CI
--- driver: a test under `ci/fixtures/`, which the tree builds and checks
--- as a module of its own but runs only in the fixture project the driver
--- places it in ([`ci.orchestration.fixture_project`]), where the
--- variables it reads are set. So `cosmic test` in the tree never runs one.
function identity.is_driver_fixture(file: string): boolean
  return file:sub(1, #"ci/fixtures/") == "ci/fixtures/"
end

--- The top-level directory an entry sits under, or the entry itself
--- at the top. A plain find, since this runs for every entry walked.
function identity.first_of(entry: string): string
  local slash = entry:find("/", 1, true)
  if slash == nil then
    return entry
  end
  return entry:sub(1, slash - 1)
end

--- Whether an entry under `vendor/` is one tree's pin, or the tree's
--- own directory on the way to it.
local function is_vendor_pin(entry: string): boolean
  local second = entry:find("/", 8, true)
  if second == nil then
    return true
  end
  return entry:sub(second) == "/PIN"
end

--- Whether `file` is a doc this tree extracts runnable examples from --
--- exactly `doc/guides/*.md`, `doc/guides/internal/*.md` and a program's
--- own `cmd/<name>/doc/guides/*.md`, never a markdown file anywhere else in
--- the tree ([`doc/design.md`], [`doc/roadmap.md`], and [`doc/writing.md`]
--- are prose with no examples, and stay out of scope on purpose).
local function is_doc_guide(file: string): boolean
  return file:match("^doc/guides/[^/]+%.md$") ~= nil or file:match("^doc/guides/internal/[^/]+%.md$") ~= nil or
    file:match("^cmd/[^/]+/doc/guides/[^/]+%.md$") ~= nil
end

--- The walk's predicates take the entry's bare name second, so what
--- is hidden is one byte compare, and the top-level rules run on the
--- top-level component alone.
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
  -- A stale ci/o, from when ci/ was a tree of its own, is a build directory, not input.
  if not_carried[first] == true and entry == first .. "/o" then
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

--- Whether `file` is a static asset ([`cosmic.layout`]'s `static`), under
--- `static/` or a program's `cmd/<name>/static/`
--- ([`analysis_schema.static_asset`]): an asset the project carries
--- verbatim, whatever its extension, never a module.
function identity.is_static(file: string): boolean
  return analysis_schema.static_asset(file) ~= nil
end

--- The most bytes of a static asset the build embeds: the cost is memory
--- at run time, where an embedded file is read whole.
local static_limit <const> = 16 * 1024 * 1024

--- The longest path of a static asset, relative to its `static/`.
local static_path_limit <const> = 255

--- Why `file`, a static asset of `size` bytes, cannot be carried,
--- or nil when it can: too big, a name that needs escaping in every URL
--- and tag the app writes (a control byte, `\`, `%`, `?` or `#`), or a
--- path too long. The reason leads with the file's own path.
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

--- Whether a file the walk found is one the build consumes: Teal
--- source and declarations, a template, a doc guide or a static asset. Generated header
--- inputs are added by [`internal.build.work`]. Never anything under the trees the tool alone
--- is made of, nor the declarations of the new checker's globals (`global_declarations`).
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

--- Whether `file`, a path in cosmic's own tree, is one the tool is never made of though the tree builds it: a file at the
--- root (a scratch script), or one under `cmd/` but outside `cmd/cosmic/` (another program's app), but a static asset,
--- which the tool's payload carries wherever it sits. So an edit to one rebuilds no tool, and one the checker refuses does
--- not keep the tool from being written ([`internal.build.refusals`]). The root is open to every importer
--- ([`internal.build.positions`]), so a carried module may require a root module all the same: the tool's carried database
--- refuses that ([`internal.build.writer`]'s `apart_required`).
function identity.apart_from_tool(file: string): boolean
  if identity.is_static(file) then return false end
  if file:find("/", 1, true) == nil then return true end
  return file:sub(1, 4) == "cmd/" and file:sub(1, 11) ~= "cmd/cosmic/"
end

identity.tool_main = "cmd.cosmic.main"

--- [`identity.apart_from_tool`] as an SQL condition on the path `column`, for a statement over a projection's modules.
function identity.apart_from_tool_sql(column: string): string
  return "(" .. column .. " NOT GLOB '*/*' OR (" .. column .. " GLOB 'cmd/*' AND " .. column ..
    " NOT GLOB 'cmd/cosmic/*'))"
end

--- Whether a Teal file is one the tool carries wherever it sits in the
--- tree: every module the `inputs` view reads ([`internal.build.analysis_schema`]:
--- Teal outside a `testdata/` directory, and a template, whose module
--- the tool carries as it does Teal's) except a test, which [`is_tool`]
--- has already left out. The tool carries every module of the tree but
--- its tests and examples ([`internal.build.writer`]'s `dropped_modules`), so
--- test/portable's are carried as much as internal/build/'s, and a
--- tree that holds none of the tool's C still moves `boot_hash` when one
--- of its modules does. An example outside the tool trees is taken too,
--- as one inside them is: a carried module may require it, and one more
--- reboot costs less than a stale tool.
local function carried_teal(file: string, own_tree: boolean): boolean
  if not (String.ends_with(file, ".tl") or String.ends_with(file, ".tmpl")) or
      identity.is_static(file) or not identity.is_input(file, own_tree) then
    return false
  end
  return file:sub(1, 9) ~= "testdata/" and file:find("/testdata/", 1, true) == nil
end

--- Whether a file is one the tool is made of, in cosmic's own tree: a
--- file under one of its trees, one of its named files, a module it
--- carries from elsewhere ([`carried_teal`]), or a vendored tree's pin. A
--- Teal test (`*_test.tl`, the `inputs` view's `test` kind) never is: no
--- binary carries a test ([`internal.build.writer`]'s `carried`), and in cosmic's
--- own tree only a test may require one ([`internal.build.positions`]), so none is
--- carried for being required either. So an edit to a test moves neither
--- fingerprint ([`identity.record_fingerprint`]) and never rebuilds the tool,
--- though the test is staged as an input all the same.
function identity.is_tool(file: string, own_tree: boolean): boolean
  if not own_tree then
    return false
  end
  local first = identity.first_of(file)
  if first == "vendor" then
    return file:sub(-4) == "/PIN"
  end
  if String.ends_with(file, "_test.tl") or not_carried[first] == true or
      (identity.apart_from_tool(file) and tool_files[file] ~= true) then
    return false
  end
  return tool_trees[first] == true or tool_files[file] == true or
    carried_teal(file, own_tree)
end

--- The files of the core's own C (and its headers and Lua under core/): of what the image hash holds
--- ([`identity.record_fingerprint`]), the part a C-only edit moves.
local core_sources <const> = "(path GLOB 'core/*' AND NOT path GLOB 'core/*.tl')"

--- The files of the core's own C through which a projection's bytes pass as it is written: its SQLite bindings and the SQL
--- functions they add (`deflate`, `sha256`, the vector functions), the hashes, the compressors, and the decoders the
--- rows of the CA roots and revocations are parsed with (JSON, base64), and the store and regular expressions the
--- writer's modules call, with what they include that holds code (regex.c's tables of Unicode, the inline helpers of
--- bytes.h, chars.h, guard.h and text.h). A C-only edit to one of them moves [`identity.writer_code`] and the links'
--- code identity (`links_image`), so no projection is reused and no link stays resolved across it; an edit to any other
--- core C file does not.
local projection_core <const> = "path IN (" ..
  "'core/compress.c', 'core/compress.h', 'core/crypto.c', 'core/crypto.h', 'core/hash.c', 'core/hash.h', " ..
  "'core/json.c', 'core/json.h', 'core/regex.c', 'core/regex.h', 'core/regex_unicode.c', " ..
  "'core/simd_text.cpp', 'core/simd_text.h', 'core/bytes.h', 'core/chars.h', 'core/guard.h', 'core/text.h', " ..
  "'core/sqlite.c', 'core/sqlite.h', 'core/store.c', 'core/store.h', 'core/vector.c', 'core/vector.h', " ..
  "'core/vfs.c', 'core/vfs.h')"

--- The row of `meta` [`identity.record_fingerprint`] writes beside `image_hash`: the same hash with the core's own C
--- narrowed to `projection_core`, which the links' code identity ([`Identities.linker`]) holds in place of the image's.
--- Resolving a link runs no core C but that a projection's bytes pass through (the store, SQLite, the regular expressions
--- and decoders), so a C-only edit to any other core file keeps the links resolved ([`internal.build.link_index`]'s memo)
--- where it moves the image. It is the working database's alone: no projection carries it.
local links_image <const> = "links_image"

--- The rest of what the image hash holds beside the seed: how the core is built (build.zig, the zig pin) and laid out,
--- and the vendored trees' pins and patches -- the SQLite, zlib and zstd whose bytes a projection holds.
local image_rest <const> = "path IN ('build.zig', 'internal/build/aws_lc.zig', 'build.zig.zon', " ..
  "'bin/zig', 'bin/zig.pin', 'internal/build/artifact.tl', 'internal/build/launcher.tl', " ..
  "'internal/build/patch.tl', 'internal/build/tree.tl', 'internal/build/seed.txt') OR " ..
  "path GLOB 'vendor/*/PIN' OR " ..
  "path GLOB 'patch/*'"

--- The hash over some of the rows of `tool`, in path order.
function identity.hash_over(db: Sqlite.Handle, where: string): string?, string
  local rows, trouble = db:rows(
    "SELECT lower(hex(sha256(group_concat(path || ' ' || sha256, char(10) " ..
      "ORDER BY path)))) FROM tool WHERE " .. where)
  if rows == nil then
    return nil, tostring(trouble)
  end
  local row = assert(rows[1], "a hash query answers one row")
  return row:text(1), ""
end

--- The files the seed compiles, as [`internal/build/seed.txt`] under `root` lists them, one to a line; none in a tree that has no
--- seed list (a project's), whose tool's compiler is the one it was given.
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
    paths[#paths + 1] = line
  end
  return paths, ""
end

--- The hash of a seed file's code text ([`internal.build.code_text`]), kept in `code_hashes` by the hash of its bytes as hash_of
--- keeps a module's: a stage lexed every seed file each time, some half a second.
local function seed_code_hash(db: Database, bytes: string, path: string): string
  local by = identity.lexed_by()
  local key = "seed " .. Hash.hex_sha256(bytes)
  if by ~= nil then
    local rows, _ = db:rows("SELECT code_hash FROM code_hashes WHERE source_hash = ?1 AND by = ?2", { text(key), text(by) })
    local row = if rows ~= nil then rows[1] else nil end
    if row ~= nil then return row:text(1) end
  end
  local made = CodeHash.text_hash(bytes, path)
  if by ~= nil then
    -- A cache: a database opened to be read keeps none and loses nothing.
    local _, _ = db:run("INSERT OR REPLACE INTO code_hashes (source_hash, by, code_hash) VALUES (?1, ?2, ?3)",
      { text(key), text(by), text(made) })
  end
  return made
end

--- The tool's fingerprints, over `tool` (which holds no test: see
--- [`is_tool`]): `boot` over every row, and `image` over what the C core
--- is built from. That is `core/` but the Teal beside its C (no core is
--- built from it), the zig build and wrapper, every vendored tree's pin
--- and patches, and [`internal/build/patch.tl`], which applies them: only
--- `bin/zig build boot` applies a patch record to a pin, so a change under
--- `patch/*` or to the applier needs it too. So does a change to
--- [`internal.build.tree`], which decides from what a tool records which tree it
--- is built from: a rebuild by a tool that decided otherwise writes a
--- tool that records the wrong thing. The bridge, core/bridge.lua, is
--- under `core/` and so in it.
--- [`internal/build/launcher.tl`] also belongs to the retained portable prefix: a
--- database-only rebuild reuses its existing shell bytes. So does
--- [`internal/build/artifact.tl`], which lays the artifact out: a rebuild lays it
--- out with the running tool's own copy, so an edit to it boots too.
---
--- The seed ([`internal/build/seed.txt`] and each file it lists) is in it too: a boot compiles the compiler the tool carries from
--- those files alone (core/bridge.lua's `bootstrap`), and a rebuild by the running tool carries its own compiler on, so
--- an edit to one of them (lang/check/init.tl, say) is a tool that only a boot makes.
---
--- Both fingerprints are written into `meta` for the projection to carry
--- into the binary, which is how a binary knows what it was built from,
--- so a project reads them rather than computing any. So is
--- `built_from`, the root the binary is built from ([`internal.build.tree`]'s
--- `built_from`): only a boot or a rebuild, the acts that write a tool,
--- record it. Returns the fingerprint written;
--- [`identity.recorded_boot_hash`] reads it back.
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
  local links, links_trouble = identity.hash_over(db, "(" .. core_sources .. " AND " .. projection_core .. ") OR " ..
      image_rest)
  if links == nil then
    return nil, links_trouble
  end
  -- Each seed file by its code text ([`internal.build.code_text`]), not its bytes: an edit to a comment of one moves no
  -- fingerprint, so it does not boot the tool.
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
  links = Hash.hex_sha256(links .. seeded)
  local built_from, built_trouble = tree.built_from(root)
  if built_from == nil then
    return nil, built_trouble
  end
  local fingerprints: {MetaRow} = { { key = "boot_hash", value = boot }, { key = "image_hash", value = image },
    { key = links_image, value = links }, { key = "built_from", value = built_from } }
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

--- The `boot` fingerprint [`identity.record_fingerprint`] wrote into `meta` at
--- the last stage, read back rather than recomputed. It is for a caller
--- that only wants to know whether the tool it is running still matches
--- the tree (paired with [`internal.build.work.tool_moved`] to know the `tool` table is
--- accurate), not to restage anything itself. `nil, ""` when the
--- database holds no such row yet: a fresh build directory, or one nothing has
--- staged for.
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

--- The pins and declarations of the compiler's basis, as one text: the pin
--- of Lua, the declarations the new checker types a program against ([`lang/prelude.d.tl`], [`lang/stdlib.d.tl`]),
--- and Lua's patches. Part of the compiler's identity, and the whole of
--- `runtime_basis`. [`ci/cosmic-driver.pin`], which names the release that
--- seeds a boot, is not in it: a boot loads
--- the seed's source compiled twice (core/bridge.lua's `bootstrap`),
--- and the compiler it carries is the second stage, a function of that
--- source alone, so no release's emitter is in what it is.
local pins <const> =
  "coalesce((SELECT group_concat(path || ' ' || sha256, char(10) " ..
  "ORDER BY path) FROM tool WHERE path = 'vendor/lua/PIN' " ..
  "OR path IN ('lang/prelude.d.tl', 'lang/stdlib.d.tl') OR path GLOB 'patch/lua/*'), '')"

--- What a module of the tree in the working database requires, as
--- `requires` holds of its source: the walk [`identity.compiler_modules`] and
--- [`identity.writer_modules`] take over it.
local function requires_in(db: Database): CodeWalk.Requires
  -- Every module's names are read at the first walk's first step: a query
  -- for each of the some three hundred modules a walk reaches took a tenth
  -- of a second a build.
  local held: mut {{string:{string}}} = {}
  return function(name: string): ({string}) | (nil, Failure)
    local all = held[1]
    if all == nil then
      local rows, rows_trouble = db:rows(
        "SELECT DISTINCT i.path, r.name FROM inputs i " ..
          "JOIN requires r ON r.source_hash = i.source_hash ORDER BY i.path, r.name")
      if rows == nil then return nil, rows_trouble end
      local read: mut {string:mut {string}} = {}
      for _, row in ipairs(rows) do
        local list = read[row:text(1)] or {}
        read[row:text(1)] = list
        local second = row:text(2)
        list[#list + 1] = second
      end
      held[1] = read
      all = read
    end
    local found = all[name]
    local required: mut {string} = {}
    if found ~= nil then
      for i, item in ipairs(found) do
        required[i] = item
      end
    end
    return required
  end
end

-- The lexer is the seed's (lang/lexer.tl is in internal/build/seed.txt), which the image hash covers, and internal.build.code_text, which
-- is not: the key is both, the image hash and the hash of the running tool's own internal.build.code_text bytecode. A rebuild
-- that changes neither lexes alike, so its cached code hashes stand. The boot hash, which moves with every module of
-- the tool, threw them all away at each rebuild, and each lexed the compiler's three hundred modules again.
--- The key of a lexer ([`identity.lexed_by`]) of the tool's image hash and its internal.build.code_text bytecode: nil where
--- either is missing, since a key without it would stand for any lexer, and no cached code hash is then taken.
function identity.lexer_key(image?: string, code_text?: string): string?
  if image == nil or code_text == nil then return nil end
  return image .. " " .. Hash.hex_sha256(code_text)
end

local lexer_key: string? = nil
identity.lexed_by = function(): string?
  if lexer_key == nil then
    local code_text, _ = Store.bytecode("internal.build.code_text")
    lexer_key = identity.lexer_key(Store.meta("image_hash"), code_text)
  end
  return lexer_key
end

--- The hash of the code of each of `names` the tree holds, by path: the hash of a module's code text
--- ([`internal.build.code_text`]), so that an edit to a comment or to layout moves no identity, and of a declaration's source.
--- Then `extra`, an SQL expression.
---
--- A module's hash is kept in `code_hashes` by its source's hash and the key of the tool that lexed it, whose
--- lexer the hash is of ([`identity.lexed_by`]), so a build of an unchanged tree lexes nothing. A write of new hashes
--- drops the rows no staged source holds any longer.
local function hash_of(db: Database, names: {string}, extra: string): string?, string
  local slots: mut {string} = {}
  local by = identity.lexed_by()
  local values: mut {Sqlite.Value} = { text(by or "") }
  for index, name in ipairs(names) do
    slots[#slots + 1] = "?" .. tostring(index + 1)
    values[#values + 1] = text(name)
  end
  local rows, trouble = db:rows("SELECT i.path, i.file, i.source_hash, coalesce(c.code_hash, '') FROM inputs i " ..
      "LEFT JOIN code_hashes c ON c.source_hash = i.source_hash AND c.by = ?1 WHERE i.path IN (" ..
      table.concat(slots, ", ") .. ") ORDER BY i.path, i.file", values)
  if rows == nil then
    return nil, tostring(trouble)
  end
  local tail, tail_trouble = db:rows("SELECT " .. extra)
  if tail == nil then
    return nil, tostring(tail_trouble)
  end
  local lines: mut {string} = {}
  local found: mut {string:string} = {}
  local missed = false
  for _, row in ipairs(rows) do
    local file, source_hash = row:text(2), row:text(3)
    local code_hash = row:text(4)
    if file:match("%.d%.tl$") ~= nil then
      -- A declaration's comments are data: its leading block names its kind (`--- @kind`), which the build reads.
      -- Its hash is its source's, and no row of `code_hashes`, which holds the code hashes of modules alone.
      code_hash = Hash.hex_sha256("source\n" .. source_hash)
    elseif code_hash == "" then
      local sources = assert(db:rows("SELECT source FROM inputs WHERE source_hash = ?1 LIMIT 1",
        { text(source_hash) }))
      local source = assert(sources[1], "an input's source_hash names its source"):text(1)
      code_hash = CodeHash.text_hash(source, file)
      found[source_hash] = code_hash
      missed = true
    end
    lines[#lines + 1] = row:text(1) .. " " .. code_hash
  end
  if by ~= nil and missed then
    -- A cache: a database another process holds, or one opened to be read, keeps none and loses nothing. A write
    -- that fails is taken back to the savepoint, so it leaves no part of itself and nothing else of the caller's.
    local began, begin_trouble = db:exec("SAVEPOINT code_hashes")
    if not began then
      return nil, tostring(begin_trouble)
    end
    -- Rows of another lexer go, and so do rows of a source no input holds any longer, or of a seed file's bytes no
    -- staged file holds: an edit leaves its old source's row behind, and a long-lived checkout would keep them all.
    local kept, _ = db:run("DELETE FROM code_hashes WHERE by <> ?1 OR (source_hash NOT LIKE 'seed %' AND " ..
        "source_hash NOT IN (SELECT source_hash FROM inputs)) OR (source_hash LIKE 'seed %' AND " ..
        "source_hash NOT IN (SELECT 'seed ' || sha256 FROM files))", { text(by) })
    for source_hash, code_hash in pairs(found) do
      if kept then
        kept, _ = db:run("INSERT OR REPLACE INTO code_hashes (source_hash, by, code_hash) VALUES (?1, ?2, ?3)",
          { text(source_hash), text(by), text(code_hash) })
      end
    end
    if not kept then
      local _, _ = db:exec("ROLLBACK TO code_hashes")
    end
    local released, release_trouble = db:exec("RELEASE code_hashes")
    if not released then
      return nil, tostring(release_trouble)
    end
  end
  lines[#lines + 1] = assert(tail[1], "a select of one expression answers one row"):text(1)
  return Hash.hex_sha256(table.concat(lines, "\n")), ""
end

--- The one walk over `require` the identities take ([`internal.build.code_walk`]'s `walk`).
local reach = CodeWalk.walk

--- Where the compiler's identity starts ([`identity.compiler_modules`]):
--- the semantic compile and derivation, and each module whose code
--- they run to decide what they store. See
--- [`identity.compiler_identity`].
local compiler_roots: {string} = {
  "internal.build.plans", "internal.build.derivation",
  -- The analyzer ([`internal.build.importer`]'s `analyzer_roots`): the extractors,
  -- generators and parser a parse runs, whose `tests` rows a compile
  -- appends a test module's tail from (`with_test_tail`).
  "internal.build.analysis_schema", "internal.build.bind", "internal.build.doctest", "internal.build.gen_syscalls", "internal.cosmic.link_text",
  -- The compile's own: the tree the rules hold in and the globals the checker is stripped of.
  "internal.build.tree", "internal.build.withheld",
  -- What reads the identities a compile and a parse are keyed by from the binary's stamps: a stamp it
  -- read wrongly would store a row under another code's key.
  "internal.build.stamp",
}

--- The modules the compiler's identity holds, sorted, as `requires`
--- returns what a module of the tree requires: every one `require`
--- reaches from `compiler_roots` that is the build's own
--- (`internal.build.*`) or is the template compiler ([`cosmic.template`] and its
--- submodules), whose output [`internal.build.derivation`] stores. Every root is
--- followed without exceptions; the importer coordinates these
--- operations from outside their closure.
function identity.compiler_modules(requires: CodeWalk.Requires): ({string}) | (nil, Failure)
  local reached, trouble = reach(compiler_roots, requires)
  if reached == nil then return nil, trouble end
  local names: mut {string} = {}
  for _, name in ipairs(reached) do
    if name:sub(1, 15) == "internal.build." or name == "cosmic.template" or
        name:sub(1, 16) == "cosmic.template." then
      names[#names + 1] = name
    end
  end
  return names
end

--- The compiler's identity ([`Identities.compiler`]) over what the
--- working database holds now, recorded nowhere: the code text ([`internal.build.code_text`]) of each
--- of [`identity.compiler_modules`] the tree holds, the declarations the new checker
--- types a program with and Lua's pins and patches.
---
--- What a module requires is what `requires` holds of its source, which
--- only a parse fills. So before [`internal.build.importer.derive`] the walk
--- reaches only what earlier parses found: the same modules, and so the
--- same identity, while none of them has changed, and another whenever
--- one it reaches has, since each one's code text is in it.
---
--- It holds what a compile or a parse stores is a function of beyond its
--- own key (a module's Lua, bytecode, record-field uses and refusal, and
--- a source's rows in the analysis tables), and nothing else:
---
--- - the pinned Lua and its patches, and the declarations the new
---   checker types a program with (lang/prelude.d.tl, lang/stdlib.d.tl),
---   which decide what every compile accepts. The checker's source
---   (`lang/`) is not here: a compile is keyed by [`internal.build.code_identity`]'s
---   `coded` over what reads and writes in the new mode, and a parse by
---   [`internal.build.importer`]'s `analyzer_identity`, which hold the modules of
---   `lang/` they reach;
--- - internal.build.plans and [`internal.build.derivation`];
--- - the names the globals are stripped of, which internal.build.withheld spells itself rather
---   than reading [`cosmic.removed`]: the rest of that catalog is only
---   what a refusal says, which no compile keeps;
--- - the rules a module is refused by and the tree they hold in
---   (internal.build.syntax_contracts, [`internal.build.tree`]);
--- - the uses the checker finds ([`internal.build.syntax_receivers`]);
--- - the analyzer, whose `tests` rows a test module's compile is
---   appended from;
--- - the schema of the rows a parse stores and of the `inputs` view a
---   compile reads a source through ([`internal.build.analysis_schema`]).
---
--- The rule: a module internal.build.importer calls that can change a row a
--- compile or a parse stores is one of `compiler_roots`, or is reached
--- from one, or is the compile or the parse of the first item
--- ([`internal.build.pipeline`], [`internal.build.parse_derive`]), keyed as it says. What
--- it leaves out only stages (internal.build.work),
--- fingerprints, reports (internal.cosmic.symbols' hints, in a refusal's message,
--- which no compile keeps), fails a whole build before any key is looked
--- up (internal.build.positions), or finds the host's caches (internal.build.caches,
--- internal/build/zig.tl): an edit to one compiles and parses nothing again.
--- importer_test's `test_the_compiler_modules_are_closed_under_require`
--- checks the closed semantic boundary and classifies the coordinator's
--- imports outside it.
function identity.compiler_identity(db: Database): string?, string
  local names, trouble = identity.compiler_modules(requires_in(db))
  if names == nil then
    return nil, tostring(trouble)
  end
  return hash_of(db, names, pins)
end

--- Where the writer's identity starts ([`identity.writer_modules`]): what
--- decides a projection's bytes beside the rows it is filled from, each
--- of which its signature holds by value or by a key ([`internal.build.writer`]'s
--- `signature_sql`). Those are internal.build.writer, which fills and vacuums it,
--- and this module, which computes the fingerprint and the identities it
--- carries in `meta`. A tool rebuilt by a stale tool carries them as
--- that tool's code took them, and is told apart from one the tree's
--- code wrote only by this module's being in the identity
--- ([`internal.build.reboot`]'s `unsettled`).
local writer_roots <const>: {string} = { "internal.build.writer", "internal.build.identity" }

--- What a writer root requires that the writer's identity leaves out,
--- and why none decides a projection's bytes beside its rows. Only a
--- root's own require is left out: a module that another module of the
--- identity requires is in it, whichever of these it is.
local writer_left_out <const>: {string:string} = {
  ["internal.build.importer"] = "internal.build.writer requires it for its `Result` type alone " ..
    "(`local type`), which `requires` still records; what its " ..
    "compiles and parses store reaches a projection as rows the compiler's " ..
    "identity keys",
  ["internal.build.work"] = "internal.build.writer uses its transaction lifecycle; staging, scans " ..
    "and history do not decide projection bytes beside the staged rows",
}

--- The modules the writer's identity holds, sorted, as `requires`
--- returns what a module of the tree requires: every one `require`
--- reaches from `writer_roots`, the standard library's included (down
--- to the SQLite binding that vacuums a projection and the codec that
--- decodes the CA roots into it), except what a root itself requires
--- that `writer_left_out` names. internal/build/importer_test.tl's
--- `test_the_writer_modules_are_closed_under_require` holds that list
--- to the roots' requires.
function identity.writer_modules(requires: CodeWalk.Requires): ({string}) | (nil, Failure)
  local roots: mut {string:boolean} = {}
  for _, name in ipairs(writer_roots) do
    roots[name] = true
  end
  return reach(writer_roots, requires, function(name: string, next_name: string): boolean
    return roots[name] == true and writer_left_out[next_name] ~= nil
  end)
end

--- The modules the stamping code's identity holds ([`Identities.stamper`]), sorted: internal.build.stamps, which works out the
--- stamps a tool's database carries, and every module it requires, directly or not.
-- TODO: name the stamping code by the modules that work a stamp out and no others, once test_key.harness and
-- importer.analyzer_identity live in modules that require only what they run: today the stamping code's identity holds
-- all that internal.build.stamps requires, so an edit to the code of any of them has the rebuilt tool write its
-- database again.
function identity.stamper_modules(requires: CodeWalk.Requires): ({string}) | (nil, Failure)
  return reach({ "internal.build.stamps" }, requires)
end

--- The modules the links' code identity holds ([`Identities.linker`]), sorted: internal.build.link_index, which resolves the links
--- of the docs a projection carries, and every module it requires, directly or not.
function identity.linker_modules(requires: CodeWalk.Requires): ({string}) | (nil, Failure)
  return reach({ "internal.build.link_index" }, requires)
end

--- The code that finds the links of the files as the tree holds it, recorded nowhere: [`CodeHash.identity`] of each
--- module `require` reaches from [`internal.build.link_files`] ([`internal.build.code_walk`]'s `links`) over the
--- `requires` the working database holds now, by its Teal source there (a native module, whose input is a declaration
--- or a C header, has none, as in a binary). A tool names that code the same way by what it
--- carries ([`internal.build.work`]'s `links_finder`), so a boot, which runs the tree's own code, names it by this: an
--- edit elsewhere, to the core's C or another module, reads no file's links again, nor does the next tool the tree's
--- code is the same in. Where a module the walk reaches has a source not yet parsed, it names the tree's whole hash
--- instead (`unparsed`), since the walk may have stopped there.
function identity.links_code(db: Database): string?, string
  local names, trouble = CodeWalk.reach(CodeWalk.links, requires_in(db))
  if names == nil then
    return nil, tostring(trouble)
  end
  -- A module whose source has not been parsed has no `requires` yet, so the walk may have stopped at it; and a build
  -- that ends before it parses would leave it so through an edit to a module it requires. The tree's whole hash then
  -- names the code, which any edit moves.
  local slots: mut {string} = {}
  local values: mut {Sqlite.Value} = {}
  for index, name in ipairs(names) do
    slots[#slots + 1] = "?" .. tostring(index)
    values[#values + 1] = text(name)
  end
  local unparsed, unparsed_trouble = db:rows("SELECT count(*) FROM inputs i WHERE i.path IN (" ..
      table.concat(slots, ", ") .. ") AND i.file GLOB '*.tl' AND i.file NOT GLOB '*.d.tl' AND " ..
      "NOT EXISTS (SELECT 1 FROM parsed p WHERE p.source_hash = i.source_hash)", values)
  if unparsed == nil then
    return nil, tostring(unparsed_trouble)
  end
  if assert(unparsed[1], "a count answers one row"):integer(1) > 0 then
    local whole, whole_trouble = identity.hash_over(db, "1")
    if whole == nil then return nil, whole_trouble end
    return "unparsed " .. whole, ""
  end
  return CodeHash.identity({ names = names, source = function(name: string): string?, string
    local rows, rows_trouble = db:rows("SELECT source FROM inputs WHERE path = ?1 AND file GLOB '*.tl' AND file NOT GLOB '*.d.tl' LIMIT 1",
      { text(name) })
    if rows == nil then return nil, tostring(rows_trouble) end
    local row = rows[1]
    if row == nil then return nil, "" end
    return row:text(1), ""
  end })
end

--- What `writer_left_out` names, for internal/build/importer_test.tl to hold
--- the roots' requires to.
function identity.writer_left_out(): {string:string}
  local copy: mut {string:string} = {}
  for name, why in pairs(writer_left_out) do
    copy[name] = why
  end
  return copy
end

--- The writer's identity ([`Identities.writer`]) over what the working
--- database holds now, recorded nowhere: the code text of each of
--- [`identity.writer_modules`] the tree holds, and the core image's hash
--- (`image_hash`), whose SQLite writes the bytes. What a module requires
--- is what `requires` holds of its source, as for [`compiler_identity`].
--- An edit to a module outside it -- internal.build.todo_scan,
--- the analyzer -- writes the same projection from the same rows, so
--- it moves no signature and settles no rebuilt tool.
local function writer_identity(db: Database): string?, string
  local names, trouble = identity.writer_modules(requires_in(db))
  if names == nil then
    return nil, tostring(trouble)
  end
  return hash_of(db, names,
    "coalesce((SELECT value FROM meta WHERE key = 'image_hash'), '')")
end

--- What a projection is made by beside its rows, less most of the core's own C: the hash of every file of the tool
--- (`tool`: the Teal of the writer and checker, the build of the core, the vendored pins and patches, the records of the
--- bill of materials) but the core's own C (`core_sources`), and of the core C a projection's bytes pass through
--- (`projection_core`). Two writes whose code identities are the same differ at most in core C that writes no byte of a
--- projection ([`internal.build.writer`]'s `reusable`); nil and why where it cannot be taken.
function identity.writer_code(db: Database): string?, string
  return identity.hash_over(db, "NOT " .. core_sources .. " OR " .. projection_core)
end

--- The stamping code's identity ([`Identities.stamper`]) over what the working database holds now, recorded nowhere:
--- the code text of each of [`identity.stamper_modules`] the tree holds, and the core image's hash, as
--- [`writer_identity`] takes the writer's.
local function stamper_identity(db: Database): string?, string
  local names, trouble = identity.stamper_modules(requires_in(db))
  if names == nil then
    return nil, tostring(trouble)
  end
  return hash_of(db, names,
    "coalesce((SELECT value FROM meta WHERE key = 'image_hash'), '')")
end

--- The links' code identity ([`Identities.linker`]) over what the working database holds now, recorded nowhere: the code
--- text of each of [`identity.linker_modules`] the tree holds, and the core image's hash less the core C no link runs
--- (`links_image`), so a C-only edit outside `projection_core` resolves no link again.
local function linker_identity(db: Database): string?, string
  local names, trouble = identity.linker_modules(requires_in(db))
  if names == nil then
    return nil, tostring(trouble)
  end
  return hash_of(db, names,
    "coalesce((SELECT value FROM meta WHERE key = '" .. links_image .. "'), '')")
end

--- The runtime basis ([`Identities.runtime_basis`]) over what the working
--- database holds now, recorded nowhere: the hash of Lua's pin and patches
--- and the declarations the new checker types a program with.
function identity.runtime_basis(db: Database): string?, string
  local rows, trouble = db:rows("SELECT lower(hex(sha256(" .. pins .. ")))")
  if rows == nil then
    return nil, tostring(trouble)
  end
  return assert(rows[1], "a hash query answers one row"):text(1), ""
end

--- The identities, computed over the tree and written into `meta` for
--- the projections to carry, and returns them. See [`Identities`] for what
--- each is over. The compiler's closes over `requires`, so the tree must be parsed
--- ([`internal.build.importer.derive`]) first: on a fresh working database the
--- closure would otherwise stop at its roots, and keys
--- made under that identity would match no later build's.
function identity.record_identities(db: Database): identity.Identities?, string
  local compiler, compiler_trouble = identity.compiler_identity(db)
  if compiler == nil then
    return nil, compiler_trouble
  end
  local writer, writer_trouble = writer_identity(db)
  if writer == nil then
    return nil, writer_trouble
  end
  local stamper, stamper_trouble = stamper_identity(db)
  if stamper == nil then
    return nil, stamper_trouble
  end
  local linker, linker_trouble = linker_identity(db)
  if linker == nil then
    return nil, linker_trouble
  end
  local basis, basis_trouble = identity.runtime_basis(db)
  if basis == nil then
    return nil, basis_trouble
  end
  local identities: identity.Identities = {
    compiler = compiler,
    runtime_basis = basis,
    writer = writer,
    stamper = stamper,
    linker = linker,
  }
  local recorded: {MetaRow} = {
    { key = "compiler", value = identities.compiler },
    { key = "runtime_basis", value = identities.runtime_basis },
    { key = "writer", value = identities.writer },
    { key = "stamper", value = identities.stamper },
    { key = "linker", value = identities.linker },
  }
  for _, pair in ipairs(recorded) do
    local ok, why = db:run(
      "INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2)",
      { text(pair.key), text(pair.value) })
    if not ok then
      return nil, tostring(why)
    end
  end
  return identities, ""
end

return identity
