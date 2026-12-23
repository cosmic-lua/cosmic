--- Tests of [`internal.build.computes`]: what a module that says `--- @computes` may use, each case with the near miss that is
--- let through, and that a build holds a module of a tree to it and a file checked alone.
local Computes = require("internal.build.computes")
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
  end)) do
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

--- A type import loads nothing.
local function test_a_type_import_names_any_module()
  accepted("local type Fs = require(\"m.fs\")\nlocal x: Fs.Dir? = nil\nreturn x\n")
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
  assert(Computes.says("internal.cosmic.html", nil) and not Computes.says("internal.cosmic.process", nil))
  assert(not Computes.says("internal.cosmic.hash", nil) and not Computes.says("cosmic.sys", nil))
  assert(Computes.says("m", "--- @computes\nreturn 1\n") and not Computes.says("m", "return 1\n"))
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
  for name in pairs(Computes.raw) do
    local file = name:gsub("%.", "/") .. ".d.tl"
    assert(Fs.status(file)!.exists, name .. " has no declaration, " .. file)
  end
end
