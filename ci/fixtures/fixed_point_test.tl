local BuildPaths = require("ci.build_paths")
local Clock = require("cosmic.clock")
local Fixture = require("ci.fixture")
local Maps = require("ci.maps")
local sys = require("cosmic.sys")

local Test = require("cosmic.test")
local TreeMarkers = require("ci.tree_markers")

--- Run unsandboxed and sharing nothing (ci/orchestration.tl's
--- `fixture`), its worker is given the variables it names: what the
--- driver says where the candidate and its products are
--- (COSMIC_FIXTURE_*) and what the children it starts read
--- ([`Fixture.inherited`], which each of them hands on and no more, and
--- which ci/orchestration_test.tl holds this list to). It
--- declares `tool`, as [`BuildPaths.directory`] starts the running
--- program on the candidate's internal/build/paths.tl, whose modules a worker run
--- on its closure alone would lack.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" } },
  env = {
    "COSMIC_FIXTURE_COMPILES",
    "COSMIC_FIXTURE_PRODUCT",
    "COSMIC_FIXTURE_SHARED_COMPILES",
    "COSMIC_FIXTURE_SOURCE",
    "PATH",
    "HOME",
    "XDG_CACHE_HOME",
    "TMPDIR",
    "COSMIC_PORTABLE_CACHE",
    "COSMIC_VERDICT_CACHE",
    "COSMIC_AUTO_BOOT",
    "COSMIC_TEST_SANDBOX",
    "COSMIC_SANDBOX",
    "COSMIC_TEST_HELD",
    "COSMIC_BOOTSTRAP", "COSMIC_BUILD_HOME",
    "COSMIC_ZIG",
    "COSMIC_ZIG_CACHE",
    "COSMIC_ZIG_GLOBAL_CACHE",
    "ZIG_LIB_DIR",
    "ZIG_GLOBAL_CACHE_DIR",
    "ZIG_LOCAL_CACHE_DIR",
    "SDKROOT",
    "DEVELOPER_DIR",
    "COSMIC_TEST_TIMEOUT",
    "FUZZ_ITERS",
    "MACOSX_DEPLOYMENT_TARGET",
    "COSMIC_BOOTSTRAP_ATTEMPTS",
    "COSMIC_BOOTSTRAP_VERIFY",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
    "CURL_CA_BUNDLE",
    "ALL_PROXY",
    "HTTPS_PROXY",
    "HTTP_PROXY",
    "NO_PROXY",
    "all_proxy",
    "https_proxy",
    "http_proxy",
    "no_proxy",
  },
  requires = {
    "env:COSMIC_FIXTURE_COMPILES",
    "env:COSMIC_FIXTURE_PRODUCT",
    "env:COSMIC_FIXTURE_SHARED_COMPILES",
    "env:COSMIC_FIXTURE_SOURCE",
  },
}

-- What one stage's `docs` may take: the rebuild, the settling rebuild
-- where the case settles, and the command they re-enter. A compiler
-- case's stage compiles the whole tree cold once, in its settle, and the
-- first sharing case's edited stage once, in its rebuild. On a four-core
-- x86-64 host with an every-core product the longest stage, that sharing
-- case's (a cold rebuild of 97 s), took 101 s beside the file's other
-- tests, and a compiler case's edited stage 85 to 91 s: about 130 s on
-- the slowest leg (orchestration.tl's `fixed_point_test_timeout_ns`
-- scales it), and this keeps 1.6 times that. The driver bounds each test
-- and the file (orchestration.tl's `fixed_point_test_timeout_ns`).
local stage_timeout_ns <const> = Clock.seconds(210)

--- What one rebuild said it compiled and took back, in the order the
--- rebuilds ran: internal.build.reboot's "rebuilt the tool in ... (N modules
--- compiled, M cached)".
local record Rebuild
  compiled: integer
  cached: integer
end

local function rebuilds_in(err: string): {Rebuild}
  local found: mut {Rebuild} = {}
  for compiled, cached in err:gmatch("rebuilt the tool in [%d.]+ s %((%d+) modules? compiled, (%d+) cached%)") do
    found[#found + 1] = { compiled = assert(math.tointeger(tonumber(compiled))),
      cached = assert(math.tointeger(tonumber(cached))) }
  end
  return found
end

--- A copy of the leg's compiles (COSMIC_FIXTURE_COMPILES, orchestration.tl's
--- `seed_compiles`) for one case's edited stage to take back
--- (COSMIC_BUILD_CACHE), in a directory of its own and 0700, since
--- internal/build/shared_compiles.tl's `open` refuses a file in a directory another
--- user could write, as a umask of 002 leaves the case's.
local function seeded_compiles(case_root: string): string
  local dir = case_root .. "/compiles"
  assert(sys.mkdir(dir, 0x1c0))
  local path = dir .. "/cache.db"
  Fixture.copy(Fixture.required("COSMIC_FIXTURE_COMPILES"), path, 0x180)
  return path
end

-- The fixed point of the self-rebuild. The tool a boot wrote (the
-- product) is made stale by `edit` of `file` and rebuilt, then made stale
-- again by undoing it and rebuilt once more. The result must be the
-- product again, byte for byte (prefix, database and all) but for the row
-- that names the tree it is built from, which is the case's. The second
-- rebuild is done by a tool the first built, so this holds only when a
-- tool built by a rebuild compiles and writes what a boot does.
-- `settles` is whether the edit moves the writer's identity (`internal.build.identity`'s
-- `writer_modules`), the compiler's (`compiler_modules`) or the code that
-- works out the tool's stamps (internal.build.stamps' `code_of`): the first two hash a
-- module's code text, so only an edit to its code moves them, and the third
-- its source, so a comment does too. Then each
-- rebuilt tool finds its database built by other code than its own and
-- builds it again once (`internal.build.reboot`). Outside all three, neither does.
--
-- `shares` is whether the case's rebuilds share compiles and parses with
-- the group's other sharing cases, through one file the driver names
-- afresh for each run (COSMIC_FIXTURE_SHARED_COMPILES) and nothing else
-- reads; otherwise they share none ([`Fixture.environment`]). A shared
-- row is keyed by the module's key, which holds the compiler's identity,
-- the module's source and its imports' keys (internal/build/shared_compiles.tl),
-- so a rebuild takes a row only where it would compile the same
-- sources under the same compiler's identity, and every row was
-- compiled cold in this run by another case's rebuild. Only a case whose
-- subject is the rebuild's way, not what a compiler compiles, shares:
-- see [`test_a_rebuilt_compiler_lands_on_the_booted_tool`] for why those
-- cases' settles compile cold. A case that shares none takes the leg's
-- compiles (COSMIC_FIXTURE_COMPILES, [`seeded_compiles`]) in its edited
-- stage alone, where the product rebuilds: those are the boot's compiles,
-- made under the product's compiler identity, so the rebuild takes back
-- what it would compile again identically, as any rebuild in a booted
-- checkout does, and compiles only what the edit moves; the settle after
-- it finds no row under the edited compiler's identity. Its undone stage
-- shares nothing, so its settle compiles the whole tree cold under the
-- product's identity: each settle must take nothing back, and the
-- seeded rebuild more than it compiles.
local function run_fixed_point_case(tmp: string, name: string, file: string,
                                    edit: function(string): string, settles: boolean,
                                    shares: boolean)
  local product = Fixture.required("COSMIC_FIXTURE_PRODUCT") .. "/cosmic"
  local case_root = tmp .. "/case-fixed-point-" .. name
  local tree = case_root .. "/tree"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  -- The tree the product was booted from (COSMIC_FIXTURE_SOURCE).
  Fixture.source_tree(tree)
  local program = BuildPaths.directory(tree) .. "/bin/cosmic"
  Fixture.mkdir(BuildPaths.directory(tree) .. "/bin")
  -- The product was booted in the checkout the driver built in: put in this copy, it is the tool a boot here
  -- would have written, built from this copy.
  Fixture.retargeted(product, program, assert(sys.realpath(tree)), 0x1ed)
  local booted = Fixture.stripped(product, case_root .. "/booted.db")

  local path = tree .. "/" .. file
  local original = Fixture.read(path)
  -- Each rebuild compiles in the one process (COSMIC_COMPILE_COPIES=1):
  -- the runner already gives each case a processor of its own, so a
  -- rebuild's copies (internal.build.compile_fanout, one a processor) only take
  -- processors from the other cases. Four compiler cases' stages run at
  -- once on a four-core host take 130 s with them and 78 s without.
  local base = Fixture.environment({
    COSMIC_PORTABLE_CACHE = case_root .. "/cache",
    COSMIC_COMPILE_COPIES = "1" })
  local shared = base
  if shares then
    shared = Maps.with(base, { COSMIC_BUILD_CACHE = Fixture.required("COSMIC_FIXTURE_SHARED_COMPILES") })
  end
  for _, stage in ipairs({ "edited", "undone" }) do
    local values = shared
    if stage == "edited" then
      local edited = edit(original)
      assert(edited ~= original, name .. ": the edit changed nothing")
      Fixture.write(path, edited)
      if not shares then
        values = Maps.with(base, { COSMIC_BUILD_CACHE = seeded_compiles(case_root) })
      end
    else
      Fixture.write(path, original)
    end
    local outcome = Fixture.call_with_environment("fixed-point-" .. name ..
        "-" .. stage, { program, "docs", "cosmic.child" }, tree, diagnostics,
      values, stage_timeout_ns)
    assert(outcome.result.code == 0, name .. ": " .. stage ..
        ": exit status was " .. tostring(outcome.result.code) .. ", want 0")
    local err = Fixture.read(outcome.err)
    local stale_lines = Fixture.count_occurrences(err,
      "the tool is stale; rebuilding it from the tree")
    assert(stale_lines == 1, name .. ": " .. stage .. ": reported " ..
        tostring(stale_lines) .. " stale-rebuild lines, want 1")
    local settled_lines = Fixture.count_occurrences(err,
      "the tool's database was built by other code than its own; building it again")
    local want = if settles then 1 else 0 end
    assert(settled_lines == want, name .. ": " .. stage .. ": built its " ..
        "database again " .. tostring(settled_lines) .. " times, want " ..
        tostring(want))
    if not shares then
      local made = rebuilds_in(err)
      assert(#made == 1 + want, name .. ": " .. stage .. ": reported " ..
          tostring(#made) .. " rebuilds, want " .. tostring(1 + want))
      local first = assert(made[1])
      if stage == "edited" then
        assert(first.cached > first.compiled, name .. ": edited: the rebuild took back " ..
            tostring(first.cached) .. " compiles of the leg's and made " .. tostring(first.compiled))
      end
      local settle = assert(made[#made])
      if settles then
        assert(settle.cached == 0, name .. ": " .. stage .. ": the settle took back " ..
            tostring(settle.cached) .. " compiles, want none")
      end
    end
  end
  assert(Fixture.meta(program, case_root .. "/rebuilt.db")["built_from"] == assert(sys.realpath(tree)),
    name .. ": the tool two self-rebuilds left is built from another path")
  assert(Fixture.stripped(program, case_root .. "/rebuilt.db") == booted, name .. ": the tool two " ..
      "self-rebuilds left is not the tool the boot wrote")
end

-- `source` with the line `marker` (one of ci/tree_markers.tl's, which
-- ci/tree_markers_test.tl finds in the tree on every local run) changed
-- to `into`, which fails where the line is not found.
local function at_marker(source: string, marker: TreeMarkers.Marker, into: string): string
  -- Whole lines only, as ci/tree_markers_test.tl counts them: a newline
  -- put before the source anchors the first line too.
  local line = "\n" .. marker.line .. "\n"
  local at = ("\n" .. source):find(line, 1, true)
  assert(at ~= nil, "marker line not found in " .. marker.path .. ": " .. marker.line)
  return source:sub(1, at - 1) .. into .. "\n" .. source:sub(at + #line - 1)
end

-- A comment appended to a module's source.
local function commented(source: string): string
  return source .. "-- a fixed-point fixture\n"
end

-- A statement put before a module's code: an edit to its code text (internal/build/code_text.tl), which an identity hashes
-- where a comment moves none.
local function coded(source: string): string
  return "local _ = \"a fixed-point fixture\"\n" .. source
end

-- The runner starts a file's tests in the order they are declared, as
-- many at once as it has workers. The first case that shares compiles
-- (`outside`) fills the group's file; one that starts after it ends
-- takes the tree's compiles back and compiles only what its own edit
-- moves, while one that starts beside it compiles cold. So `outside` is
-- declared among the compiler cases, which take about twice as long,
-- and the other sharing cases after them: on three or four workers each
-- of those starts once `outside` has ended.

-- `internal.build.plans` is in the compiler's identity (`internal.build.identity`'s
-- `compiler_roots`) and not the writer's: each rebuilt tool compiles
-- the whole tree again with its own compiler.
--
-- This case and the two that redefine the compiler's identity share no
-- compiles with another case, and their settles take none back: what
-- they check is what a compiler compiles. (The edited stage's first
-- rebuild takes the leg's, the product's own: [`run_fixed_point_case`].)
-- The undone
-- stage ends on a tool whose compiler the edited compiler compiled,
-- compiling the whole tree again under the identity of the product's
-- compiler, and the product must come of it byte for byte. A sharing
-- case compiles the same sources under that same identity, so its rows
-- would stand in for that whole compile, and nothing the twice-rebuilt
-- compiler compiled would be checked. Nor would the second of the two
-- that redefine the identity alike compile under the redefined identity
-- what the first already had.
local function test_a_rebuilt_compiler_lands_on_the_booted_tool(tmp: string)
  run_fixed_point_case(tmp, "compiler", "internal/build/plans.tl", coded, true, false)
end

-- `internal.build.todos` is in neither identity, nor in the code a compile is
-- keyed by (internal.build.pipeline's `coded`, which a rebuilt tool's
-- `compiled_by` is held to), nor in the code the tool's stamps are worked
-- out by (internal.build.stamps and what it requires): the stale tool's compiler,
-- writer and stamping code are the tree's, and each rebuild is final.
-- internal.build.positions, which internal.build.tree_program requires for its hints, is in
-- the code a compile is keyed by.
-- internal/build/fixed_point_walks_test.tl holds it outside all four, on every
-- change, so a require that brings it into one fails there and not only
-- in this case, on Sunday's scheduled run.
local function test_a_self_rebuild_lands_on_the_booted_tool(tmp: string)
  run_fixed_point_case(tmp, "outside", "internal/build/todos.tl", commented, false, true)
end

-- An edit to how the compiler's identity is defined (`internal.build.identity`'s
-- `compiler_identity`): the stale tool records the tree's identity by
-- its own, older definition, so the tool it writes carries a name its
-- own code does not give the tree. Settling, that tool keys its compiles
-- by the identity its own code takes (`internal.build.reboot`'s `into`), which is
-- what the tool it writes carries, so each stage settles once. Keyed by
-- the carried name instead, the settled tool would be unsettled still,
-- and refuse (exit 3).
local function test_a_redefined_compiler_lands_on_the_booted_tool(tmp: string)
  run_fixed_point_case(tmp, "identity", "internal/build/identity.tl", function(source: string): string
    local roots = TreeMarkers.compiler_roots_last
    return at_marker(source, roots, roots.line .. " \"internal.build.clock\",")
  end, true, false)
end

-- One commit that moves both what the fingerprint covers and how the
-- compiler's identity is defined. The tool the stale tool writes is
-- stale by its own code and carries the identity the older definition
-- takes. Settling on the "teal" path, it carries the tree's code
-- (`internal.build.reboot`'s `carries_tree_code`), so it keys its compiles, and
-- signs what it writes, by the identities its own code takes, and the
-- tool it writes is settled: each stage rebuilds once and settles once.
-- Keyed by the carried names, it would be unsettled still, and refuse
-- (exit 3).
local function test_a_redefined_fingerprint_and_compiler_land_on_the_booted_tool(tmp: string)
  run_fixed_point_case(tmp, "fingerprint-identity", "internal/build/identity.tl", function(source: string): string
    local zon, roots = TreeMarkers.tool_files_zon, TreeMarkers.compiler_roots_last
    local covered = at_marker(source, zon, zon.line .. "\n  [\"README.md\"] = true,")
    return at_marker(covered, roots, roots.line .. " \"internal.build.clock\",")
  end, true, false)
end

-- Staging, scans and transaction history do not define projection bytes,
-- but internal.build.work is code the tool's stamps are worked out by (internal.build.stamps
-- requires it through internal.build.importer): the stale tool writes a tool without
-- stamps, which builds its database again once, compiling nothing. That
-- internal.build.work is in neither the writer's identity nor the compiler's is
-- internal/build/importer_test.tl's to hold (its tests of each identity's closure).
local function test_a_staging_edit_settles_for_its_stamps_alone(tmp: string)
  run_fixed_point_case(tmp, "staging", "internal/build/work.tl", commented, true, true)
end

-- `internal.build.clock` is in the writer's identity and not the compiler's.
local function test_a_rebuilt_writer_lands_on_the_booted_tool(tmp: string)
  run_fixed_point_case(tmp, "writer", "internal/build/clock.tl", coded, true, true)
end

-- An edit to what the tool's fingerprint covers (`internal.build.identity`'s
-- `tool_files`): the stale tool records the tree's fingerprint by its
-- own, older definition, so the tool it writes is stale by its own
-- code, and builds itself again once (`internal.build.reboot`) rather than
-- refusing as still stale after a reboot.
local function test_a_rebuilt_fingerprint_lands_on_the_booted_tool(tmp: string)
  run_fixed_point_case(tmp, "fingerprint", "internal/build/identity.tl", function(source: string): string
    local zon = TreeMarkers.tool_files_zon
    return at_marker(source, zon, zon.line .. "\n  [\"README.md\"] = true,")
  end, true, true)
end
