--- The lines of the tree's own sources that the self-rebuild and fixed-point fixtures (ci/fixtures/self_rebuild_test.tl,
--- ci/fixtures/fixed_point_test.tl) edit a copy of the tree at: each fixture finds its line, whole, and puts its edit
--- beside it. Those fixtures run only under the CI driver, the fixed-point one on no pull request, so a move or a rename of a line
--- here would fail first in CI; ci/tree_markers_test.tl finds each in the tree on every local run instead. The lines the
--- self-rebuild fixture puts in are here too ([`Markers.edits`]), so internal/build/tree_marker_edits_test.tl can type-check each
--- edited file on every local run: an edit that uses a name its file no longer declares, or calls a function with a wrong
--- argument, fails there, not on macOS in CI.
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
  --- internal/build/fix/init.tl's verb, after which the fix-marker edit puts its line.
  fix_run: Marker
  --- The last line of internal/build/identity.tl's `compiler_roots`, which the fixed-point identity cases extend.
  compiler_roots_last: Marker
  --- The walk of internal/build/identity.tl's `stamper` identity, which the fixed-point identity case widens.
  stamper_walk: Marker
  --- internal/build/identity.tl's `tool_files` line for build.zig.zon, after which the fixed-point fingerprint cases add one.
  tool_files_zon: Marker
  --- Every marker, in a fixed order.
  all: {Marker}

  --- Lines put in a file right after one of its markers.
  record Insert
    marker: Marker
    lines: {string}
  end
  --- One edit the self-rebuild fixture makes to one file of a copy of the tree: its inserts, made in order.
  record Edit
    path: string
    inserts: {Insert}
  end
  --- cmd/cosmic/test.tl requires cosmic.sys and checks the line and environment of its re-entry.
  step8: Edit
  --- cmd/cosmic/docs.tl's verb says a line, so a self-rebuilt `docs` can be told from the stale tool's own.
  docs_marker: Edit
  --- internal/build/fix/init.tl's verb prints a line, as the docs marker does for `docs`.
  fix_marker: Edit
  --- cmd/cosmic/test.tl's verb prints a line, as the docs marker does for `docs`.
  test_marker: Edit
  --- Every edit, in a fixed order.
  edits: {Edit}

  --- `text`, the file of `edit`, with each insert made after the first line equal to its marker: nil and the marker
  --- line where one is not a line of `text`.
  applied: function(text: string, edit: Edit): string?, string
end

local test_clock: Markers.Marker = { path = "cmd/cosmic/test.tl", line = "local Clock = require(\"cosmic.clock\")" }
local test_run: Markers.Marker = { path = "cmd/cosmic/test.tl", line = "function verb.run(read: verb_spec.Read): integer" }
local docs_run: Markers.Marker = { path = "cmd/cosmic/docs.tl", line = "local function run(read: verb_spec.Read): integer" }
local fix_run: Markers.Marker = { path = "internal/build/fix/init.tl", line = "local function collected(asked: fix.Asked, checking: boolean): integer" }
local compiler_roots_last: Markers.Marker = { path = "internal/build/identity.tl", line = "  \"internal.build.tree\", \"internal.build.withheld\"," }
local stamper_walk: Markers.Marker = { path = "internal/build/identity.tl", line = "    return reach({ \"internal.build.stamps\" }, requires)" }
local tool_files_zon: Markers.Marker = { path = "internal/build/identity.tl", line = "  [\"build.zig.zon\"] = true," }

local step8: Markers.Edit = {
  path = test_run.path,
  inserts = {
    { marker = test_clock, lines = { "local step8_sys = require(\"cosmic.sys\")" } },
    {
      marker = test_run,
      lines = {
        "  assert(read.argv[1] == \"test\")",
        "  assert(read.argv[2] == \"internal/build/embed_test.tl\")",
        "  assert(read.argv[3] == \"argument with spaces\")",
        "  assert(read.argv[4] == nil)",
        "  assert(step8_sys.getenv(\"COSMIC_STEP8_REENTRY\") == \"kept with spaces\")",
      },
    },
  },
}
local docs_marker: Markers.Edit = {
  path = docs_run.path,
  inserts = { { marker = docs_run, lines = { "  log:say(\"step8-docs-marker\")" } } },
}
local fix_marker: Markers.Edit = {
  path = fix_run.path,
  inserts = { { marker = fix_run, lines = { "  local _, _ = Fs.put(Fs.stdout, \"step8-fix-marker\\n\")" } } },
}
local test_marker: Markers.Edit = {
  path = test_run.path,
  inserts = { { marker = test_run, lines = { "  local _, _ = Fs.put(Fs.stdout, \"step8-test-marker\\n\")" } } },
}

local function applied(text: string, edit: Markers.Edit): string?, string
  local lines: mut {string} = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  if text:sub(-1) == "\n" then lines[#lines] = nil end
  for _, insert in ipairs(edit.inserts) do
    local out: mut {string} = {}
    local found = false
    for _, line in ipairs(lines) do
      out[#out + 1] = line
      if line == insert.marker.line and not found then
        found = true
        for _, one in ipairs(insert.lines) do
          out[#out + 1] = one
        end
      end
    end
    if not found then return nil, insert.marker.line end
    lines = out
  end
  return table.concat(lines, "\n") .. "\n", ""
end

local TreeMarkers: Markers = {
  test_clock = test_clock,
  test_run = test_run,
  docs_run = docs_run,
  fix_run = fix_run,
  compiler_roots_last = compiler_roots_last,
  stamper_walk = stamper_walk,
  tool_files_zon = tool_files_zon,
  all = { test_clock, test_run, docs_run, fix_run, compiler_roots_last, stamper_walk, tool_files_zon },
  step8 = step8,
  docs_marker = docs_marker,
  fix_marker = fix_marker,
  test_marker = test_marker,
  edits = { step8, docs_marker, fix_marker, test_marker },
  applied = applied,
}

return TreeMarkers
