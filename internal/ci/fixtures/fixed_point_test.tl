local BuildPaths = require("internal.ci.build_paths")
local Clock = require("cosmic.clock")
local Fixture = require("internal.ci.fixture")
local Maps = require("internal.ci.maps")
local sys = require("cosmic.sys")

local Test = require("cosmic.test")
local TreeMarkers = require("internal.ci.tree_markers")

--- Run unsandboxed and sharing nothing (internal/ci/orchestration.tl's
--- `fixture`), its worker is given the variables it names: what the
--- driver says where the candidate and its products are
--- (COSMIC_FIXTURE_*) and what the children it starts read
--- ([`Fixture.inherited`], which each of them hands on and no more, and
--- which internal/ci/orchestration_test.tl holds this list to). It
--- declares `tool`, as [`BuildPaths.directory`] starts the running
--- program on the candidate's internal/build/paths.tl, whose modules a worker run
--- on its closure alone would lack.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" } },
  env = {
    "COSMIC_FIXTURE_COMPILES",
    "COSMIC_FIXTURE_PRODUCT",
    "COSMIC_FIXTURE_SOURCE",
    "PATH",
    "HOME",
    "XDG_CACHE_HOME",
    "TMPDIR",
    "COSMIC_PORTABLE_CACHE",
    "COSMIC_VERDICT_CACHE",
    "COSMIC_AUTO_BOOT",
    "COSMIC_TEST_SANDBOX",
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
    "TOOLCHAINS",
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
    "env:COSMIC_FIXTURE_SOURCE",
  },
}

-- What one stage's `docs` may take: the rebuild, the settling rebuild where the case settles, and the command they
-- re-enter. The longest compiles the tree cold once, in its settle, beside four other cases, which took over 210 s on a
-- slow runner of CI (December 24, 2026) and 113 s alone on a host of four. The driver bounds each test, of two stages, and the file
-- (orchestration.tl's `fixed_point_per_test_timeout_s` and `fixed_point_test_timeout_ns`).
local stage_timeout_ns <const> = Clock.seconds(320)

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
--- `seed_compiles`) for one case's rebuilds to take back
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

--- The stages of a case whose settle compiles the whole tree ([`run_fixed_point_case`]).
local enum Cold
  "none"
  "edited"
  "both"
end

--- What a rebuilt tool does to itself once entered, before the command: nothing, writes the stamps it lacks, or builds
--- its database again ([`run_fixed_point_case`]).
local enum Settle
  "nothing"
  "stamps"
  "builds"
end

-- The fixed point of the self-rebuild. The tool a boot wrote (the
-- product) is made stale by `edit` of `file` and rebuilt, then made stale
-- again by undoing it and rebuilt once more. The result must be the
-- product again, byte for byte (prefix, database and all) but for the row
-- that names the tree it is built from, which is the case's. The second
-- rebuild is done by a tool the first built, so this holds only when a
-- tool built by a rebuild compiles and writes what a boot does.
-- `settle` is what the edit makes each rebuilt tool do to itself (`internal.build.reboot`). An edit that moves the
-- writer's identity (`internal.build.identity`'s `writer_modules`) or that of the code that compiles (`internal.build.code_identity`) leaves a
-- tool whose database was built by other code than its own, which it builds again once. One that moves only the code
-- that works out the tool's stamps (its `stamper`) leaves a tool without stamps, which it writes, building nothing.
-- Each identity hashes its modules' code text, so an edit to a comment moves none; nor does an edit outside all three.
--
-- `cold` says which stages' settles take back no compile and so compile the whole tree with the tool the stage's first
-- rebuild wrote. Every other rebuild compiles only what the edit moves, as any rebuild in a booted checkout does: it
-- takes the rest back from the leg's compiles (COSMIC_FIXTURE_COMPILES, [`seeded_compiles`]), which the boot made under
-- the product's compiler identity, or from the checkout's own working database. What a rebuilt compiler compiles is one
-- case's subject ([`test_a_rebuilt_compiler_lands_on_the_booted_tool`]): both its settles are cold. The two that
-- redefine the runtime basis compile cold under the redefined one, which no row stands under; undone, their
-- settle takes the leg's compiles back, as their subject is the rebuild's way.
--
-- The trees hold no tests ([`Fixture.leave_out_tests`]): the tool carries none, and they would double each compile.
local function run_fixed_point_case(tmp: string, name: string, file: string,
                                    edit: function(string): string, settle: Settle,
                                    cold: Cold)
  local product = Fixture.required("COSMIC_FIXTURE_PRODUCT") .. "/cosmic"
  local case_root = tmp .. "/case-fixed-point-" .. name
  local tree = case_root .. "/tree"
  local diagnostics = case_root .. "/logs"
  Fixture.mkdir(diagnostics)
  -- The tree the product was booted from (COSMIC_FIXTURE_SOURCE).
  Fixture.source_tree(tree)
  Fixture.leave_out_tests(tree)
  local program = BuildPaths.directory(tree) .. "/bin/cosmic"
  Fixture.mkdir(BuildPaths.directory(tree) .. "/bin")
  -- The product was booted in the checkout the driver built in: put in this copy, it is the tool a boot here
  -- would have written, built from this copy.
  Fixture.retargeted(product, program, assert(sys.realpath(tree)), 0x1ed)
  local booted = Fixture.stripped(product, case_root .. "/booted.db")

  local path = tree .. "/" .. file
  local original = Fixture.read(path)
  -- Each rebuild compiles in the one process (COSMIC_COMPILE_COPIES=1): the runner already gives each case a processor
  -- of its own, so a rebuild's copies (internal.build.compile_fanout, one a processor) only take processors from the
  -- other cases.
  local base = Fixture.environment({
    COSMIC_PORTABLE_CACHE = case_root .. "/cache",
    COSMIC_COMPILE_COPIES = "1" })
  local seeded = Maps.with(base, { COSMIC_BUILD_CACHE = seeded_compiles(case_root) })
  for _, stage in ipairs({ "edited", "undone" }) do
    -- The edited stage's settle finds no row under an edited compiler's identity. Undone, that identity is the
    -- product's again, whose rows the leg's compiles are, so a cold settle is given none; the rebuild before it takes
    -- back the compiles of the checkout's own working database.
    local compiles_cold = cold == "both" or (cold == "edited" and stage == "edited")
    local values = if stage == "undone" and compiles_cold then base else seeded end
    if stage == "edited" then
      local edited = edit(original)
      assert(edited ~= original, name .. ": the edit changed nothing")
      Fixture.write(path, edited)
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
    local want = if settle == "builds" then 1 else 0 end
    assert(settled_lines == want, name .. ": " .. stage .. ": built its " ..
        "database again " .. tostring(settled_lines) .. " times, want " ..
        tostring(want))
    local stamped_lines = Fixture.count_occurrences(err, "stamped the rebuilt tool in ")
    local want_stamped = if settle == "stamps" then 1 else 0 end
    assert(stamped_lines == want_stamped, name .. ": " .. stage .. ": wrote only its stamps " ..
        tostring(stamped_lines) .. " times, want " .. tostring(want_stamped))
    local made = rebuilds_in(err)
    assert(#made == 1 + want, name .. ": " .. stage .. ": reported " ..
        tostring(#made) .. " rebuilds, want " .. tostring(1 + want))
    for index, rebuild in ipairs(made) do
      if index == 2 and compiles_cold then
        assert(rebuild.cached == 0, name .. ": " .. stage .. ": the settle took back " ..
            tostring(rebuild.cached) .. " compiles, want none")
      else
        assert(rebuild.cached > rebuild.compiled, name .. ": " .. stage .. ": rebuild " .. tostring(index) ..
            " took back " .. tostring(rebuild.cached) .. " compiles and made " .. tostring(rebuild.compiled))
      end
    end
  end
  assert(Fixture.meta(program, case_root .. "/rebuilt.db")["built_from"] == assert(sys.realpath(tree)),
    name .. ": the tool two self-rebuilds left is built from another path")
  assert(Fixture.stripped(program, case_root .. "/rebuilt.db") == booted, name .. ": the tool two " ..
      "self-rebuilds left is not the tool the boot wrote")
end

-- `source` with the line `marker` (one of internal/ci/tree_markers.tl's, which
-- internal/ci/tree_markers_test.tl finds in the tree on every local run) changed
-- to `into`, which fails where the line is not found.
local function at_marker(source: string, marker: TreeMarkers.Marker, into: string): string
  -- Whole lines only, as internal/ci/tree_markers_test.tl counts them: a newline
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

-- `internal.build.plans` is in the compile identity (`internal.build.code_walk`'s
-- `compile_roots`) and not the writer's: each rebuilt tool compiles
-- the whole tree again with its own compiler.
--
-- What this case checks is what a compiler compiles, so neither settle takes a compile back. The undone stage ends on a
-- tool whose compiler the edited compiler compiled, compiling the whole tree again under the identity of the product's
-- compiler, and the product must come of it byte for byte. The leg's rows, made under that same identity, would stand
-- in for that whole compile, and nothing the twice-rebuilt compiler compiled would be checked.
local function test_a_rebuilt_compiler_lands_on_the_booted_tool(tmp: string)
  run_fixed_point_case(tmp, "compiler", "internal/build/plans.tl", coded, "builds", "both")
end

-- `internal.build.todos` is in neither identity, nor in the code the tool's stamps are worked
-- out by (internal.build.stamps and what it requires): the stale tool's compiler,
-- writer and stamping code are the tree's, and each rebuild is final.
-- internal/build/fixed_point_walks_test.tl holds it outside all three, on every
-- change, so a require that brings it into one fails there and not only
-- in this case, on a train.
local function test_a_self_rebuild_lands_on_the_booted_tool(tmp: string)
  run_fixed_point_case(tmp, "outside", "internal/build/todos.tl", commented, "nothing", "none")
end

-- `source` with the runtime basis of internal/build/identity.tl widened by build.zig.zon.
local function rebased(source: string): string
  return at_marker(source, TreeMarkers.basis_pins,
    "  \"ORDER BY path) FROM tool WHERE path IN ('vendor/lua/PIN', 'build.zig.zon') \" ..")
end

-- `source` with the stamping code's identity (`stamper`) of internal/build/identity.tl widened by internal.build.todos.
local function restamped(source: string): string
  return at_marker(source, TreeMarkers.stamper_walk,
    "    return reach({ \"internal.build.stamps\", \"internal.build.todos\" }, requires)")
end

-- An edit to how the runtime basis, which the compile identity holds,
-- is defined (`internal.build.identity`'s `pins`): the stale tool records the
-- tree's basis by its own, older definition, so the tool it writes
-- carries a basis its own code does not give the tree. Settling, that
-- tool keys its compiles by the basis its own code takes
-- (`internal.build.importer`'s `prepare_compile`), which is what the tool it
-- writes carries, so each stage settles once. Keyed by the carried basis
-- instead, the settled tool would be unsettled still, and refuse
-- (exit 3). The edit widens the stamping code's identity (`stamper`)
-- too: the settling tool carries the older name of its own stamping
-- code, and stamps all the same (internal.build.stamps' `fill_own`).
local function test_a_redefined_compiler_lands_on_the_booted_tool(tmp: string)
  run_fixed_point_case(tmp, "identity", "internal/build/identity.tl", function(source: string): string
    return restamped(rebased(source))
  end, "builds", "edited")
end

-- One commit that moves what the fingerprint covers and how the
-- runtime basis and `stamper` are defined. The tool the stale tool writes is stale by
-- its own code and carries the basis the older definition takes.
-- Settling on the "teal" path, it carries the tree's code
-- (`internal.build.reboot`'s `carries_tree_code`), so it keys its compiles, and
-- signs what it writes, by what its own code takes, and the tool it
-- writes is settled: each stage rebuilds once and settles once. Keyed by
-- the carried basis, it would be unsettled still, and refuse (exit 3).
local function test_a_redefined_fingerprint_and_compiler_land_on_the_booted_tool(tmp: string)
  run_fixed_point_case(tmp, "fingerprint-identity", "internal/build/identity.tl", function(source: string): string
    local zon = TreeMarkers.tool_files_zon
    return at_marker(restamped(rebased(source)), zon, zon.line .. "\n  [\"README.md\"] = true,")
  end, "builds", "edited")
end

-- Staging, scans and transaction history do not define projection bytes,
-- but internal.build.work is code the tool's stamps are worked out by (internal.build.stamps
-- requires it through internal.build.importer): the stale tool writes a tool without
-- stamps, which writes them itself, building nothing. That
-- internal.build.work is in neither the writer's identity nor the compile identity is
-- internal/build/importer_test.tl's to hold (its tests of each identity's closure).
local function test_a_staging_edit_settles_for_its_stamps_alone(tmp: string)
  run_fixed_point_case(tmp, "staging", "internal/build/work.tl", coded, "stamps", "none")
end

-- `internal.build.clock` is in the writer's identity and not the compile identity.
local function test_a_rebuilt_writer_lands_on_the_booted_tool(tmp: string)
  run_fixed_point_case(tmp, "writer", "internal/build/clock.tl", coded, "builds", "none")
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
  end, "builds", "none")
end
