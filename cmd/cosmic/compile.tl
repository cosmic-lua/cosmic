--- `cosmic compile` emits Lua source for `.tl` files, one output per file, using this binary's carried compiler
--- ([`lang.compile_grammar`]). It reads only the given files and the `cosmic.*` modules the binary carries,
--- never the surrounding tree. Because of that, a released binary runs in any directory and can compile the tool's
--- own source to seed a boot.
---
--- Type errors do not stop output. Each type error is reported and the Lua is still written: a count per file goes to
--- standard error, and `--errors` prints each error as `file:line:column: message`. Only a syntax error stops the
--- run. On a syntax error, nothing is written for any file, each error is printed as `file:line:column: message`, and
--- the exit code is 4 (the same as a compile failure elsewhere). Every file is parsed before any file is written, so
--- a refusal never leaves partial output.
---
--- The emitted Lua is raw: each file's text as the generator writes it, with no wrapper and nothing joining files
--- together. Each file is checked as the module named by its path below `--root` (the working directory by default,
--- so [`lang/flow.tl`] is [`lang.flow`]). Paths may be absolute, and a path outside the root is refused. A `require`
--- of another named file resolves to that file's text, so the parts of a program see each other's types as they do in
--- a boot compile.
---
--- Unlike `cosmic fix` or a build, this command runs only the checker and the generator. It does not run
--- [`Shape.record_of`]'s resolution, check contracts, or hold a file to the tree's other rules.
---
--- The named files are the whole program. Any `.d.tl` file among them declares the globals every file may use, and
--- must carry `--- @kind binding`. Only the build of cosmic's own tree uses `--- @kind language`. Any `cosmic.*`
--- module that no named file provides is the module this binary carries. With no `.d.tl` file named, this command
--- checks the files against the globals this binary carries, as `cosmic --standalone` does. In that case, `--errors`
--- lists what `--standalone` would refuse, while the command still exits 0 and writes the Lua. On a syntax error, it
--- refuses the input and writes nothing. For any other error, it reports the error and still writes the Lua.
---
--- `--pack` instead compiles whole programs as a run of each file does, and writes them to one file that a run takes them from
--- ([`internal.build.compiled_pack`]). An error in a program is then refused.
---
--- Like `cosmic json`, it prints no summary. Without `-o`, it writes the Lua of a single file to standard output. Its
--- exit status reports the result:
---
--- - 0: Lua written, with or without type errors.
--- - 2: refused command line.
--- - 4: syntax error, or a `.d.tl` file whose text a build refuses.
--- - 5: file it cannot read or write.
---
--- After a refusal or a failed write, do not use the `-o` directory. It may still hold files from an earlier run.
--- Errors go to standard error as `cosmic: compile: ...`. Its `spec` (cmd/cosmic/verb_spec.tl) is `bare`.

local Verb = require("cmd.cosmic.help.compile")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local bare = require("internal.build.bare")
local exit_status = require("internal.build.exit_status")
local plural = require("lang.plural")
local verb_spec = require("cmd.cosmic.verb_spec")
local type importer = require("internal.build.importer")
local type Grammar = require("lang.compile_grammar")
local type Ast = require("lang.ast")
local type Scopes = require("lang.scopes")

--- The `cosmic compile` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where `run` writes: what a test stands in for.
  record Io is bare.Io
    --- Standard input, for "-": [`bare.stdin`] when nil.
    stdin?: bare.Stdin
  end
end

local standard: verb.Io = { out = bare.out, err = bare.err }

--- What a command line asks for.
local record Request
  files: {string}
  --- The directory to write `<name>.lua` in, or nil for standard output.
  directory: string?
  --- The file to write a pack of the programs `files` to, or nil to write Lua.
  pack: string?
  errors: boolean
  --- The directory module names are relative to, nil for the working directory.
  root: string?
end

--- Returns the file name of `path`, without its directory.
local function base_of(path: string): string
  return (assert(path:match("([^/]*)$"), "the pattern matches an empty tail at worst"))
end

--- Returns the request for `parsed`, or nil and why it is refused.
local function arguments(parsed: Flags.Parsed): Request?, string
  local request: Request = {
    files = parsed.words,
    directory = parsed.values["-o"],
    pack = parsed.values["--pack"],
    errors = parsed.set["--errors"] == true,
    root = parsed.values["--root"],
  }
  if request.root == "" then
    return nil, "--root needs a directory"
  end
  if #request.files == 0 then
    return nil, "name at least one .tl file to compile"
  end
  if request.pack ~= nil then
    if request.pack == "" then
      return nil, "--pack needs a file to write the programs in"
    end
    if request.directory ~= nil or request.errors or request.root ~= nil then
      return nil, "--pack takes no -o, --errors or --root: it writes one file, refuses each error, and finds the project of each file as a run does"
    end
  end
  if request.directory == "" then
    return nil, "-o needs a directory to write the Lua in"
  end
  local compiled = 0
  for _, path in ipairs(request.files) do
    if not base_of(path):match("%.d%.tl$") then compiled = compiled + 1 end
  end
  if request.directory == nil and request.pack == nil and compiled > 1 then
    return nil, "give -o <dir> to write one .lua per file, or name one file to print its Lua"
  end
  local dashes = 0
  for _, path in ipairs(request.files) do
    if path == "-" then dashes = dashes + 1 end
  end
  if dashes > 1 then
    return nil, "- is named more than once, and standard input is read once: name it once"
  end
  for _, path in ipairs(request.files) do
    if path == "" then return nil, bare.empty_file end
    if request.pack ~= nil and (path == "-" or path:match("%.d%.tl$") ~= nil) then
      return nil, path .. ": --pack takes programs that `cosmic <file.tl>` runs"
    end
    if path ~= "-" and not base_of(path):match("^.+%.tl$") then
      return nil, path .. ": not a .tl source: name the file you want compiled"
    end
  end
  if compiled == 0 then
    return nil, "every file named is a .d.tl, which has no Lua: name a .tl to compile"
  end
  return request, ""
end

--- Returns the path of `path` relative to `root` (both absolute), which names the file to the checker, or nil if
--- `path` is outside `root`.
local function below(path: string, root: string): string?
  local prefix = if root == "/" then "/" else root .. "/" end
  if path:sub(1, #prefix) ~= prefix then return nil end
  return path:sub(#prefix + 1)
end

--- Returns system error `why` prefixed with `path`, unless `why` already starts with `path`.
local function said(path: string, why: string): string
  if why:sub(1, #path) == path then return why end
  return path .. ": " .. why
end

--- Returns the formatted error line for `e` in `path`.
local function located(path: string, e: Grammar.Problem): string
  local line = path .. ":" .. tostring(e.y) .. ":" .. tostring(e.x) .. ": " .. e.msg
  if e.fix ~= "" then
    line = line .. " (" .. e.code .. "): " .. e.fix
  end
  if e.code == "module_not_found" or e.code == "require_unknown" then
    line = line .. " -- if it is one of the files you compile, pass that file too; " ..
      "if its name is rooted at another directory, set --root to that directory"
  end
  return line
end

--- Compiles the programs `files` as `cosmic <file>` does, and writes them to `pack` ([`internal.build.compiled_pack`]).
local function packed(files: {string}, pack: string, complain: function(string)): integer
  local standalone = require("internal.build.standalone")
  local RunRoot = require("cmd.cosmic.run_root")
  local all: mut {standalone.Compiles} = {}
  for i, file in ipairs(files) do
    local source, why = Fs.read(file)
    if source == nil then
      complain(said(file, tostring(why)))
      return bare.undone
    end
    local root, no_root = RunRoot.of(file)
    if root == nil then
      complain(no_root)
      return bare.undone
    end
    local name, unnamed = RunRoot.module_of(root.dir, file)
    if name == nil then
      complain(unnamed)
      return bare.refused
    end
    local reached = standalone.reached(file, name, source, root.dir)
    if reached == nil then
      complain(file .. ": a run of it builds its project (`cosmic help run`), so it cannot be packed")
      return bare.refused
    end
    local outcome: importer.Outcome = { refused = false }
    local compiles, trouble = standalone.compiled(reached, outcome)
    if compiles == nil then
      complain(trouble)
      return if outcome.refused then exit_status.uncompiled else bare.undone end
    end
    all[i] = compiles
  end
  local text = standalone.packed(all)
  if text == nil then
    complain("this cosmic has no boot hash, by which a run finds a compiled program: use a complete one")
    return bare.undone
  end
  local ok, why = Fs.write_output(pack, text)
  if not ok then
    complain(said(pack, tostring(why)))
    return bare.undone
  end
  return bare.ok
end

--- Runs the line Flags.dispatch read (`read`), reading and writing through `to`, as [`verb.run`] says.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  local line = read.line
  local complain = bare.complainer("compile", to.err)
  local refuse = Flags.refuser(Verb, "cosmic compile", complain)
  local request, trouble = arguments(line)
  if request == nil then
    return refuse(trouble)
  end
  local pack = request.pack
  if pack ~= nil then return packed(request.files, pack, complain) end

  local root, root_why = Fs.absolute(request.root or ".")
  if root == nil then
    complain(tostring(root_why) .. ": --root must name a directory that exists")
    return bare.undone
  end
  local is_directory_status, _ = Fs.status(root)
  local is_directory = is_directory_status ~= nil and is_directory_status.is_dir
  if is_directory ~= true then
    complain(root .. ": --root must name a directory, not a file")
    return bare.undone
  end
  --- The files in the order given, each with the name the checker knows
  --- it by.
  local todo: mut {Grammar.Source} = {}
  local skipped: mut {string} = {}
  --- The file given for each module name, and for each resolved path.
  local holders: mut {string:string} = {}
  local holder_is_declaration: mut {string:boolean} = {}
  local resolved: mut {string:string} = {}
  local bases: mut {string:string} = {}
  for _, given in ipairs(request.files) do
    -- "-" is standard input, compiled as the module stdin at the root and named so in each message.
    local path = if given == "-" then "stdin.tl" else given end
    local text, why = bare.input(given, to.stdin or bare.stdin, function(file: string): string?, string
      local found, read_why = Fs.read(file)
      if found == nil then
        return nil, said(file, tostring(read_why)) .. ": check the path, which is read from this directory"
      end
      return found, ""
    end)
    if text == nil then
      complain(why)
      return bare.undone
    end
    local relative = path
    if given == "-" then
      resolved["-"] = path
    else
      local absolute, absolute_why = Fs.absolute(path)
      if absolute == nil then
        complain(tostring(absolute_why))
        return bare.undone
      end
      local same = resolved[absolute]
      if same ~= nil then
        complain(path .. " and " .. same .. " are the same file, named twice: name it once")
        return bare.refused
      end
      resolved[absolute] = path
      local below_root = below(absolute, root)
      if below_root == nil then
        complain(path .. ": " .. absolute .. " is not under " .. root ..
            ": pass --root <dir> naming a directory above it, or a path below the current directory")
        return bare.refused
      end
      relative = below_root
    end
    local name = require("lang.compile_grammar").module_of(relative)
    local declaration = base_of(path):match("%.d%.tl$") ~= nil
    local holder = holders[name]
    if holder ~= nil then
      local Driver = require("lang.driver")
      if holder_is_declaration[name] == declaration then
        local first, second = holder, path
        if second < first then first, second = second, first end
        complain(require("lang.analysis_schema").sharing(first .. " and " .. second, name) ..
            ", or compile them in two runs")
      elseif declaration then
        complain(Driver.pairing(path, holder, name))
      else
        complain(Driver.pairing(holder, path, name))
      end
      return bare.refused
    end
    holders[name] = path
    holder_is_declaration[name] = declaration
    if declaration then
      skipped[#skipped + 1] = path
    else
      local base = base_of(path)
      local twin = bases[base]
      if twin ~= nil then
        complain(path .. " and " .. twin .. " would both be written as " ..
            base:gsub("%.tl$", ".lua") .. ": compile them in two runs, to two directories")
        return bare.refused
      end
      bases[base] = path
    end
    todo[#todo + 1] = { path = path, relative = relative, text = text, declaration = declaration }
  end
  if #skipped > 0 then
    complain(table.concat(skipped, ", ") .. ": declares globals and types and has no Lua, so none is written; " ..
        "it still provides types when required")
  end

  -- The `cosmic.*` modules are the binary's own. With no `.d.tl` named, the files are checked as in a standalone run,
  -- using its globals too ([`lang.alone`]'s `options`). Type errors are still listed, not refused.
  local Alone = require("lang.alone")
  local options, options_why = Alone.options()
  if options == nil then
    complain(options_why)
    return bare.undone
  end
  -- A file named for a module of the language is checked as the project's and run as the binary's.
  local entries: mut {{string}} = {}
  for _, source in ipairs(todo) do
    entries[#entries + 1] = { source.relative, source.text }
  end
  -- Refuse a declaration beside a source of its module, or one that does not declare its kind, as a build does
  -- ([`lang.driver.declared`]). The given files belong to a project and carry no language declarations.
  local declared = require("lang.driver").declared(entries, function(_path: string): boolean
    return false
  end, false)
  if declared ~= "" then
    -- A declaration's own text is refused, as a build refuses it: it does not compile.
    complain(declared)
    return exit_status.uncompiled
  end
  local TreeProgram = require("lang.tree_program")
  local library = TreeProgram.library_modules(options.globals)
  local reserved = TreeProgram.reserved(entries, library)
  if reserved ~= "" then
    complain(reserved)
    return bare.refused
  end
  local ProjectRefusals = require("lang.project_refusals")
  local standalone: Grammar.Standalone = {
    globals = options.globals.sources, adjust = options.globals.adjust, library = library, standard = Alone.carried(),
    refusals = function(chunk: Ast.Chunk, scoped: Scopes.Scoped): {Grammar.Problem}
      local found: mut {Grammar.Problem} = {}
      for _, at in ipairs(ProjectRefusals.places(chunk, scoped, Alone.kept)) do
        found[#found + 1] = { code = at.code, msg = at.msg, fix = at.fix, y = at.y, x = at.x, offset = at.offset }
      end
      return found
    end,
  }
  local made = require("lang.compile_grammar").compile(todo, nil, standalone)
  local refused = false
  for _, compiled in ipairs(made) do
    for _, e in ipairs(compiled.syntax_errors) do
      complain(located(compiled.path, e))
    end
    if #compiled.syntax_errors > 0 then
      complain(compiled.path .. ": syntax error, so no Lua was written for any file: fix the line named above " ..
          "(type errors never stop a compile)")
      refused = true
    elseif compiled.trouble ~= "" then
      complain(compiled.path .. ": the generator wrote no Lua: " .. compiled.trouble)
      refused = true
    end
  end
  if refused then return exit_status.uncompiled end

  for _, compiled in ipairs(made) do
    local count = #compiled.type_errors
    if request.errors then
      for _, e in ipairs(compiled.type_errors) do
        complain(located(compiled.path, e))
      end
    end
    if count > 0 then
      complain(compiled.path .. ": " .. plural.count(count, "type error") ..
          (if compiled.declaration then ", a declaration file, which has no Lua" else ", the Lua is written anyway" end) ..
          (if request.errors then "" else " (--errors lists them)" end))
    end
  end

  local directory = request.directory
  if directory ~= nil then
    local ok, why = Fs.mkdirs(directory)
    if not ok then
      complain(said(directory, tostring(why)) .. ": name a directory this run can create")
      return bare.undone
    end
  end
  for _, compiled in ipairs(made) do
    local code = compiled.code
    if code == nil then
      -- A declaration file: it has no Lua.
    elseif directory == nil then
      if not bare.delivered(complain, to.out(code)) then return bare.undone end
    else
      local target = directory:gsub("/+$", "") .. "/" .. base_of(compiled.path):gsub("%.tl$", ".lua")
      local ok, why = Fs.write(target, code, Fs.output_mode(target))
      if not ok then
        complain(said(target, tostring(why)) .. ": name a directory this run can write in")
        return bare.undone
      end
    end
  end
  return bare.ok
end

--- Runs the command line `argv`, `compile` at slot 1, and returns the
--- exit code. `streams` is where it writes: what a test stands in for.
function verb.run(argv: {string}, streams?: verb.Io): integer
  local to = streams or standard
  return verb_spec.run("compile", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `compile` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads the files it is given and the binary's own
--- modules, never the tree, so it is never stale-checked.
verb.spec = {
  name = "compile",
  guide = "more quick tools",
  tests = { "cmd.cosmic.compile_test", "cmd.cosmic.compile_grammar_test", "cmd.cosmic.compile_tool_test", "cmd.cosmic.compile_pack_tool_test" },
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  exits = "`compile` prints the Lua of one file or writes one .lua per file under `-o`, or a file of whole programs with `--pack`. It exits 0 when the Lua is written, 2 for a refused command line, 4 for a syntax error, a `.d.tl` that the build refuses, or any error with `--pack`, and 5 for a read or write failure.",
  passthrough = "its output is the Lua asked for, so its exit status is the verdict (cmd/cosmic/compile_test.tl)",
}

return verb
