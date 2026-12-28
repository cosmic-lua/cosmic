--- Entry point of the tool's seed: the single module that the pinned release compiles, along with the files it
--- requires ([`internal/build/seed.txt`]), so a boot can compile the tool's own build code without an external
--- checker. Every boot starts from this module. The bridge ([`core/bridge.lua`]) loads the Lua that the pinned
--- release wrote for it, and then the Lua that the tree's own generator writes.
---
--- This module exposes the two things a boot needs from the checker:
---
--- - [`Seed.compile`]: the compilation `cosmic compile` performs ([`lang.compile_grammar`]). The bridge's first stage
---   runs it over the seed's own files and compares the generated Lua with what the pinned release wrote, keeping the
---   pin and the tree's generator aligned.
--- - [`Seed.program`]: a [`lang.driver`] build over the modules of the tree on disk. The bridge's searcher resolves
---   `require` from it for the build code up to [`internal.build.boot`].
---
--- THE FILES ARE READ AS WRITTEN. The tree holds the text the checker reads, so this module reads each source file
--- verbatim. The module name for a path is the one returned by [`lang.declarations`]'s `module_of`.
---
--- THE LUA IS THE BUILD'S. Each module is emitted as the build's own compile emits it ([`internal.build.pipeline`]):
--- a record or interface test is emitted as a table test (`marked`), and a type import never read as a value is not
--- loaded (`served`). Type errors in a module are not refused (the tree's checks, not a boot, hold the tool's code to
--- its ceilings). Syntax errors and constructs that the generator does not emit are refused. The seed keeps no node
--- types, so an `if` expression is emitted from its syntax alone, while the build also reads the type report
--- ([`Truthy.typed`]). Both produce the same values in different Lua.

local AnalysisSchema = require("lang.analysis_schema")
local CompileGrammar = require("lang.compile_grammar")
local fanout = require("internal.build.compile_fanout")
local Driver = require("lang.driver")
local Fs = require("cosmic.fs")
local withheld = require("lang.withheld")
local sys = require("cosmic.sys")

local record Seed
  --- The Lua of a module and the file it was written from.
  record Module
    --- The path below the root.
    file: string
    code: string
  end

  --- The modules of a tree, each returned once.
  record Program
    --- Returns the compiled module for `name`. Returns nil and "" if the tree has no source for `name` (such as a C
    --- binding or a declaration file). Returns nil and an error message if the compiler refuses the source.
    module: function(name: string): Module?, string
    --- Compiles `name` and every module it requires, one after another, in copies of this process if the host has
    --- enough processors and memory. `module` then returns what those copies produced. This only saves time: any
    --- module not compiled ahead of time is compiled (and refused if invalid) when requested.
    ahead: function(name: string)
    --- Returns the paths below the root that determined the modules requested so far, including both files that were
    --- read and files that were looked for and not found. The bridge (core/bridge.lua) keys the Lua it keeps by these
    --- paths.
    reads: function(): {string}
  end

  --- Compiles `sources` together as `cosmic compile` does ([`CompileGrammar.compile`]).
  compile: function(sources: {CompileGrammar.Source}): {CompileGrammar.Compiled}

  --- Returns a program over the tree at `root`. `declared` holds the in-memory declarations that a boot makes (the
  --- syscall table's, keyed by module name). It is read when a module is requested, so a declaration added after the
  --- program is created is found.
  program: function(root: string, declared: {string: string}): Program
end

--- The files of the tree that declare the standard library's globals.
local PRELUDE <const> = AnalysisSchema.prelude_file()
local STDLIB <const> = AnalysisSchema.stdlib_file()

--- The maximum number of bytes a copy of [`Seed.Program`]'s `ahead` may hold ([`fanout.copies`]), with room to spare,
--- and the minimum number of modules for which a copy is made.
local COPY_BYTES <const> = 768 * 1024 * 1024
local LEAST <const> = 24

--- A module a copy made: its name, file and code.
local MADE <const> = "<s4s4s4"

--- Returns declaration file `file` from the tree at `root` as a source of globals.
local function declaration(root: string, file: string): Driver.Source
  local text = assert(Fs.read(root .. "/" .. file))
  return Driver.declarations(CompileGrammar.module_of(file), file, text, {})
end

--- Formats a syntax error as one line matching the checker's error format.
local function line_of(file: string, p: Driver.Problem): string
  return file .. ":" .. tostring(p.y) .. ":" .. tostring(p.x) .. ": syntax error: " .. p.msg
end

--- @entry core/bridge.lua's first stage
function Seed.compile(sources: {CompileGrammar.Source}): {CompileGrammar.Compiled}
  return CompileGrammar.compile(sources)
end

function Seed.program(root: string, declared: {string: string}): Seed.Program
  local prelude, stdlib = declaration(root, PRELUDE), declaration(root, STDLIB)
  -- Both global files must declare themselves as language declarations, as a tree's build requires
  -- ([`Driver.naming`]). If either fails, the seed refuses every requested module, because a seed that cannot trust
  -- its globals types nothing. The seed reads other declaration files on demand (below) instead of walking the tree.
  -- The build that follows the seed's stage lists every file and checks each declaration with the same helper.
  local globals_refused = ""
  for _, each in ipairs({ prelude, stdlib }) do
    local complaint = Driver.naming(each.filename, each.text, true)
    if complaint ~= "" and globals_refused == "" then
      globals_refused = complaint
    end
  end
  local build = Driver.new({
    globals = { prelude, stdlib }, types = false,
    -- Applies the tree build's globals adjustment so the seed refuses uses of withheld names just as a tree build
    -- does.
    adjust = withheld.adjust,
  })
  --- Cached sources for requested modules and module names absent from the tree, so each file is read once.
  local sources: mut {string: Driver.Source} = {}
  local absent: mut {string: boolean} = {}
  --- Reasons a module name is rejected: either both a declaration file and a source file exist (from
  --- [`Driver.pairing`]), or a declaration file names no kind (from [`Driver.naming`]).
  local paired: mut {string: string} = {}
  local looked_for: mut {string} = { PRELUDE, STDLIB }
  build:provide(function(name: string): Driver.Source?
    local held = sources[name]
    if held ~= nil then
      return held
    elseif absent[name] == true then
      return nil
    end
    local text = declared[name]
    if text ~= nil then
      local made = Driver.source(name, name:gsub("%.", "/") .. ".d.tl", text, "decl")
      sources[name] = made
      return made
    end
    local first: string? = nil
    local first_text = ""
    local others: mut {string} = {}
    -- A module is either a declaration or a source, never both. A module with both is refused when requested, just as
    -- a build refuses it ([`lang.driver.declared`]). A declaration that does not state what it is is also refused
    -- ([`lang.driver.naming`]).
    for _, file in ipairs(Driver.candidates(name)) do
      looked_for[#looked_for + 1] = file
      if first == nil then
        local read, _ = Fs.read(root .. "/" .. file)
        if read ~= nil then
          first, first_text = file, read
        end
      else
        local there_status, _ = Fs.status(root .. "/" .. file)
        local there = there_status ~= nil and there_status.exists
        if there == true then
          others[#others + 1] = file
        end
      end
    end
    if first == nil then
      absent[name] = true
      return nil
    end
    -- The declaration comes first among the candidates, so a pair is a declaration first and a source after it.
    local code: string? = nil
    for _, file in ipairs(others) do
      if code == nil and file:match("%.d%.tl$") == nil then
        code = file
      end
    end
    if first:match("%.d%.tl$") ~= nil and code ~= nil then
      paired[name] = Driver.pairing(first, code, name)
    end
    local twin = others[1]
    if first:match("%.d%.tl$") ~= nil and paired[name] == nil and twin ~= nil and twin:match("%.d%.tl$") ~= nil then
      paired[name] = AnalysisSchema.sharing(first .. " and " .. twin, name)
    end
    if first:match("%.d%.tl$") ~= nil and paired[name] == nil then
      local unnamed = Driver.naming(first, first_text, true)
      if unnamed ~= "" then
        paired[name] = unnamed
      end
    end
    local made = Driver.source(name, first, first_text, if first:match("%.d%.tl$") ~= nil then "decl" else "tl" end)
    sources[name] = made
    return made
  end)
  --- Returns the compiled Lua and file path for `name`, or nil and an error message.
  local function module(name: string): Seed.Module?, string
    if globals_refused ~= "" then
      return nil, globals_refused
    end
    local found = build:parsed(name)
    if found == nil then
      return nil, ""
    end
    local refused = paired[name]
    if refused ~= nil then
      return nil, refused
    end
    local file = found.source.filename
    -- A declaration file that does not parse is reported too: it has no Lua, but the modules that require it are typed by it.
    if found.broken then
      local said = ""
      for _, p in ipairs(found.syntax) do
        said = said .. (if said == "" then "" else "\n" end) .. line_of(file, p)
      end
      return nil, said
    end
    if found.source.dialect == "decl" then
      return nil, ""
    end
    build:lower({ name })
    local result = build:result(name, true)
    if result == nil then
      return nil, file .. ": the build refused the module " .. name .. " (a require cycle?)"
    end
    local emitted = CompileGrammar.emit(build, result, false, true, true)
    -- What is written is all that a boot needs of the module: its syntax and scopes are not held while the rest load.
    build:retire(name)
    if emitted.code == nil then
      return nil, file .. ": the generator wrote no Lua: " .. emitted.trouble
    end
    return { file = file, code = emitted.code }, ""
  end
  --- What the copies made, by module.
  local ready: mut {string: Seed.Module} = {}
  --- Adds to `into` each module reachable from `name` that emits Lua, placing required modules first.
  local function reach(name: string, seen: mut {string: boolean}, into: mut {string})
    if seen[name] == true then return end
    seen[name] = true
    local found = build:parsed(name)
    if found == nil or found.broken or found.source.dialect == "decl" then return end
    for _, required in ipairs(found.chunk.requires) do
      reach(required.module, seen, into)
    end
    into[#into + 1] = name
  end
  local function ahead(name: string)
    if globals_refused ~= "" then return end
    local names: mut {string} = {}
    reach(name, {}, names)
    local copies = fanout.copies(#names, sys.cpu_count(), COPY_BYTES, nil, LEAST)
    if copies == 0 then return end
    -- Lowered once here, and not in each copy.
    build:lower({ name })
    local dir, _ = Fs.mkdtemp("cosmic-seed-")
    if dir == nil then return end
    local ran = fanout.run(copies, function(copy: integer)
      local before = #looked_for
      local parts: mut {string} = {}
      for index = copy, #names, copies do
        local each = assert(names[index])
        local made, _ = module(each)
        if made ~= nil then parts[#parts + 1] = string.pack(MADE, each, made.file, made.code) end
      end
      -- Parsing and lowering read every file. If a copy reads another file, `reads` would not list it. The copy then
      -- fails, and this process compiles its modules.
      assert(#looked_for == before, "a copy read a file that its process did not")
      assert(Fs.write(dir .. "/" .. tostring(copy), table.concat(parts)))
    end)
    for copy = 1, copies do
      local text = ""
      if ran.ended[copy] == true then
        local read, _ = Fs.read(dir .. "/" .. tostring(copy))
        text = read or ""
      end
      local at = 1
      while at <= #text do
        local each, file, code, after = string.unpack(MADE, text, at)
        ready[tostring(each)] = { file = tostring(file), code = tostring(code) }
        build:retire(tostring(each))
        at = assert(math.tointeger(after))
      end
    end
    local _, _ = Fs.remove_tree(dir)
  end
  return {
    module = function(name: string): Seed.Module?, string
      local made = ready[name]
      if made ~= nil then
        ready[name] = nil
        return made, ""
      end
      return module(name)
    end,
    ahead = ahead,
    reads = function(): {string} return looked_for end,
  }
end

return Seed
