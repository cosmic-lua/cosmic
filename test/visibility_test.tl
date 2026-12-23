--- Proves the privacy by position [`internal.build.positions`] enforces on every
--- directory in the tree, not only cosmic's own, end to end through
--- [`importer.compile`]. A directory's own `init.tl` is the one path in
--- from outside, and only a file inside the directory may require a
--- sibling that sits beside that entry. The entry, `case/init.tl`,
--- resolves under its bare name `require("case")` from outside `case/`
--- (the ordinary Lua `?/init.lua` convention). A nested directory with
--- no `init.tl`, `deep/dir/`, has no path in from outside at all.
---
--- Each test writes its fixture into the temporary directory the runner
--- hands it, not into the tree: a fixture that violates the rule would
--- fail this tree's own build, since the whole tree compiles together
--- in one pass.

local Fs = require("cosmic.fs")
local importer = require("internal.build.importer")
local Pipeline = require("internal.build.pipeline")
local Test = require("cosmic.test")
local work = require("internal.build.work")
-- Names what the last test's fixtures require, so that the test's store carries the package with its private modules.
local type _ = require("cosmic.web")
local type _ = require("cosmic.web.input")

-- The last test's build checks a module against the library's own text.
Test.policy{ store_text = true }

local entry_source = "local record entry\nend\nreturn entry\n"
local sibling_source = "local record sibling\nend\nreturn sibling\n"
local user_source = "local sibling = require(\"case.sibling\")\nreturn sibling\n"
local entry_user_source = "local case = require(\"case\")\nreturn case\n"

--- Writes a directory-shaped module, `case/`, with its own `init.tl`
--- and a sibling beside it, plus one file that requires the sibling --
--- inside `case/` when `outside` is false, beside it otherwise.
local function write_fixture(root: string, outside: boolean)
  assert(Fs.mkdirs(root .. "/case"))
  assert(Fs.write(root .. "/case/init.tl", entry_source))
  assert(Fs.write(root .. "/case/sibling.tl", sibling_source))
  local user_path = if outside then (root .. "/outsider.tl") else
    (root .. "/case/insider.tl") end
  assert(Fs.write(user_path, user_source))
end

--- Writes the same directory-shaped module, `case/`, with a file
--- outside it that requires the entry by its own bare name, `case`,
--- rather than a sibling inside it.
local function write_entry_fixture(root: string)
  assert(Fs.mkdirs(root .. "/case"))
  assert(Fs.write(root .. "/case/init.tl", entry_source))
  assert(Fs.write(root .. "/outsider.tl", entry_user_source))
end

--- Writes a nested directory with no entry, `deep/dir/`, holding one
--- module, and a file at the root that requires it -- or, when `inside`
--- is true, a file beside it that does.
local function write_unentered_fixture(root: string, inside: boolean)
  assert(Fs.mkdirs(root .. "/deep/dir"))
  assert(Fs.write(root .. "/deep/dir/x.tl", sibling_source))
  local user_path = if inside then (root .. "/deep/dir/user.tl") else
    (root .. "/outsider.tl") end
  assert(Fs.write(user_path, "local x = require(\"deep.dir.x\")\nreturn x\n"))
end

--- Builds the fixture at `root` and reports whether the tree compiled.
local function try_build(root: string): boolean, string
  local handle, open_trouble = work.open(root)
  if handle == nil then
    return false, open_trouble
  end
  local staged, stage_trouble = work.stage(handle, { own = false })
  if staged == nil then
    work.close(handle)
    return false, stage_trouble
  end
  local result, trouble = importer.compile(handle, "visibility-test")
  work.close(handle)
  if result == nil then
    return false, trouble
  end
  -- A module that breaks a rule is refused among the result's refusals and the rest compiles. The fixtures' modules
  -- refuse for their untyped exports too, which these cases are not about.
  for _, line in ipairs(result.refused) do
    if line:find(" is private to ", 1, true) ~= nil then
      return false, line
    end
  end
  return true, ""
end

local function test_sibling_reachable_from_within_its_own_directory(tmp: string)
  local root = tmp .. "/inside"
  write_fixture(root, false)
  local ok, trouble = try_build(root)
  assert(ok, "a sibling required from within its own directory should " ..
      "build, but: " .. tostring(trouble))
end

local function test_sibling_refused_from_outside_its_own_directory(tmp: string)
  local root = tmp .. "/outside"
  write_fixture(root, true)
  local ok, trouble = try_build(root)
  assert(not ok, "a sibling required from outside its own directory " ..
      "should have been refused")
  assert(trouble:find("case.sibling", 1, true) ~= nil and
      trouble:find("case/", 1, true) ~= nil,
    "the refusal should name the path and the private directory it " ..
      "belongs to: " .. trouble)
end

local function test_entry_reachable_from_outside_by_its_own_bare_name(tmp: string)
  local root = tmp .. "/entry"
  write_entry_fixture(root)
  local ok, trouble = try_build(root)
  assert(ok, "require(\"case\") from outside case/ should resolve to " ..
      "case/init.tl, but: " .. tostring(trouble))
end

local function test_nested_directory_without_an_entry_refused_from_outside(tmp: string)
  local root = tmp .. "/unentered"
  write_unentered_fixture(root, false)
  local ok, trouble = try_build(root)
  assert(not ok, "a module in a nested directory with no init.tl, " ..
      "required from outside it, should have been refused")
  assert(trouble:find("outsider.tl: deep.dir.x is private to deep/dir/", 1, true) ~= nil,
    trouble)
end

local function test_nested_directory_without_an_entry_reachable_from_inside(tmp: string)
  local root = tmp .. "/unentered_inside"
  write_unentered_fixture(root, true)
  local ok, trouble = try_build(root)
  assert(ok, "a module required from within its own entry-less directory " ..
      "should build, but: " .. tostring(trouble))
end

--- The standard library's closed directories are held the same way: a project's require of a module the tool carries
--- and does not record as public is refused through the build, and one of the package's entry or of a module that
--- says `--- @public` is not.
local function test_a_library_module_private_to_its_directory_is_refused_in_a_project(tmp: string)
  local root = tmp .. "/library_private"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/outsider.tl", "local router = require(\"cosmic.web.router\")\nreturn router\n"))
  local ok, trouble = try_build(root)
  assert(not ok and trouble:find("outsider.tl: cosmic.web.router is private to its directory in the standard " ..
      "library, and a project may not require it: require cosmic.web in its place", 1, true) ~= nil, trouble)
  root = tmp .. "/library_public"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/outsider.tl", "local type Web = require(\"cosmic.web\")\n" ..
      "local type Input = require(\"cosmic.web.input\")\nlocal record user\n  app: Web.App\n  refused: Input.Invalid\n" ..
      "end\nreturn user\n"))
  ok, trouble = try_build(root)
  assert(ok, trouble)
end

--- The pipeline tells a lone file of a project what the binary records as kept, and names the public module above it;
--- the package's entry is required freely, and cosmic's own tree is not held to it.
local function test_a_lone_file_may_not_require_a_library_module_its_directory_keeps()
  local project = assert(Pipeline.alone())
  local source = "local router = require(\"cosmic.web.router\")\nprint(router)\n"
  local code, why = Pipeline.lone("p.tl", source, project)
  assert(code == nil and why:find("p.tl:1:16: cosmic.web.router is private to its directory in the standard library, " ..
      "and a project may not require it (project_refusal): require cosmic.web in its place, or ask that the module say `--- @public`", 1,
    true) ~= nil, tostring(why))
  local _, entry_why = Pipeline.lone("p.tl", "local web = require(\"cosmic.web\")\nprint(web)\n", project)
  assert(entry_why:find("is private to its directory", 1, true) == nil, entry_why)
  local own: Pipeline.Options = { globals = project.globals, types = true, standard = nil, project = nil }
  local _, own_why = Pipeline.lone("p.tl", source, own)
  assert(own_why:find("is private to its directory", 1, true) == nil, own_why)
end
