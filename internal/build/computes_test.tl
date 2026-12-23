--- Tests of [`internal.build.computes`]: what a module that says `--- @computes` may use, each case with the near miss that is
--- let through, and that a build holds a module of a tree to it and a file checked alone.
local Computes = require("internal.build.computes")
local ComputesList = require("internal.build.computes_list")
local ErrorRender = require("internal.build.error_render")
local Fs = require("cosmic.fs")
local type Module = require("internal.build.module")
local Node = require("internal.build.syntax_node")
local Pipeline = require("internal.build.pipeline")
local Scopes = require("lang.scopes")
local Test = require("cosmic.test")

-- A snippet checked alone requires it.
local type _ = require("cosmic.html")

Test.policy{ store_text = true, grants = { { path = "internal/cosmic", letters = "r" } } }

--- What `source` is told, as the build prints it, where the modules named `m.pure...` only compute and no other does.
local function told(source: string): {string}
  local chunk, why = Node.parse(source, "p.tl")
  assert(chunk ~= nil, why)
  local out: mut {string} = {}
  for _, problem in ipairs(Computes.places(chunk, Scopes.build(chunk, "p.tl", {}), source, function(name: string): boolean
    return name:sub(1, 6) == "m.pure"
  end, {})) do
    out[#out + 1] = ErrorRender.line("p.tl", problem)
  end
  return out
end

--- That `body`, after a comment that says `--- @computes`, is told once, on `line` of the body, and the line says `words`.
local function refused(body: string, line: integer, words: string)
  local found = told("--- A module.\n--- @computes\n" .. body)
  assert(#found == 1, body .. "\n" .. table.concat(found, "\n"))
  local only = found[1]!
  assert(only:find("^p%.tl:" .. tostring(line + 2) .. ":%d+: ") ~= nil and only:find(words, 1, true) ~= nil and
      only:find("(more_than_computes)", 1, true) ~= nil, only)
end

--- That `body` is told nothing after the same comment.
local function accepted(body: string)
  local found = told("--- A module.\n--- @computes\n" .. body)
  assert(#found == 0, body .. "\n" .. table.concat(found, "\n"))
end

local function test_a_require_names_a_module_that_only_computes()
  accepted("local M = require(\"m.pure\")\nreturn M.of(1)\n")
  refused("local Fs = require(\"m.fs\")\nreturn Fs\n", 1, "`m.fs` may do more than compute")
  -- Inside a function too, where it runs later.
  refused("return function()\n  return require(\"m.fs\")\nend\n", 2, "`m.fs` may do more than compute")
  refused("local ok, M = pcall(require, \"m.pure\")\nreturn ok, M\n", 1, "`require` is used other than as")
end

--- A type import loads nothing where the name is used as a type alone, and is written as a require otherwise.
local function test_a_type_import_names_any_module_while_it_is_used_as_a_type()
  accepted("local type Fs = require(\"m.fs\")\nlocal x: Fs.Dir? = nil\nreturn x\n")
  refused("local type Fs = require(\"m.fs\")\nreturn Fs.read(\"x\")\n", 1, "`m.fs` may do more than compute")
  refused("local type Fs = require(\"m.fs\")\nlocal x: Fs.Dir? = nil\nreturn x, Fs\n", 1, "`m.fs` may do more than compute")
  refused("local type _ = require(\"m.fs\")\nreturn 1\n", 1, "`m.fs` may do more than compute")
end

--- `math` whole would hand out the function that seeds it, which reads the clock.
local function test_the_seed_of_math_is_refused()
  refused("return math.randomseed()\n", 1, "`math.randomseed` sets the random state")
  refused("local m = math\nreturn m.randomseed()\n", 1, "`math` is used other than as")
  refused("return math[\"randomseed\"]\n", 1, "`math` is used other than as")
  accepted("return math.random(1, 6)\n")
end

--- A line that is nearly the tag is told, since it would hold the module to nothing without a word.
local function test_a_line_that_is_nearly_the_tag_is_told()
  for _, line in ipairs({ "--- @computes ", "---@computes", "-- @computes", "--- @compute", "--- @computes only",
      "--- @computes.", "--- @Computes" }) do
    local found = told("--- A module.\n" .. line .. "\nprint(1)\n")
    assert(#found == 1 and found[1]!:find("p.tl:2:1: this line is not `--- @computes`", 1, true) == 1, table.concat(found, "\n"))
  end
  assert(#told("--- What @computes means, in a sentence.\nprint(1)\n") == 0)
end

--- A schema is a class of [`cosmic.sqlite`], which no `require` of it says.
local function test_a_schema_is_refused()
  refused("local schema S [[CREATE TABLE t (x TEXT)]]\nreturn S\n", 1, "`cosmic.sqlite` may do more than compute")
end

local function test_a_global_that_does_more_is_refused()
  for _, name in ipairs({ "print", "load", "collectgarbage", "package", "_G", "_ENV", "io", "os", "debug", "arg", "warn" }) do
    refused("return " .. name .. "\n", 1, "`" .. name .. "` does more than compute")
  end
  refused("local x = 1\n_G.print(x)\n", 2, "`_G` does more than compute")
  accepted("local s = string.rep(\"a\", math.max(1, 2))\nassert(type(s) == \"string\" and #s > 0)\nreturn tostring(s)\n")
  -- A name of the module's own is no global.
  accepted("local function print(x: integer): integer\n  return x\nend\nreturn print(1)\n")
end

--- A module that does not say it is held to nothing, and one that says it where it is not read is told so.
local function test_the_line_counts_in_the_comment_that_opens_the_module()
  assert(#told("local Fs = require(\"m.fs\")\nreturn Fs\n") == 0)
  assert(#told("--- What `--- @computes` means.\nprint(1)\n") == 0)
  local late = told("--- A module.\n\n--- @computes\nlocal Fs = require(\"m.fs\")\nreturn Fs\n")
  assert(#late == 1 and late[1]!:find("p.tl:3:1: ", 1, true) == 1 and
      late[1]!:find("stands outside the comment that opens the module", 1, true) ~= nil, table.concat(late, "\n"))
end

local function test_a_binding_is_known_by_name_and_any_other_module_by_what_it_says()
  assert(ComputesList.says("internal.cosmic.html", nil) and not ComputesList.says("internal.cosmic.process", nil))
  assert(not ComputesList.says("internal.cosmic.hash", nil) and not ComputesList.says("cosmic.sys", nil))
  assert(ComputesList.says("m", "--- @computes\nreturn 1\n") and not ComputesList.says("m", "return 1\n"))
end

--- A module of a tree, as a build is given one.
local function module_of(path: string, file: string, source: string): Module.Plan
  return { path = path, file = file, kind = "module", source = source, source_hash = "", requires = {}, tests = {}, inputs = nil }
end

--- A build of a tree refuses the module, and takes it where what it requires says that it only computes as well.
local function test_a_build_holds_a_module_of_the_tree()
  local project = assert(Pipeline.alone())
  local kinds = { ["a.tl"] = "module", ["b.tl"] = "module" }
  local a = "--- @computes\nlocal B = require(\"b\")\nlocal record A\nend\nfunction A.of(x: integer): integer\n  return B.of(x)\nend\nreturn A\n"
  local b = "local record B\nend\nfunction B.of(x: integer): integer\n  return x\nend\nreturn B\n"
  local made, why = Pipeline.generate(module_of("a", "a.tl", a), Pipeline.over({ { "a.tl", a }, { "b.tl", b } }, kinds, project))
  assert(made == nil and why:find("a.tl:2:11: this module says `--- @computes`, and `b` may do more than compute", 1, true) ~= nil,
    tostring(why))
  local said = "--- @computes\n" .. b
  local held, held_why = Pipeline.generate(module_of("a", "a.tl", a),
    Pipeline.over({ { "a.tl", a }, { "b.tl", said } }, kinds, project))
  assert(held ~= nil, tostring(held_why))
end

--- A method call of a record takes the function from the table of the record's module, which the compiler has the call reach
--- with a `require` that the text does not hold: the module is asked, and one that the text does not name is refused.
local function test_a_build_holds_the_method_calls_of_a_record()
  local project = assert(Pipeline.alone())
  local kinds = { ["a.tl"] = "module", ["b.tl"] = "module", ["c.tl"] = "module" }
  local b = "local record B\n  n: integer\nend\nfunction B.of(b: B): integer\n  return b.n\nend\nreturn B\n"
  local c = "--- @computes\nlocal type B = require(\"b\")\nlocal record C\n  type Held = B\nend\nreturn C\n"
  local function why_of(a: string, held: string): string
    local made, why = Pipeline.generate(module_of("a", "a.tl", a),
      Pipeline.over({ { "a.tl", a }, { "b.tl", held }, { "c.tl", c } }, kinds, project))
    return if made == nil then why else "" end
  end
  local own = "--- @computes\nlocal type B = require(\"b\")\nlocal record A\nend\nfunction A.of(n: integer): integer\n" ..
    "  local b: B = { n = n }\n  return b:of()\nend\nreturn A\n"
  assert(why_of(own, b):find("a.tl:7:", 1, true) ~= nil and why_of(own, b):find("`b` may do more than compute", 1, true) ~= nil,
    why_of(own, b))
  assert(why_of(own, "--- @computes\n" .. b) == "", why_of(own, "--- @computes\n" .. b))
  local through = own:gsub("local type B = require%(\"b\"%)", "local type C = require(\"c\")"):gsub("b: B =", "b: C.Held =")
  local far = why_of(through, "--- @computes\n" .. b)
  assert(far:find("`of` is a function of `b`, which it does not require", 1, true) ~= nil, far)
end

--- A file run alone is held to it, by what the modules of the running binary say.
local function test_a_file_checked_alone_is_held()
  local options = assert(Pipeline.alone())
  local function alone(source: string): string
    local checked = Pipeline.checked_alone("alone.tl", source, options, false, true)
    local out: mut {string} = {}
    for _, one in ipairs(checked.told) do
      out[#out + 1] = one.text
    end
    return table.concat(out, "\n")
  end
  local more = alone("--- @computes\nlocal Fs = require(\"cosmic.fs\")\nlocal text = Fs.read(\"x\")!\nassert(text ~= \"\")\n")
  assert(more:find("alone.tl:2:12: this module says `--- @computes`, and `cosmic.fs` may do more than compute", 1, true) ~= nil, more)
  local fine = alone("--- @computes\nlocal Html = require(\"cosmic.html\")\nassert(tostring(Html.escape(\"<\")) == \"&lt;\")\n")
  assert(fine == "", fine)
end

--- Each binding listed is one of the tree's, so that the list keeps no name of one that is gone.
local function test_each_binding_listed_is_one_the_tree_declares()
  for name in pairs(ComputesList.raw) do
    local file = name:gsub("%.", "/") .. ".d.tl"
    assert(Fs.status(file)!.exists, name .. " has no declaration, " .. file)
  end
end
