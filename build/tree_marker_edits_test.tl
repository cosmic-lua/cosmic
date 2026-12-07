--- Each edit the self-rebuild fixture (ci/fixtures/self_rebuild_test.tl) makes to a copy of the tree, made here to the
--- tree's own file and scoped ([`lang.scopes`]): the fixture runs only under the CI driver, so an edit that uses a name its
--- file no longer declares (a dropped `require`) would fail first on a CI leg. It lives outside `ci/`, whose modules may
--- require only `ci.*` and `cosmic.*`, as it scopes with the tree's own checker.
local Driver = require("build.driver")
local Fs = require("cosmic.fs")
local Node = require("build.syntax_node")
local Scopes = require("lang.scopes")
local Test = require("cosmic.test")
local TreeMarkers = require("ci.tree_markers")
local TreeProgram = require("build.tree_program")

--- The files the edits make, and the declarations of the globals they are scoped against.
Test.policy{
  grants = {
    { path = "build/fix/init.tl", letters = "r" },
    { path = "cmd/cosmic/docs.tl", letters = "r" },
    { path = "cmd/cosmic/test.tl", letters = "r" },
    { path = "lang/prelude.d.tl", letters = "r" },
    { path = "lang/stdlib.d.tl", letters = "r" },
  },
}

--- The scope errors of `source`, one line each: place, code and message.
local function errors(source: string, file: string, declared: {string: Scopes.Global}): {string}
  local chunk, why = Node.parse(source, file)
  assert(chunk ~= nil, file .. ": " .. tostring(why))
  local out: mut {string} = {}
  for _, e in ipairs(Scopes.build(chunk, file, declared).errors) do
    out[#out + 1] = e.code .. ": " .. e.msg
  end
  return out
end

--- Each file, with an edit made, scopes with no error its own text does not have: every name an edit uses is one the
--- file declares (or a global), so the fixture's edited tree still builds.
local function test_each_edit_scopes_in_its_file()
  local given = TreeProgram.tree_globals(".")
  local declared = Driver.globals(given.sources, given.adjust)
  local found: mut {string} = {}
  for _, edit in ipairs(TreeMarkers.edits) do
    local text = assert(Fs.read(edit.path))
    local edited, missing = TreeMarkers.applied(text, edit)
    assert(edited ~= nil, edit.path .. " holds no line `" .. missing .. "`; update ci/tree_markers.tl")
    local had: mut {string: boolean} = {}
    for _, line in ipairs(errors(text, edit.path, declared)) do
      had[line] = true
    end
    for _, line in ipairs(errors(edited, edit.path, declared)) do
      if not (had[line] == true) then
        found[#found + 1] = edit.path .. " with the fixture's edit: " .. line
      end
    end
  end
  assert(#found == 0, "an edit of ci/tree_markers.tl uses a name its file does not declare; keep the name in the file " ..
      "or change the edit: " .. table.concat(found, "; "))
end

--- The check sees a dropped require: the fix marker's edit uses `Fs`, which a file without it does not declare.
local function test_an_edit_that_uses_an_undeclared_name_is_seen()
  local given = TreeProgram.tree_globals(".")
  local declared = Driver.globals(given.sources, given.adjust)
  local text = "local record fix\nend\nfunction fix.run(argv: {string}): integer\n  return #argv\nend\nreturn fix\n"
  local edited = assert(TreeMarkers.applied(text, TreeMarkers.fix_marker))
  assert(#errors(text, "f.tl", declared) == 0)
  local after = errors(edited, "f.tl", declared)
  assert(#after > 0, "the edit scoped clean, though `Fs` is not declared")
  for _, line in ipairs(after) do
    assert(line == "unknown_variable: `Fs` is not declared", table.concat(after, "; "))
  end
end
