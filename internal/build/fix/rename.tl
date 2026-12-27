--- `cosmic fix --rename Old=new`: renames a module's member, a field of a record a module declares, or a method of a
--- class, at its declaration and at each place `cosmic uses` finds ([`cosmic.doc`]'s [`Doc.uses`]): a read or a call
--- through the module, an alias of it, or a value the checker typed, and each link to it in a comment or a Markdown file.
--- The rest of the run is the fix it is part of. Where it names no paths, that covers the files written and each Teal file that binds the module by
--- `require`, which it lays out and builds, so a place left there fails that build at its line. In cosmic's own
--- tree a tool rebuilt from the renamed files does that, and a place left in a module it carries fails the rebuild.
---
--- An edit is made only where it names one place. On a line of code that is a `.old` or `:old` after a name: the only one
--- of the line, or each one after a name that the file binds to the module by `require`, or, in the file
--- that declares it, after the member's own record. A line with more than one and none of those is left as it was. Once those are written, each place the checker
--- refuses because the record or class has nothing of the old name is renamed too: a key of a table literal, a read, a
--- write, or a call of a class's method. A line left before is told where none of its places was renamed so. A place on a
--- union is renamed where every member has the field from the renamed one's interface. Elsewhere it is not, because the
--- name is that of the other members too: the build after names it.
---
--- A type that lists the interface of a renamed field, itself or through another interface, has the field too: it is
--- renamed where such a type declares it, writes it as a method or defines it (`function M.old`), at its places and at each
--- link to it. Where
--- such a type has the new name, or has the old one from another interface as well, the rename is refused before it writes.
---
--- A file that runs on the pinned release ([`Rename.pinned`]) keeps the old name, the one that release has, and each of
--- its lines that needs an edit is told. A member such a file declares is renamed there as anywhere.
---
--- A Teal code block of a Markdown file is not changed: each line of one with `.old` or `:old` is told, in the files that
--- name the module or a type that has the member.
local Ast = require("lang.ast")
local Clock = require("cosmic.clock")
local Doc = require("cosmic.doc")
local Driver = require("internal.build.driver")
local Fs = require("cosmic.fs")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local Pipeline = require("internal.build.pipeline")
local Put = require("internal.build.fix.put")
local Rewrite = require("lang.rewrite")
local Types = require("lang.types")
local Sqlite = require("cosmic.sqlite")
local build_paths = require("internal.build.paths")
local String = require("cosmic.string")
local clock = require("internal.build.clock")
local ignored = require("internal.build.fix.ignored")
local link_files = require("internal.build.link_files")
local voice = require("internal.build.fix_voice")

local record Rename
  type Splice = Rewrite.Splice

  --- What a rename did: each file written, each line left as it was and why (`a.tl:3: ...`), and how many places changed.
  record Done
    --- The module the member is part of, as `require` names it.
    module: string
    written: {string}
    left: {string}
    places: integer
  end
end

local type Splice = Rename.Splice

--- What is told of a line of a file [`Rename.pinned`] names.
local PINNED <const> = "it runs on the pinned release"

--- Which files of the tree at `root` run on the release internal/ci/cosmic-driver.pin names, whose standard library has only a
--- member's old name: the CI driver's (`cmd/ci/`, `internal/ci/`) and what internal/ci/bootstrap-files.txt lists. None in a tree without that list.
function Rename.pinned(root: string): function(file: string): boolean
  local text, _ = Fs.read(root .. "/internal/ci/bootstrap-files.txt")
  local listed: mut {string: boolean} = {}
  for line in String.lines(text or "") do
    listed[String.trim((line:gsub("#.*", "")))] = true
  end
  return function(file: string): boolean
    return text ~= nil and (listed[file] == true or String.starts_with(file, "cmd/ci/") or
      String.starts_with(file, "internal/ci/"))
  end
end

--- The line `argv` without its `--rename`, and with `paths` after it: what a rebuilt tool goes on with.
function Rename.rest(argv: {string}, paths: {string}): {string}
  local out: mut {string} = {}
  local skip, only_paths = false, false
  for _, word in ipairs(argv) do
    if skip then
      skip = false
    elseif only_paths or word == "--" then
      only_paths = true
      out[#out + 1] = word
    elseif word == "--rename" then
      skip = true
    elseif not String.starts_with(word, "--rename=") then
      out[#out + 1] = word
    end
  end
  for _, path in ipairs(paths) do
    out[#out + 1] = path
  end
  return out
end

local KEYWORDS: mut {string: boolean} = {}
for word in ("and break do else elseif end false for function goto if in local nil not or repeat return then true " ..
    "until while"):gmatch("%S+") do
  KEYWORDS[word] = true
end

--- `old` and `new` of `Old=new`, where `new` is a name Lua takes and `old` is not empty.
function Rename.parse(given: string): (string, string) | (nil, string)
  local old, new = given:match("^([^=]+)=([^=]*)$")
  if old == nil or new == nil then
    return nil, "--rename takes Old=new (Money.format=render), not '" .. given .. "'"
  end
  if not new:match("^[%a_][%w_]*$") then
    return nil, "--rename: '" .. new .. "' is no name: write the new last name alone (render, not Money.render)"
  end
  if KEYWORDS[new] == true then
    return nil, "--rename: '" .. new .. "' is a keyword of Lua, so no name"
  end
  return old, new
end

--- The names `source` binds to `module` by `require`: `M` of `local M = require("money")` and of
--- `local type M = require("money")`.
local function aliases(source: string, module: string): mut {string: boolean}
  local out: mut {string: boolean} = {}
  for name, required in source:gmatch("local%s+([%a_][%w_]*)%s*=%s*require%s*%(?%s*[\"']([^\"']+)[\"']") do
    if required == module then out[name] = true end
  end
  for name, required in source:gmatch("local%s+type%s+([%a_][%w_]*)%s*=%s*require%s*%(?%s*[\"']([^\"']+)[\"']") do
    if required == module then out[name] = true end
  end
  return out
end

--- Whether `source` binds any name to `module` by `require` ([`aliases`]): a file where a missed use may hide.
function Rename.binds(source: string, module: string): boolean
  return next(aliases(source, module)) ~= nil
end

--- The splices of the code on line `y` of `tokens`: each `.old` or `:old` there, by the rule of the module's header.
--- Returns why the line was left, when it was.
local function code_splices(tokens: Lexer.Tokens, y: integer, old: string, new: string, owners: {string: boolean},
                            out: mut {Splice}): string?
  local found: mut {integer} = {}
  local owned: mut {integer} = {}
  for i = 2, Lexer.count(tokens) do
    if Lexer.y(tokens, i) == y and Lexer.kind(tokens, i) == "identifier" and Lexer.text(tokens, i) == old then
      local before: string = Lexer.kind(tokens, i - 1)
      if before == "." or before == ":" then
        found[#found + 1] = i
        if i >= 3 and Lexer.kind(tokens, i - 2) == "identifier" and owners[Lexer.text(tokens, i - 2)] == true then
          owned[#owned + 1] = i
        end
      end
    end
  end
  local chosen: {integer} = if #found == 1 then found elseif #owned > 0 then owned else {} end
  if #chosen == 0 then
    if #found == 0 then return "no ." .. old .. " or :" .. old .. " here" end
    return String.counted(#found, "place") .. " name ." .. old .. " here, and none through the module: edit it by hand"
  end
  for _, i in ipairs(chosen) do
    local splice: Splice = { offset = Lexer.offset(tokens, i), length = #old, text = new }
    out[#out + 1] = splice
  end
  return nil
end

--- The splice of the declaration on line `y`: the first `old` there after a `.` or `:` (`function Money.format`) or a
--- `function` (a method in the body of a class), else the first before a `:` (a field, `name: string`) or `=`.
local function declaration_splice(tokens: Lexer.Tokens, y: integer, old: string, new: string, out: mut {Splice}): string?
  local fallback: integer? = nil
  for i = 2, Lexer.count(tokens) do
    if Lexer.y(tokens, i) == y and Lexer.kind(tokens, i) == "identifier" and Lexer.text(tokens, i) == old then
      local before = Lexer.text(tokens, i - 1)
      if before == "." or before == ":" or before == "function" then
        local splice: Splice = { offset = Lexer.offset(tokens, i), length = #old, text = new }
        out[#out + 1] = splice
        return nil
      end
      local after = if i < Lexer.count(tokens) then Lexer.text(tokens, i + 1) else "" end
      if fallback == nil and (after == ":" or after == "=") then fallback = i end
    end
  end
  if fallback ~= nil then
    local splice: Splice = { offset = Lexer.offset(tokens, fallback), length = #old, text = new }
    out[#out + 1] = splice
    return nil
  end
  return "no declaration of " .. old .. " here"
end

--- The offset (from 1) at which line `y` of `source` starts, and the one at which it ends (its newline or the end).
local function line_span(source: string, y: integer): (integer, integer) | (nil, nil)
  local start = 1
  for _ = 2, y do
    local at = source:find("\n", start, true)
    if at == nil then return nil, nil end
    start = at + 1
  end
  local stop: integer = source:find("\n", start, true) or (#source + 1)
  return start, stop
end

--- `name` with the `:` of a method (`Pot:open`) as a `.`: the form [`link_splices`] looks a link up by.
local function dotted(name: string): string
  return (name:gsub(":", "."))
end

--- The splices of each link on line `y` of `source`: a `` `...old` `` span whose text, with `:` read as `.`, is one of
--- `names`, the ways to write the member.
local function link_splices(source: string, y: integer, old: string, new: string, names: {string: boolean},
                            out: mut {Splice}): string?
  local start, stop = line_span(source, y)
  if start == nil then return "no such line" end
  local before = #out
  local at = start
  while at < stop do
    local open = source:find("`", at, true)
    if open == nil or open >= stop then break end
    local close = source:find("`", open + 1, true)
    if close == nil or close >= stop then break end
    local span = source:sub(open + 1, close - 1)
    local mark = span:sub(-#old - 1, -#old - 1)
    if #span > #old and span:sub(-#old) == old and (mark == "." or mark == ":") and
        names[dotted(span)] == true then
      out[#out + 1] = { offset = close - #old, length = #old, text = new }
    end
    at = close + 1
  end
  if #out == before then return "no link to ." .. old .. " here" end
  return nil
end

--- `source` with each splice of `splices` made; they do not overlap.
local function spliced(source: string, splices: {Splice}): string
  local sorted: mut {Splice} = {}
  local seen: mut {integer: boolean} = {}
  for _, s in ipairs(splices) do
    if seen[s.offset] == nil then
      seen[s.offset] = true
      sorted[#sorted + 1] = s
    end
  end
  table.sort(sorted, function(a: Splice, b: Splice): boolean return a.offset < b.offset end)
  return Rewrite.splice(source, sorted)
end

--- The places of one file to rename: its lines of code, of links, and the declaration's line (0 for none).
local record Places
  code: mut {integer: boolean}
  links: mut {integer: boolean}
  mut declared: integer
end

--- The offset of the name of each read or call of `old` in `text` (`p.old`, `p:old()`), by the span of the whole of it:
--- its offset and its length, as `offset:length`. That span is where the checker reports what it refuses of one.
local function named_at(text: string, filename: string, old: string): {string: integer}
  local lexed = Lexer.lex(text, filename)
  local tokens = lexed.tokens
  local out: mut {string: integer} = {}
  Ast.walk(Parser.parse(lexed, filename, "tl").chunk, function(node: Ast.Node): boolean
    if (node.kind == "Field" or node.kind == "MethodCall") and node.name == old then
      local span = Lexer.span(tokens, node.first, node.last)
      -- The name follows the object and its `.` or `:`.
      out[tostring(span.offset) .. ":" .. tostring(span.length)] = Lexer.offset(tokens, node.object.last + 2)
    end
    return true
  end)
  return out
end

--- What tells a declaration from every other of a build: its module and its names.
local function identity(module: string, name: string): string
  return module .. "\n" .. name
end

--- Whether the object of each read or call of `old` in `result` whose span is `offset:length` is a union of types of
--- `covered` alone, nil aside: each has the member from the one interface. A text with places the lowering replaced is
--- left, since the spans of its tree are not the text's.
local function covered_unions(result: Driver.Outcome, covered_keys: {string: boolean}, old: string): {string: boolean}
  local out: mut {string: boolean} = {}
  if #result.splices > 0 then return out end
  local tokens = result.chunk.tokens
  Ast.walk(result.chunk, function(node: Ast.Node): boolean
    if (node.kind == "Field" or node.kind == "MethodCall") and node.name == old then
      local t = result.types[node.object.id]
      if t ~= nil and t.tag == "union" then
        local all = true
        for _, member in ipairs(t.members) do
          if member.tag ~= "named" then
            all = false
          elseif covered_keys[identity(member.decl.module, member.decl.name)] ~= true then
            all = false
          end
        end
        if all then
          local span = Lexer.span(tokens, node.first, node.last)
          out[tostring(span.offset) .. ":" .. tostring(span.length)] = true
        end
      end
    end
    return true
  end)
  return out
end

--- A line of a file the rename left as it was, and why.
local record Left
  file: string
  line: integer
  why: string
end

--- What [`refused_edits`] makes of the tree.
local record Edited
  --- The new text of each file it changes, by path from the root, and how many places it renames.
  texts: {string: string}
  places: integer
  --- The lines it renames a place on, as `file:line`.
  lines: {string: boolean}
  --- The lines with a place it leaves, of files that run on the pinned release.
  left: {Left}
  --- The names of the types the rename covers, as the checker's messages write them.
  types: {string: boolean}
end

--- The types a rename of a field covers: the record it is declared in, and each type below it.
local record Covered
  --- The declarations that are renamed where they declare the name.
  decls: {Types.Decl: boolean}
  --- The name of each covered type, as the checker's messages write it.
  names: {string: boolean}
  --- The [`identity`] of each, which holds after a module is replaced and its declarations are new ones.
  keys: {string: boolean}
end

--- What a rename in the declaration `record` of the module `module` covers, of what `build` has lowered.
local function covered(build: Driver.Build, module: string, record: string): Covered
  local below: mut {Types.Decl: boolean} = {}
  -- Whether `decl` is the renamed one or lists it, through others too. No declaration lists itself.
  local function is_below(decl: Types.Decl): boolean
    local known = below[decl]
    if known ~= nil then return known end
    local found = decl.module == module and decl.name == record
    local body = decl.body
    if not found and body ~= nil then
      for _, super in ipairs(body.supers) do
        if super.tag == "named" and is_below(super.decl) then found = true end
      end
    end
    below[decl] = found
    return found
  end
  local decls: mut {Types.Decl: boolean} = {}
  local names: mut {string: boolean} = { [record] = true }
  local keys: mut {string: boolean} = {}
  for _, entry in pairs(build.program.entries) do
    local decl = entry.decl
    if decl ~= nil and is_below(decl) then
      names[Types.decl_name(decl)] = true
      decls[decl] = true
      keys[identity(decl.module, decl.name)] = true
    end
  end
  return { decls = decls, names = names, keys = keys }
end

--- The offset of `old` at each place of `result`, a module lowered, that declares it in a type of `decls`: a field, a
--- method of a class, or a `function R.old`.
local function declared_at(result: Driver.Outcome, decls: {Types.Decl: boolean}, old: string): {integer}
  local lowered = result.lowered
  local out: mut {integer} = {}
  if lowered == nil then return out end
  local tokens = result.chunk.tokens
  local paths: mut {string: boolean} = {}
  for _, decl in pairs(lowered.decls) do
    if decls[decl] == true then paths[identity(decl.module, decl.name)] = true end
  end
  if next(paths) == nil then return out end
  Ast.walk(result.chunk, function(node: Ast.Node): boolean
    if node.kind == "Record" or node.kind == "Interface" or node.kind == "Class" then
      local decl = lowered.decls[node.id]
      if decl ~= nil and decls[decl] == true then
        for _, member in ipairs(node.members) do
          if (member.kind == "FieldDecl" or member.kind == "Method") and member.name.name == old then
            local at = Lexer.offset(tokens, member.name.first)
            out[#out + 1] = at
          end
        end
      end
    elseif node.kind == "Function" then
      -- What the first name is bound to: two scopes may each declare a type of the name.
      local bound = node.path[1]!.binding
      local entry = if bound ~= nil then lowered.entries[bound] else nil end
      if entry == nil then return true end
      local names: mut {string} = { table.unpack(entry.names) }
      for i = 2, #node.path - 1 do
        names[#names + 1] = node.path[i]!.text
      end
      if node.path[#node.path]!.text == old and paths[identity(entry.module, table.concat(names, "."))] == true then
        local at = Lexer.offset(tokens, node.path[#node.path]!.first)
        out[#out + 1] = at
      end
    end
    return true
  end)
  return out
end

--- A build over the tree at `root` (its standing `own`), as the run staged it.
local function staged(root: string, own: boolean): (Pipeline.Built) | (nil, string)
  local options, options_trouble = Pipeline.options(root, own)
  if options == nil then return nil, options_trouble end
  local db, open_trouble = Sqlite.open(build_paths.resolve(root).working)
  if db == nil then return nil, tostring(open_trouble) end
  local built, built_trouble = Pipeline.build(db, options)
  local _, _ = db:close()
  if built == nil then return nil, built_trouble end
  return built
end

--- The module of the file `file` in `built`, "" where it has none.
local function module_of(built: Pipeline.Built, file: string): string
  for _, source in ipairs(built.index.sources) do
    if source.filename == file then return source.module end
  end
  return ""
end

--- The name of the interface `decl` has the field `name` from, itself aside, that is none of `skip`: nil for none.
local function inherited_from(decl: Types.Decl, name: string, skip: {Types.Decl: boolean}): string?
  local body = decl.body
  if body == nil then return nil end
  for _, super in ipairs(body.supers) do
    if super.tag == "named" then
      local listed = super.decl
      local held = listed.body
      if held ~= nil and skip[listed] ~= true then
        for _, field in ipairs(held.fields) do
          if field.name == name then return listed.name end
        end
      end
      local found = inherited_from(listed, name, skip)
      if found ~= nil then return found end
    end
  end
  return nil
end

--- Whether `text` may declare a type that lists an interface: `record R is I`, `class C<T> is I`.
local function lists_any(text: string): boolean
  for _, kind in ipairs({ "record", "class", "interface" }) do
    local head = "%f[%w_]" .. kind .. "%s+[%a_][%w_]*%s*"
    if text:find(head .. "%f[%w_]is%f[^%w_]") ~= nil or text:find(head .. "%b<>%s*is%f[^%w_]") ~= nil then
      return true
    end
  end
  return false
end

--- Why the field `old` of `record`, which the file `declared` declares, cannot be renamed to `new` in the types that have
--- it from there, or nil. One that has `new` already would have two fields made one, and one that has `old` from another
--- interface too would have it by both names: the build after may pass with either.
local function unfit(built: Pipeline.Built, declared: string, record: string, old: string, new: string): string?
  local build = built.build
  local due: mut {string} = {}
  for _, source in ipairs(built.index.sources) do
    -- A type below may be in a file that names neither field.
    if source.filename == declared or (source.dialect == "tl" and lists_any(source.text)) then
      due[#due + 1] = source.module
    end
  end
  build:lower(due)
  local module = module_of(built, declared)
  local types = covered(build, module, record).decls
  local found: mut {string} = {}
  for decl in pairs(types) do
    local has = (build.program.statics[decl] or {})[new] ~= nil
    local body = decl.body
    if body ~= nil then
      for _, field in ipairs(body.fields) do
        if field.name == new then has = true end
      end
      for _, method in ipairs(body.methods) do
        if method.name == new then has = true end
      end
    end
    if has or inherited_from(decl, new, types) ~= nil then
      found[#found + 1] = decl.name .. " has a member " .. new .. " already: pick another name"
    elseif decl.module ~= module or decl.name ~= record then
      local other = inherited_from(decl, old, types)
      if other ~= nil then
        found[#found + 1] = decl.name .. " has " .. old .. " from " .. other .. " too: rename them by hand"
      end
    end
  end
  table.sort(found)
  return found[1]
end

--- Renames `old` to `new` at each key of a table literal, each read, each write and each call of a method that the
--- checker refuses, once the first edits are written, because `record` (`Invoice.Line`) has no field `old`: in each Teal
--- file of the tree at `root` whose text names `old`. No row of `uses` gives these places as
--- [`Rename.run`] reads them. A place on a union is passed over, for the build after to name, unless every member is a
--- type of [`covered`]. Before that it renames each declaration of `old` left in `record`, which `declared` declares, and
--- in each type that lists it ([`covered`]).
---
--- The files are checked over `built`, the build the run staged, with the texts as they now stand, and a file that is changed is
--- checked again: of `p:old():old()` the checker refuses the first call alone until it is renamed. A file `keeps` names
--- is not changed: its places are in what it returns.
local function refused_edits(built: Pipeline.Built, root: string, declared: string, record: string, old: string,
                             new: string, keeps: function(file: string): boolean): Edited
  local build = built.build
  local word = "%f[%w_]" .. old .. "%f[^%w_]"
  local due: mut {string} = {}
  local texts: mut {string: string} = {}
  local files: mut {string: string} = {}
  for _, source in ipairs(built.index.sources) do
    -- A template or a guide holds a module made from its text, which is not what the file holds.
    if source.dialect == "tl" and source.filename:find("%.tl$") ~= nil then
      local text, _ = Fs.read(root .. "/" .. source.filename)
      if text ~= nil then
        -- The declaring file is replaced though it may not name `old` any more: the others are checked against it.
        if text ~= source.text then local _ = build:replace(source.module, text) end
        if text:find(word) ~= nil then
          due[#due + 1] = source.module
          texts[source.module] = text
          files[source.module] = source.filename
        end
      end
    end
  end
  local field = "`" .. old .. "`"
  local edited: mut {string: string} = {}
  local lines: mut {string: boolean} = {}
  local kept: mut {Left} = {}
  local count = 0
  --- Makes `splices` in the text of the file of `module`. One that `keeps` the old name is so checked again, to find the
  --- rest of its places, but the edit is none of the tree's.
  local function edit(module: string, splices: {Splice})
    local text, file = texts[module]!, files[module]!
    texts[module] = spliced(text, splices)
    if keeps(file) then
      for _, splice in ipairs(splices) do
        local _, above = text:sub(1, splice.offset - 1):gsub("\n", "")
        kept[#kept + 1] = { file = file, line = above + 1, why = PINNED }
      end
      return
    end
    for _, splice in ipairs(splices) do
      -- The line of the name, as `uses` gives it: an expression may start on one before.
      local _, above = text:sub(1, splice.offset - 1):gsub("\n", "")
      lines[file .. ":" .. tostring(above + 1)] = true
    end
    count = count + #splices
    edited[file] = texts[module]!
  end
  build:lower(due)
  local types = covered(build, module_of(built, declared), record)
  local redeclared: mut {string} = {}
  for _, module in ipairs(due) do
    local result = build:result(module, false)
    if result == nil then continue end
    local splices: mut {Splice} = {}
    for _, at in ipairs(declared_at(result, types.decls, old)) do
      splices[#splices + 1] = { offset = at, length = #old, text = new }
    end
    if #splices > 0 then
      edit(module, splices)
      redeclared[#redeclared + 1] = module
    end
  end
  for _, module in ipairs(redeclared) do
    local _ = build:replace(module, texts[module]!)
  end
  while #due > 0 do
    build:lower(due)
    local again: mut {string} = {}
    for _, module in ipairs(due) do
      local result = build:result(module, true)
      local text, file = texts[module]!, files[module]!
      local splices: mut {Splice} = {}
      local names: {string: integer}? = nil
      local unions: {string: boolean}? = nil
      if result == nil then continue end
      -- The places of this file found so far, by offset: a place may be refused twice.
      local met: mut {integer: boolean} = {}
      for _, problem in ipairs(result.errors) do
        local code, msg = tostring(problem.code), problem.msg
        local at: integer? = nil
        -- The checker words the refusal of a union so: `open` is not a field of `Pot`, a member of `Jar | Pot`.
        local union = msg:find(", a member of `", 1, true) ~= nil
        local ours = union
        for name in msg:gmatch("`([^`]*)`") do
          -- The name without its type arguments.
          if types.names[(name:gsub("%b<>", ""))] == true then ours = true end
        end
        if union then
          -- The message writes the members by name, which another type may share: ask their declarations.
          local whole = unions or covered_unions(result, types.keys, old)
          unions = whole
          ours = whole[tostring(problem.offset) .. ":" .. tostring(problem.length)] == true
        end
        if ours and msg:find(field, 1, true) ~= nil then
          if code == "literal_unknown" then
            -- A key of a table literal is where the error is.
            if text:find("^" .. old .. "%f[^%w_]", problem.offset) ~= nil then
              at = problem.offset
            end
          elseif code == "field_unknown" then
            local spans = names or named_at(text, file, old)
            names = spans
            at = spans[tostring(problem.offset) .. ":" .. tostring(problem.length)]
          end
        end
        if at ~= nil and met[at] ~= true then
          met[at] = true
          local splice: Splice = { offset = at, length = #old, text = new }
          splices[#splices + 1] = splice
        end
      end
      if #splices > 0 then
        edit(module, splices)
        again[#again + 1] = module
      end
    end
    for _, module in ipairs(again) do
      local _ = build:replace(module, texts[module]!)
    end
    due = again
  end
  return { texts = edited, places = count, lines = lines, left = kept, types = types.names }
end

--- Each line of a Teal code block of a Markdown file below `root` that names `.old` or `:old`, as `file:line`, in the files
--- that name one of `owners` (the module, or a type that has the member). nil and why where the files cannot be listed.
local function block_lines(root: string, old: string, owners: {string}): ({string}) | (nil, string)
  local files, trouble = link_files.walk(root)
  if files == nil then return nil, trouble end
  local left_alone = ignored.of(root)
  local member = "[.:]" .. old .. "%f[^%w_]"
  local out: mut {string} = {}
  for _, file in ipairs(files) do
    if not String.ends_with(file, ".md") or left_alone(file) then continue end
    local text, _ = Fs.read(root .. "/" .. file)
    if text == nil or text:find(member) == nil then continue end
    local named = false
    for _, owner in ipairs(owners) do
      if text:find("%f[%w_]" .. owner:gsub("%p", "%%%0") .. "%f[^%w_]") ~= nil then named = true end
    end
    if not named then continue end
    -- The run of marks that opened the block the line is in, and whether the block is Teal.
    local fence: string? = nil
    local teal = false
    local y = 0
    for line in String.lines(text) do
      y = y + 1
      local run, info = line:match("^%s*(```+)%s*([^`]*)$")
      if run == nil then run, info = line:match("^%s*(~~~+)%s*(.*)$") end
      if fence == nil then
        if run ~= nil and info ~= nil then
          fence, teal = run, info:match("^%w+") == "teal"
        end
      elseif run ~= nil and info == "" and run:sub(1, #fence) == fence then
        fence = nil
      elseif teal and line:find(member) ~= nil then
        out[#out + 1] = file .. ":" .. tostring(y)
      end
    end
  end
  return out
end

--- What a link to the member `entry`, whose own name is `last`, may write, in a file that binds its module to each of
--- `bound`: with the module, through the record, or through one of those names. A form of `shared` names a member of
--- another type too, so it is none of them without the module or such a name.
local function link_names(entry: Doc.Entry, last: string, bound: {string: boolean},
                          shared: {string: boolean}): mut {string: boolean}
  local names: mut {string: boolean} = {
    [dotted(entry.module .. "." .. entry.symbol)] = true,
    [dotted(entry.module .. "." .. entry.source_symbol)] = true }
  for _, bare in ipairs({ entry.symbol, entry.source_symbol }) do
    if shared[bare] ~= true then names[dotted(bare)] = true end
  end
  local rest = entry.symbol:sub(1, #entry.symbol - #last)
  for alias in pairs(bound) do
    names[dotted(alias .. "." .. rest .. last)] = true
  end
  return names
end

--- The forms of the member `entry`, its module aside, that name a member the file `file` declares too: written there, such
--- a form is that member's.
local function declared_forms(view: Doc.View, entry: Doc.Entry, file: string): ({string: boolean}) | (nil, string)
  local out: mut {string: boolean} = {}
  for _, form in ipairs({ entry.symbol, entry.source_symbol }) do
    local others, trouble = Doc.exact(view, form)
    if others == nil then return nil, tostring(trouble) end
    for _, other in ipairs(others) do
      if other.file == file then out[form] = true end
    end
  end
  return out
end

--- The member of a type below the renamed one's interface.
local record Below
  member: Doc.Entry
  --- The forms of it, its module aside, that a member the rename leaves is written as too.
  shared: {string: boolean}
end

--- Adds to `places` the links to the member `last` of each type below `record`, one it declares or has from the
--- interface, and returns those members.
local function links_below(view: Doc.View, built: Pipeline.Built, entry: Doc.Entry, record: string, last: string,
                           places: function(file: string): Places): (mut {Below}) | (nil, string)
  local members: mut {Doc.Entry} = {}
  -- Each member the rename covers, as `module` and symbol.
  local renamed: mut {string: boolean} = { [identity(entry.module, entry.symbol)] = true }
  local types = covered(built.build, module_of(built, entry.file), record)
  for decl in pairs(types.decls) do
    local written = decl.name .. "." .. last
    local found, trouble = Doc.exact(view, decl.module .. "." .. written)
    if found == nil then return nil, tostring(trouble) end
    for _, one in ipairs(found) do
      local key = identity(one.module, one.symbol)
      if one.module == decl.module and dotted(one.source_symbol) == written and renamed[key] ~= true then
        renamed[key] = true
        members[#members + 1] = one
      end
    end
  end
  local out: mut {Below} = {}
  for _, one in ipairs(members) do
    local uses, uses_trouble = Doc.uses(view, one.module .. "." .. one.symbol)
    if uses == nil then return nil, tostring(uses_trouble) end
    for _, use in ipairs(uses) do
      if use.link and use.module == one.module and use.symbol == one.symbol then
        places(use.from_file).links[use.line] = true
      end
    end
    local shared: mut {string: boolean} = {}
    for _, form in ipairs({ one.symbol, one.source_symbol }) do
      local others, others_trouble = Doc.exact(view, form)
      if others == nil then return nil, tostring(others_trouble) end
      for _, other in ipairs(others) do
        if renamed[identity(other.module, other.symbol)] ~= true then shared[form] = true end
      end
    end
    out[#out + 1] = { member = one, shared = shared }
  end
  return out
end

--- Renames `old` (as `cosmic uses` takes it) to `new` in the tree at `root` (its standing `own`), from the last build's
--- uses.
function Rename.run(root: string, own: boolean, old: string, new: string): (Rename.Done) | (nil, string)
  local started = Clock.monotonic_ns()
  local docs = require("internal.build.docs")
  -- A build of its own, as `cosmic uses` makes, though no build has been made here yet: the uses are its rows.
  local built, build_trouble = require("internal.build.rebuild").here("fix", true)
  if not built then
    return nil, "the tree does not build, so its uses are not known: fix the build first" ..
      (if build_trouble ~= "" then ": " .. build_trouble else "" end)
  end
  local sources = docs.databases()
  local view, view_trouble = docs.view(sources.handles, sources.public)
  if view == nil then return nil, view_trouble end
  local entries, exact_trouble = Doc.exact(view, old)
  if entries == nil then return nil, tostring(exact_trouble) end
  local declared: mut {Doc.Entry} = {}
  for _, e in ipairs(entries) do
    if e.symbol ~= "" and e.file ~= "" then declared[#declared + 1] = e end
  end
  if #declared ~= 1 then
    local names: mut {string} = {}
    for _, e in ipairs(declared) do
      names[#names + 1] = e.module .. " " .. e.symbol
    end
    if #declared == 0 then
      return nil, "'" .. old .. "' names no member a file of the tree declares"
    end
    return nil, "'" .. old .. "' names " .. String.counted(#declared, "member") .. " (" .. table.concat(names, ", ") ..
      "): write it in full"
  end
  local entry = declared[1]
  local last = entry.symbol:match("([%a_][%w_]*)$") or entry.symbol
  if last == new then return nil, entry.symbol .. " is called " .. new .. " already" end
  local sibling = entry.module .. "." .. entry.symbol:sub(1, #entry.symbol - #last) .. new
  local taken, _ = Doc.exact(view, sibling)
  for _, e in ipairs(taken or {}) do
    if e.symbol ~= "" and e.file ~= "" then
      return nil, sibling .. " is declared already (" .. e.file .. ":" .. tostring(e.line) .. "): pick another name"
    end
  end
  local found, uses_trouble = Doc.uses(view, entry.module .. "." .. entry.symbol)
  if found == nil then return nil, tostring(uses_trouble) end
  local files: mut {string: Places} = {}
  local order: mut {string} = {}
  local function places(file: string): Places
    local p = files[file]
    if p == nil then
      p = { code = {}, links = {}, declared = 0 }
      files[file] = p
      order[#order + 1] = file
    end
    return p
  end
  places(entry.file).declared = entry.line
  local pinned = Rename.pinned(root)
  -- A member a pinned file declares is no part of the release: each file that uses it has it from the tree.
  local declared_pinned = pinned(entry.file)
  local function keeps(file: string): boolean
    return not declared_pinned and pinned(file)
  end
  for _, use in ipairs(found) do
    if use.module == entry.module and use.symbol == entry.symbol then
      local p = places(use.from_file)
      if use.link then p.links[use.line] = true else p.code[use.line] = true end
    end
  end
  -- A use through the member's own record in its file: `Money` of `Money.format`. In another file that name may be of
  -- another record.
  local owner = entry.source_symbol:match("^([%a_][%w_]*)[.:]") or ""
  local record_name = entry.source_symbol:match("^(.+)[.:][%a_][%w_]*$")
  local built_tree: Pipeline.Built? = nil
  local tree_trouble = ""
  -- The member of each type that lists the renamed one's interface.
  local below: mut {Below} = {}
  if record_name ~= nil then
    local opened, trouble = staged(root, own)
    if opened == nil then
      tree_trouble = trouble
    else
      built_tree = opened
      local why = unfit(opened, entry.file, record_name, last, new)
      if why ~= nil then return nil, why end
      local found_below, below_trouble = links_below(view, opened, entry, record_name, last, places)
      if found_below == nil then return nil, below_trouble end
      below = found_below
    end
  end
  table.sort(order)
  -- Each type a Markdown file may name the member through: the module, its record, and the types that list that.
  local type_names: mut {string} = { entry.module }
  if record_name ~= nil then type_names[#type_names + 1] = record_name end
  local written: mut {string} = {}
  local left: mut {Left} = {}
  local count = 0
  for _, file in ipairs(order) do
    local p = files[file]!
    if keeps(file) then
      for _, set in ipairs({ p.code, p.links }) do
        for y in pairs(set) do
          left[#left + 1] = { file = file, line = y, why = PINNED }
        end
      end
      continue
    end
    local path = root .. "/" .. file
    local source, read_trouble = Fs.read(path)
    if source == nil then return nil, tostring(read_trouble) end
    local teal = file:match("%.tl$") ~= nil
    local tokens: Lexer.Tokens? = if teal then Lexer.lex(source, file).tokens else nil end
    local owners = aliases(source, entry.module)
    if owner ~= "" and file == entry.file then owners[owner] = true end
    local splices: mut {Splice} = {}
    local function tell(y: integer, why: string?)
      if why ~= nil then
        left[#left + 1] = { file = file, line = y, why = why }
      end
    end
    if p.declared > 0 and tokens ~= nil then
      tell(p.declared, declaration_splice(tokens, p.declared, last, new, splices))
    end
    local lines: mut {integer} = {}
    for y in pairs(p.code) do
      lines[#lines + 1] = y
    end
    table.sort(lines)
    for _, y in ipairs(lines) do
      if y ~= p.declared then
        if tokens ~= nil then
          tell(y, code_splices(tokens, y, last, new, owners, splices))
        else
          tell(y, "no Teal file: edit it by hand")
        end
      end
    end
    local linked: mut {integer} = {}
    for y in pairs(p.links) do
      linked[#linked + 1] = y
    end
    table.sort(linked)
    local own_forms: {string: boolean} = {}
    if file ~= entry.file then
      local forms, forms_trouble = declared_forms(view, entry, file)
      if forms == nil then return nil, forms_trouble end
      own_forms = forms
    end
    local names = link_names(entry, last, owners, own_forms)
    for _, one in ipairs(below) do
      local member = one.member
      -- In its own file a shared form names this member.
      local shared: {string: boolean} = if file == member.file then {} else one.shared end
      for name in pairs(link_names(member, last, aliases(source, member.module), shared)) do
        names[name] = true
      end
    end
    for _, y in ipairs(linked) do
      tell(y, link_splices(source, y, last, new, names, splices))
    end
    if #splices > 0 then
      count = count + #splices
      local why = Put.over(path, source, spliced(source, splices))
      if why ~= "" then return nil, why end
      written[#written + 1] = file
    end
  end
  -- A key of a table literal or a write is no use, and `uses` gives a call of a class's method by another symbol than the
  -- method's own (`Pot.open`, not `Pot:open`), so none is in `files`. Once the declaration is renamed the checker refuses
  -- each of them by the old name, at its place; one on a union stays for the build after.
  if record_name ~= nil and #written > 0 then
    if built_tree == nil then
      voice.say("--rename: no keys, writes nor calls of a method looked for: " .. tree_trouble)
    else
      local more = refused_edits(built_tree, root, entry.file, record_name, last, new, keeps)
      for name in pairs(more.types) do
        type_names[#type_names + 1] = name
      end
      count = count + more.places
      -- The checker told apart the places of a line it renamed one of. Where another of them needs an edit too, the build
      -- after names it, and it does not run while a line is left.
      local still: mut {Left} = {}
      for _, one in ipairs(left) do
        if more.lines[one.file .. ":" .. tostring(one.line)] ~= true then
          still[#still + 1] = one
        end
      end
      for _, one in ipairs(more.left) do
        still[#still + 1] = one
      end
      left = still
      local more_files: mut {string} = {}
      for file in pairs(more.texts) do
        more_files[#more_files + 1] = file
      end
      table.sort(more_files)
      for _, file in ipairs(more_files) do
        local path = root .. "/" .. file
        local was, read_trouble = Fs.read(path)
        if was == nil then return nil, tostring(read_trouble) end
        local why = Put.over(path, was, more.texts[file]!)
        if why ~= "" then return nil, why end
        local seen = false
        for _, w in ipairs(written) do
          if w == file then seen = true end
        end
        if not seen then written[#written + 1] = file end
      end
    end
  end
  if #written > 0 then
    local owners: mut {string} = {}
    for _, name in ipairs(type_names) do
      owners[#owners + 1] = name:match("[^.]+$") or name
    end
    local blocks, blocks_trouble = block_lines(root, last, owners)
    if blocks == nil then
      voice.say("--rename: no Markdown files looked in: " .. blocks_trouble)
    else
      for _, place in ipairs(blocks) do
        voice.say("--rename: " .. place .. ": a code block names ." .. last .. " or :" .. last ..
            ", and is not changed: edit it by hand if it is this one")
      end
    end
  end
  table.sort(left, function(a: Left, b: Left): boolean
    if a.file ~= b.file then return a.file < b.file end
    return a.line < b.line
  end)
  local told: mut {string} = {}
  local on_release = false
  for _, one in ipairs(left) do
    local line = one.file .. ":" .. tostring(one.line) .. ": " .. one.why
    -- A line with a link and a use, or two places, is one line to edit.
    if told[#told] ~= line then
      told[#told + 1] = line
      voice.say("--rename left " .. line)
    end
    if one.why == PINNED then on_release = true end
  end
  if on_release then
    voice.say("--rename: the release internal/ci/cosmic-driver.pin names has " .. last .. " and not " .. new ..
        ", and the tree has " .. new .. " alone: there, write what works with both (a local function in place of a call, no link), with a TODO that waits on " ..
        "internal/ci/cosmic-driver.pin")
  end
  voice.say("--rename " .. entry.module .. " " .. entry.symbol .. " to " .. new .. ": " ..
      String.counted(count, "place") .. " in " .. String.counted(#written, "file") ..
      (if #told > 0 then ", " .. String.counted(#told, "line") .. " left"
        else "; the build below names any place left" end) .. ", " .. clock.took(started))
  return { module = entry.module, written = written, left = told, places = count }
end

return Rename
