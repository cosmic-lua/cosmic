--- The seed list ([`internal/build/seed.txt`]): the files the pinned release compiles into the seed of the tool, held to the
--- files [`internal/build/seed.tl`] really requires. A file the entry reaches that the list lacks fails a boot at its first
--- `require`, and a file the list carries that nothing reaches is compiled by every boot for nothing.

--- It sees what the parser records: a literal `require("x")` anywhere in a file. A `require(name)` of a computed name, or one
--- under `pcall`, is not seen, and a module given as both `x.d.tl` and `x.tl` is refused where [`Seed.program`] reads it, as a build
--- refuses one; none is in the closure.

local AnalysisSchema = require("internal.build.analysis_schema")
local Fs = require("cosmic.fs")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local Seed = require("internal.build.seed")
local fanout = require("internal.build.compile_fanout")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ grants = {
  { path = "internal/build/", letters = "r" },
  { path = "lang/", letters = "r" },
  { path = "cosmic/", letters = "r" },
  { path = "internal/cosmic/", letters = "r" },
} }

local ENTRY <const> = "internal/build/seed.tl"

--- The files of the seed list, in order.
local function listed(): {string}
  local text = assert(Fs.read("internal/build/seed.txt"))
  local out: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    out[#out + 1] = line
  end
  return out
end

--- The modules a file requires, as the pipeline reads it.
local function requires_of(file: string): {string}
  local text = assert(Fs.read(file))
  local parsed = Parser.parse(Lexer.lex(text, file), file, "tl")
  local out: mut {string} = {}
  for _, r in ipairs(parsed.chunk.requires) do
    out[#out + 1] = r.module
  end
  return out
end

--- The `.tl` file of the module `module`, nil for one that has none: a binding of C, or a declaration file.
local function file_of(module: string): string?
  local stem = module:gsub("%.", "/")
  for _, file in ipairs({ stem .. ".tl", stem .. "/init.tl" }) do
    if assert(Fs.status(file)).exists then
      return file
    end
  end
  return nil
end

--- Every file the entry requires, itself included, by file.
local function closure(): {string: boolean}
  local seen: mut {string: boolean} = { [ENTRY] = true }
  local files: mut {string} = { ENTRY }
  for _, file in ipairs(files) do
    for _, module in ipairs(requires_of(file)) do
      local found = file_of(module)
      if found ~= nil and seen[found] ~= true then
        seen[found] = true
        files[#files + 1] = found
      end
    end
  end
  return seen
end

local function test_the_seed_list_is_the_require_closure_of_the_entry()
  local wanted = closure()
  local held: mut {string: boolean} = {}
  for _, file in ipairs(listed()) do
    held[file] = true
  end
  local said = ""
  for file, _ in pairs(wanted) do
    if held[file] ~= true then
      said = said .. " lacks " .. file
    end
  end
  for file, _ in pairs(held) do
    if wanted[file] ~= true then
      said = said .. " lists " .. file .. ", which " .. ENTRY .. " does not reach,"
    end
  end
  assert(said == "", "internal/build/seed.txt" .. said .. ": write the closure of " .. ENTRY .. ", one file a line, in byte order")
end

local function test_the_seed_list_is_in_byte_order_with_one_file_a_line()
  local held = listed()
  for i = 2, #held do
    local before, file = assert(held[i - 1]), assert(held[i])
    assert(before < file, file .. " is out of order or listed twice, after " .. before)
  end
end

--- The seed names each output by the file's basename, so two files of one name would be one output.
local function test_no_two_files_of_the_seed_share_a_basename()
  local seen: mut {string: string} = {}
  for _, file in ipairs(listed()) do
    assert(file:match("%.tl$") ~= nil and file:match("%.d%.tl$") == nil, file .. " is no .tl source")
    local base = file:match("([^/]*)%.tl$") or file
    local before = seen[base]
    assert(before == nil, file .. " and " .. tostring(before) .. " are both written as " .. base .. ".lua")
    seen[base] = file
  end
end

--- A tree of its own with the declarations of the standard library and a module given as both `.d.tl` and `.tl`, a module
--- given as a declaration alone and one as a source alone.
local function seeded(tmp: string): Seed.Program
  assert(Fs.mkdirs(tmp .. "/lang"))
  for _, file in ipairs({ "lang/prelude.d.tl", "lang/stdlib.d.tl" }) do
    assert(Fs.write(tmp .. "/" .. file, (assert(Fs.read(file)))))
  end
  assert(Fs.write(tmp .. "/both.d.tl", "local record R\nend\nreturn R\n"))
  assert(Fs.write(tmp .. "/both.tl", "local record R\nend\nreturn {} as R\n"))
  assert(Fs.write(tmp .. "/alone.d.tl", "--- @kind binding\nlocal record R\nend\nreturn R\n"))
  -- A declaration, a source and a package's entry: the complaint names the first source, as a build does.
  assert(Fs.mkdirs(tmp .. "/three"))
  assert(Fs.write(tmp .. "/three.d.tl", "local record R\nend\nreturn R\n"))
  assert(Fs.write(tmp .. "/three.tl", "local record R\nend\nreturn {} as R\n"))
  assert(Fs.write(tmp .. "/three/init.tl", "local record R\nend\nreturn {} as R\n"))
  assert(Fs.mkdirs(tmp .. "/twin"))
  assert(Fs.write(tmp .. "/twin.d.tl", "--- @kind binding\nlocal record R\nend\nreturn R\n"))
  assert(Fs.write(tmp .. "/twin/init.d.tl", "--- @kind binding\nlocal record R\nend\nreturn R\n"))
  assert(Fs.write(tmp .. "/code.tl", "local n: integer = 1\nreturn n\n"))
  return Seed.program(tmp, {})
end

--- The seed refuses a module with a declaration and a source, with the words a build uses, where it would have taken the
--- declaration and gone on; a declaration alone has no Lua and a source alone has.
local function test_the_seed_refuses_a_declaration_beside_a_source(tmp: string)
  local program = seeded(tmp)
  local module, why = program.module("both")
  assert(module == nil and why == "both.d.tl: both.tl is already the module both. A .d.tl is only for a module " ..
      "implemented in C, and the .tl is what is checked, so one module cannot have both. If the .tl is the module, " ..
      "delete both.d.tl. To keep both, rename one of them so that they are different modules.", tostring(why))
  local three, three_why = program.module("three")
  assert(three == nil and three_why:find("three.d.tl: three.tl is already the module three.", 1, true) == 1, tostring(three_why))
  local twin, twin_why = program.module("twin")
  assert(twin == nil and twin_why == AnalysisSchema.sharing("twin.d.tl and twin/init.d.tl", "twin"), tostring(twin_why))
  local declared, declared_why = program.module("alone")
  assert(declared == nil and declared_why == "", tostring(declared_why))
  local code, code_why = program.module("code")
  assert(code ~= nil and code_why == "" and code.file == "code.tl")
end

--- What the seed says it read for a module is every file that decides it: the globals, the module and what it requires,
--- each under every name it could have, there or not.
local function test_the_seed_names_each_file_that_decides_a_module(tmp: string)
  local program = seeded(tmp)
  assert(Fs.write(tmp .. "/uses.tl", "local code = require(\"code\")\nlocal n: integer = code\nreturn n\n"))
  assert(program.module("uses"))
  local named: mut {string: boolean} = {}
  for _, file in ipairs(program.reads()) do
    named[file] = true
  end
  for _, file in ipairs({ "lang/prelude.d.tl", "lang/stdlib.d.tl", "uses.d.tl", "uses/init.d.tl", "uses.tl", "uses/init.tl",
      "code.d.tl", "code/init.d.tl", "code.tl", "code/init.tl" }) do
    assert(named[file] == true, file .. " is not named")
  end
  assert(named["both.tl"] == nil, "a file nothing asked for is named")
end

--- What copies of the process compile ahead is what the process compiles itself, from the same files, and a module the
--- compiler refuses is refused when it is asked for.
local function test_modules_compiled_ahead_are_those_compiled_when_asked_for(tmp: string)
  assert(Fs.mkdirs(tmp .. "/lang"))
  for _, file in ipairs({ "lang/prelude.d.tl", "lang/stdlib.d.tl" }) do
    assert(Fs.write(tmp .. "/" .. file, (assert(Fs.read(file)))))
  end
  local names: mut {string} = { "refused" }
  local top = "local refused = require(\"refused\")\nlocal all: mut {integer} = { refused }\n"
  assert(Fs.write(tmp .. "/refused.tl", "return 1 +\n"))
  for index = 1, 60 do
    local name = "each" .. tostring(index)
    names[#names + 1] = name
    assert(Fs.write(tmp .. "/" .. name .. ".tl", "local n: integer = " .. tostring(index) .. "\nreturn n\n"))
    top = top .. "all[#all + 1] = require(\"" .. name .. "\")\n"
  end
  names[#names + 1] = "top"
  assert(Fs.write(tmp .. "/top.tl", top .. "return all\n"))
  local function files_of(program: Seed.Program): string
    local seen: mut {string: boolean} = {}
    local files: mut {string} = {}
    for _, file in ipairs(program.reads()) do
      if seen[file] ~= true then files[#files + 1] = file end
      seen[file] = true
    end
    table.sort(files)
    return table.concat(files, "\n")
  end
  fanout.meminfo = "MemAvailable: 67108864 kB\n"
  local before = fanout.ended_well
  local ahead, plain = Seed.program(tmp, {}), Seed.program(tmp, {})
  ahead.ahead("top")
  fanout.meminfo = nil
  assert(sys.cpu_count() < 2 or fanout.ended_well - before >= 2, "no copy compiled")
  for _, name in ipairs(names) do
    local made, made_why = ahead.module(name)
    local own, own_why = plain.module(name)
    assert((made == nil) == (own == nil) and made_why == own_why, name .. ": " .. made_why .. " / " .. own_why)
    if made ~= nil and own ~= nil then
      assert(made.code == own.code and made.file == own.file, name)
    end
  end
  assert(ahead.module("refused") == nil, "a module that does not parse was made")
  assert(files_of(ahead) == files_of(plain), files_of(ahead))
end

--- The seed holds the two files of the globals to the line that says they are the language's, and a declaration it is asked
--- for to one that names a kind, as a build does.
local function test_the_seed_refuses_declarations_that_name_no_kind(tmp: string)
  assert(Fs.mkdirs(tmp .. "/lang"))
  local stdlib = assert(Fs.read("lang/stdlib.d.tl"))
  local bare_stdlib = stdlib:gsub("^%-%-%- @kind language\n", "")
  assert(bare_stdlib ~= stdlib, "the real library names its kind")
  assert(Fs.write(tmp .. "/lang/prelude.d.tl", (assert(Fs.read("lang/prelude.d.tl")))))
  assert(Fs.write(tmp .. "/lang/stdlib.d.tl", bare_stdlib))
  assert(Fs.write(tmp .. "/code.tl", "local n: integer = 1\nreturn n\n"))
  local module, why = Seed.program(tmp, {}).module("code")
  assert(module == nil and why == "lang/stdlib.d.tl: the language's own declarations must say so: add the line " ..
      "`--- @kind language` to its leading comment", tostring(why))
  -- The globals whole, a declaration the seed is asked for that names nothing is refused.
  assert(Fs.write(tmp .. "/lang/stdlib.d.tl", stdlib))
  assert(Fs.write(tmp .. "/bare.d.tl", "local record R\nend\nreturn R\n"))
  assert(Fs.write(tmp .. "/named.d.tl", "--- @kind binding\nlocal record R\nend\nreturn R\n"))
  local program = Seed.program(tmp, {})
  local refused, refused_why = program.module("bare")
  assert(refused == nil and refused_why == "bare.d.tl: a .d.tl must name what it is, and this one names nothing. If it " ..
      "declares a module implemented in C, add the line `--- @kind binding` to its leading comment; otherwise write it as " ..
      "a .tl (types and code in a .tl are checked and real at run time).", tostring(refused_why))
  local named, named_why = program.module("named")
  assert(named == nil and named_why == "", tostring(named_why))
  local code, code_why = program.module("code")
  assert(code ~= nil and code_why == "")
end
