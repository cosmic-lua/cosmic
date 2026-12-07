--- The lines of the tree's own sources that the self-rebuild and fixed-point fixtures (ci/fixtures/self_rebuild_test.tl,
--- ci/fixtures/fixed_point_test.tl) edit a copy of the tree at: each fixture finds its line, whole, and puts its edit
--- beside it. Those fixtures run only under the CI driver, the fixed-point one weekly, so a move or a rename of a line
--- here would fail first in CI; ci/tree_markers_test.tl finds each in the tree on every local run instead.
local record Markers
  --- A line a fixture edits a copy of the tree at, and the file, from the tree's root, that holds it.
  record Marker
    path: string
    line: string
  end
  --- cmd/cosmic/test.tl's require of cosmic.clock, after which the step-8 edit requires cosmic.sys.
  test_clock: Marker
  --- cmd/cosmic/test.tl's verb, after which the step-8 and test-marker edits put their lines.
  test_run: Marker
  --- cmd/cosmic/docs.tl's verb, after which the docs-marker edit puts its line.
  docs_run: Marker
  --- build/fix/init.tl's verb, after which the fix-marker edit puts its line.
  fix_run: Marker
  --- The last line of build/identity.tl's `compiler_roots`, which the fixed-point identity cases extend.
  compiler_roots_last: Marker
  --- build/identity.tl's `tool_files` line for build.zig.zon, after which the fixed-point fingerprint cases add one.
  tool_files_zon: Marker
  --- Every marker, in a fixed order.
  all: {Marker}
end

local test_clock: Markers.Marker = { path = "cmd/cosmic/test.tl", line = "local Clock = require(\"cosmic.clock\")" }
local test_run: Markers.Marker = { path = "cmd/cosmic/test.tl", line = "function verb.run(argv: {string}): integer" }
local docs_run: Markers.Marker = { path = "cmd/cosmic/docs.tl", line = "local function run(argv: {string}): integer" }
local fix_run: Markers.Marker = { path = "build/fix/init.tl", line = "function fix.run(argv: {string}): integer" }
local compiler_roots_last: Markers.Marker = { path = "build/identity.tl", line = "  \"build.tree\", \"build.withheld\"," }
local tool_files_zon: Markers.Marker = { path = "build/identity.tl", line = "  [\"build.zig.zon\"] = true," }

local TreeMarkers: Markers = {
  test_clock = test_clock,
  test_run = test_run,
  docs_run = docs_run,
  fix_run = fix_run,
  compiler_roots_last = compiler_roots_last,
  tool_files_zon = tool_files_zon,
  all = { test_clock, test_run, docs_run, fix_run, compiler_roots_last, tool_files_zon },
}

return TreeMarkers
