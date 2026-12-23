--- [`internal.build.checked_reach`]: the modules a checked run compiles with its checks are those its tests may load.

local Fs = require("cosmic.fs")
local type Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local checked_reach = require("internal.build.checked_reach")
local importer = require("internal.build.importer")
local work = require("internal.build.work")

Test.policy{ store_text = true, grants = { { path = "core", letters = "r" } } }

--- What [`checked_reach.of`] says of the test modules `chosen` of the project of `files`, sorted and joined by a space;
--- "every module" where it says nil.
local function reach(root: string, files: {string:string}, chosen: {string:boolean}): string
  for name, content in pairs(files) do
    assert(Fs.mkdirs((root .. "/" .. name):match("^(.*)/")!))
    assert(Fs.write(root .. "/" .. name, content))
  end
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local said = ""
  local result, trouble = importer.compile(handle, "reach-test", false, nil, true, nil, nil,
    function(db: Sqlite.Handle, modules: {importer.Module}): {string:boolean}?, string
      local picked: mut {importer.Module} = {}
      for _, m in ipairs(modules) do
        if chosen[m.path] == true then picked[#picked + 1] = m end
      end
      local found, why = checked_reach.of(db, modules, picked)
      assert(why == "", why)
      if found == nil then
        said = "every module"
        return nil, ""
      end
      local names: mut {string} = {}
      for name in pairs(found) do
        names[#names + 1] = name
      end
      table.sort(names)
      said = table.concat(names, " ")
      return found, ""
    end)
  work.close(handle)
  assert(result ~= nil, trouble)
  return said
end

local function test_it_is_what_the_chosen_tests_require_directly_or_not(tmp: string)
  local files: {string:string} = {
    ["low.tl"] = "local record low\n  n: integer\nend\nreturn low\n",
    ["lib.tl"] = "local low = require(\"low\")\nlocal record lib\n  low: low\nend\nlib.low = low\nreturn lib\n",
    ["apart.tl"] = "local record apart\n  n: integer\nend\nreturn apart\n",
    ["lib_test.tl"] = "local lib = require(\"lib\")\nlocal function test_a() assert(lib.low ~= nil) end\n",
    ["apart_test.tl"] = "local apart = require(\"apart\")\nlocal function test_b() assert(apart ~= nil) end\n",
  }
  assert(reach(tmp .. "/one", files, { lib_test = true }) == "lib lib_test low")
  assert(reach(tmp .. "/two", files, { lib_test = true, apart_test = true }) == "apart apart_test lib lib_test low")
  assert(reach(tmp .. "/none", files, {}) == "")
end

--- A declaration is typed by the modules it requires, which a test's closure then holds.
local function test_it_holds_what_a_declaration_requires(tmp: string)
  local files: {string:string} = {
    ["shape.tl"] = "local record shape\n  n: integer\nend\nreturn shape\n",
    ["inner.d.tl"] = "--- @kind binding\nlocal type shape = require(\"shape\")\nlocal record inner\n  of: shape\nend\nreturn inner\n",
    ["outer.d.tl"] = "--- @kind binding\nlocal type inner = require(\"inner\")\nlocal record outer\n  of: inner\nend\nreturn outer\n",
    ["user_test.tl"] = "local type outer = require(\"outer\")\nlocal function test_a() local o: outer? = nil; assert(o == nil) end\n",
  }
  local said = reach(tmp, files, { user_test = true })
  assert((" " .. said .. " "):find(" shape ", 1, true) ~= nil, said)
end

--- One that declares `store` reads the projection: any module of the tree.
local function test_a_test_of_the_store_reaches_every_module(tmp: string)
  local files: {string:string} = {
    ["store_test.tl"] = "local Test = require(\"cosmic.test\")\nTest.policy{ grants = { { path = \"o/cosmic.db\", letters = \"r\" } } }\n" ..
      "local function test_a() assert(true) end\n",
  }
  assert(reach(tmp, files, { store_test = true }) == "every module")
end
