--- Each edit the self-rebuild fixture (internal/ci/fixtures/self_rebuild_test.tl) makes to a copy of the tree, made here to the
--- tree's own file and type-checked against the tree: the fixture runs only under the CI driver, so an edit that uses a
--- name its file no longer declares (a dropped `require`), or calls a function with a wrong argument, would fail first on
--- a CI leg. It lives outside `internal/ci/`, whose modules may require only `internal.ci.*` and `cosmic.*`, as it checks with the tree's
--- own build ([`lang.driver`]).
local Driver = require("lang.driver")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local TreeMarkers = require("internal.ci.tree_markers")
local TreeProgram = require("lang.tree_program")
local bindings_fixture = require("internal.build.bindings_fixture")

--- The edited files, the modules they require through others, and the declarations of the globals and of the bindings
--- of C they are checked against.
Test.policy{
  grants = {
    { path = "internal/build", letters = "r" },
    { path = "internal/ci", letters = "r" },
    { path = "cmd", letters = "r" },
    { path = "core", letters = "r" },
    { path = "cosmic", letters = "r" },
    { path = "internal/cosmic", letters = "r" },
    { path = "lang", letters = "r" },
  },
  timeout = 60,
}

--- The module the tree's file `path` is.
local function module_of(path: string): string
  return (path:gsub("/init%.tl$", ""):gsub("%.tl$", ""):gsub("/", "."))
end

--- Each module of the tree, read from the first of its files ([`Driver.candidates`]) there is: what an edited file
--- requires, through others as well.
local function tree(module: string): Driver.Source?
  for _, file in ipairs(Driver.candidates(module)) do
    local text = Fs.read(file)
    if text ~= nil then
      if file:find("%.d%.tl$") ~= nil then
        return Driver.declarations(module, file, text, {})
      end
      return Driver.source(module, file, text, "tl")
    end
  end
  return nil
end

--- A build of the tree in which the files `texts` holds, by path, are the modules checked.
local function build_of(texts: {string: string}): Driver.Build
  local entries: mut {{string}} = {}
  for path, text in pairs(texts) do
    entries[#entries + 1] = { path, text }
  end
  table.sort(entries, function(x: {string}, y: {string}): boolean return x[1]! < y[1]! end)
  for _, entry in ipairs(bindings_fixture.of(".")) do
    entries[#entries + 1] = entry
  end
  return TreeProgram.build(TreeProgram.index(entries, {}), TreeProgram.tree_globals("."), false, nil, tree)
end

--- The errors of `result`, one line each: code and message, without the place, which an edit's lines move.
local function lines_of(result: Driver.Outcome): {string}
  local out: mut {string} = {}
  for _, e in ipairs(result.errors) do
    out[#out + 1] = e.code .. ": " .. e.msg
  end
  return out
end

--- The errors of the module `module` in `build`, checked with `text` in place of what the build holds of it, each line
--- with the times it is seen.
local function errors(build: Driver.Build, module: string, text: string): {string: integer}
  assert(build:replace(module, text), module)
  build:lower({ module })
  local out: mut {string: integer} = {}
  for _, line in ipairs(lines_of((assert(build:result(module, true), module)))) do
    out[line] = (out[line] or 0) + 1
  end
  return out
end

--- The errors the file `path` has in `build` with `edited` that it has not with `text`, which the build then holds
--- again, so that a file checked after it requires the file as it is. The file's own text has no error its markers do not
--- hold ([`lang.ceilings`]): a module it requires that the build could not read would be one, and would hide an edit's.
local function added(build: Driver.Build, path: string, text: string, edited: string): {string}
  local module = module_of(path)
  local had = errors(build, module, text)
  local out: mut {string} = {}
  for line, count in pairs(errors(build, module, edited)) do
    if count > (had[line] or 0) then out[#out + 1] = line end
  end
  local _ = errors(build, module, text)
  local held = Driver.texts(build:held((assert(build:result(module, true), module)), true))
  assert(#held == 0, path .. " has an error no marker holds, which would hide the edit's: " .. table.concat(held, "; "))
  table.sort(out)
  return out
end

--- Each file, with an edit made, type-checks with no error its own text does not have: every name an edit uses is one
--- the file declares (or a global), and every call it makes takes what it is given, so the fixture's edited tree builds.
local function test_each_edit_type_checks_in_its_file()
  -- One build checks every edited file, so what they require is read and lowered once.
  local texts: mut {string: string} = {}
  for _, edit in ipairs(TreeMarkers.edits) do
    texts[edit.path] = assert(Fs.read(edit.path))
  end
  local build = build_of(texts)
  local found: mut {string} = {}
  for _, edit in ipairs(TreeMarkers.edits) do
    local text = assert(texts[edit.path])
    local edited, missing = TreeMarkers.applied(text, edit)
    assert(edited ~= nil, edit.path .. " holds no line `" .. missing .. "`; update internal/ci/tree_markers.tl")
    for _, line in ipairs(added(build, edit.path, text, edited)) do
      found[#found + 1] = edit.path .. " with the fixture's edit: " .. line
    end
  end
  assert(#found == 0, "an edit of internal/ci/tree_markers.tl does not type-check in its file; change the edit or the file: " ..
      table.concat(found, "; "))
end

--- The check sees an edit that does not type-check: the fix marker's edit with a wrong argument to `Fs.stdout:write`, and the
--- same edit in a file that does not require [`cosmic.fs`].
local function test_an_edit_that_does_not_type_check_is_seen()
  local path = TreeMarkers.fix_marker.path
  local text = assert(Fs.read(path))
  local wrong: TreeMarkers.Edit = {
    path = path,
    inserts = { { marker = TreeMarkers.fix_run, lines = { "  local _, _ = Fs.stdout:write(42)" } } },
  }
  local edited = assert(TreeMarkers.applied(text, wrong))
  local build = build_of({ [path] = text })
  local after = added(build, path, text, edited)
  assert(#after > 0, "an edit that gives Fs.stdout:write a number type-checked clean")
  local bare = "local record fix\n  record Asked\n    argv: {string}\n  end\nend\n" .. TreeMarkers.fix_run.line ..
    "\n  return if checking then #asked.argv else 0 end\nend\nfunction fix.run(asked: fix.Asked): integer\n" ..
    "  return collected(asked, false)\nend\nreturn fix\n"
  local bare_edited = assert(TreeMarkers.applied(bare, TreeMarkers.fix_marker))
  local undeclared = added(build, path, bare, bare_edited)
  assert(#undeclared > 0, "the edit type-checked clean, though `Fs` is not declared")
end
