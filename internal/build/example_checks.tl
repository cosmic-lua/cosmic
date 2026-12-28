--- Checks that examples shown by `cosmic docs` run as shown. An example runs in place from its `_example.tl` file,
--- where the file's `require` lines and the harness's variables are in scope, but a reader copies only the rendered
--- text. This module wraps that text as a standalone chunk (the `Example` table, the function and a call to it) and
--- compiles it with the checker. Any missing `require` or harness-only name (`tmp`) is refused. Nothing runs here:
--- the function body already runs in place under `cosmic test`, and what differs when a reader copies it is what the
--- compiler sees.
---
--- User guide examples (`doc/guides`) follow the same rule. A block that opens an example must compile alone, unless
--- it is only a project's entry. An entry reads its `file=` companions through the harness's `tmp` and compiles with
--- `tmp` in scope. That exemption stays because the generated test writes the `file=` blocks into `tmp` before the
--- entry runs. An entry that created its own directory would repeat each file's text in code beside the block that
--- shows it, and doctest has no way to write companions into the current directory instead.
---
--- An example's companions compile together as a project ([`internal.build.pipeline`]'s `examine`), including its
--- templates. The project root is the example's `tmp`. A guide whose project sits in a subdirectory of `tmp`
--- (`file=proj/main.tl` requiring `lib` from `proj/lib.tl`) is refused: write it at the root.
---
--- Indented blocks in standard library doc comments ([`internal.build.comment_blocks`]) are compiled too. A block is
--- often a fragment: it may read a name it does not declare, leave a local unused, or omit the `require` for a cosmic
--- module. Errors in what it does with the names it has are refused as usual, such as calling a function that is gone
--- or not testing a failure. A block that does not parse is treated as text, unless a line in it starts with `local`.
---
--- The checker compiles each example as a standalone file ([`lang.alone`]'s `checked`), using the standard library
--- declarations the tool carries. Findings that an example still triggers are held by markers, as in the rest of the
--- tree ([`lang.markers`]): `-- checked: <code>` at the end of the line. Because the marker is part of the shown
--- text, a marker in an example file is the marker its chunk is judged by. A finding with no marker on its line is
--- refused, and so is a marker whose finding is gone. A guide block holds no markers because a reader copies the
--- block, so any finding in a guide block is refused.
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local check_memo = require("internal.build.check_memo")
local Markers = require("lang.markers")
local build_schema = require("internal.build.schema")
local type Build = build_schema.Build
local String = require("cosmic.string")
local Template = require("cosmic.template")
local analysis_schema = require("lang.analysis_schema")
local comment_blocks = require("internal.build.comment_blocks")
local doctest = require("internal.build.doctest")
local MemoFan = require("internal.build.memo_fan")
local symbols = require("internal.cosmic.symbols")
local type Driver = require("lang.driver")
local type Module = require("internal.build.module")
local type Alone = require("lang.alone")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): the docs, examples, uses or links of the database it is handed.
local _ = require("internal.build.reads.all")

local record example_checks
  --- Cached findings for examples, so an example whose key still matches is not compiled again. Holds the row reader
  --- and writer and the key salt ([`example_checks.salt`]).
  record Kept
    get: function(key: string): string?
    put: function(key: string, value: string)
    salt: string
  end

  --- Returns a [`Kept`] backed by the memo database `db` ([`internal.build.check_memo`], kind `example`), keyed under
  --- `salt`.
  kept_in: function(db: Sqlite.Handle, salt: string): Kept
end

--- The memo's kind.
local KIND <const> = "example"

--- Returns the salt for example findings beyond an example's own text and file. Combines the import closure of this
--- module in the projection `db` ([`check_memo.closure_salt`]) with `library`, the standard library declarations
--- ([`example_checks.library`]). Returns nil and an error message if the projection cannot supply the closure.
function example_checks.salt(db: Build, library: string): string?, string
  local code, code_trouble = check_memo.closure_salt(db, { "internal.build.example_checks" }, "example 1")
  if code == nil then return nil, code_trouble end
  return Hash.hex_sha256(code .. "\0" .. library), ""
end

--- Returns a string representing the standard library declarations from the tree's working database `work`. Includes
--- each standard-library file's shape ([`internal.build.shape_key`], kept in `shapes`, which body edits do not
--- change), each declaration's text, and each header a declaration is made from. Read while the run that built the
--- projection holds `work`, so it matches the tree the examples come from. Returns nil and an error message if
--- reading `work` fails.
function example_checks.library(work: Sqlite.Handle): string?, string
  local rows, trouble = work:rows(
    "SELECT DISTINCT i.file, coalesce(s.digest, i.source_hash) FROM inputs i " ..
      "LEFT JOIN shapes s ON s.source_hash = i.source_hash " ..
      "WHERE i.file GLOB 'cosmic/*' OR i.file GLOB 'internal/cosmic/*' OR i.file GLOB 'lang/*.d.tl' OR i.file GLOB 'core/*.h' ORDER BY 1, 2")
  if rows == nil then return nil, "reading the inputs: " .. tostring(trouble) end
  local parts: mut {string} = {}
  for _, row in ipairs(rows) do
    parts[#parts + 1] = row:text(1) .. "=" .. row:text(2)
  end
  return Hash.hex_sha256(table.concat(parts, "\0")), ""
end

--- Returns the findings kept under `key`, or nil.
local function recalled(kept: example_checks.Kept?, key: string): {string}?
  if kept == nil then return nil end
  local text = kept.get(key)
  if text == nil then return nil end
  local lines: mut {string} = {}
  for _, row in ipairs(check_memo.decode(text)) do
    if row[1] == "L" then lines[#lines + 1] = row[2] or "" end
  end
  return lines
end

--- Keeps `lines` under `key`.
local function keep(kept: example_checks.Kept?, key: string, lines: {string})
  if kept == nil then return end
  local rows: mut {{string}} = { { "E" } }
  for _, line in ipairs(lines) do
    rows[#rows + 1] = { "L", line }
  end
  kept.put(key, check_memo.encode(rows))
end

function example_checks.kept_in(db: Sqlite.Handle, salt: string): example_checks.Kept
  return {
    get = function(key: string): string? return check_memo.get(db, KIND, key) end,
    put = function(key: string, value: string) check_memo.put(db, KIND, key, value) end,
    salt = salt,
  }
end

--- Returns the checker findings for each `{ name, source }` chunk in `items` compiled alone. Runs them in one build
--- so the standard library parts they read are checked once.
local function problems(options: Alone.Options, items: {{string}}): {{Driver.Told}}
  local out: mut {{Driver.Told}} = {}
  for i, made in ipairs(require("lang.alone").checked_each(items, options)) do
    -- Each finding's location refers to the text as shown.
    out[i] = made.told
  end
  return out
end

--- Returns a stored example `source` (`ExampleEntry`.source from [`internal.build.syntax_analyzer`]: its `require`
--- lines and function) as a chunk that runs alone. It inserts a `local Example` record where the function begins and
--- appends a call to `name`. The table is a record instead of `local Example = {}`, because a literal with no type is
--- refused. It keeps the original lines, so an error's line matches the text shown, minus the line `local Example`
--- takes at the function.
local function chunk(name: string, source: string): string
  -- The `function` keyword starts a line: a match inside a comment or a string of a call carried above it is not the
  -- boundary.
  local at = source:find("^function Example%.") or source:find("\nfunction Example%.")
  if at ~= nil and source:sub(at, at) == "\n" then
    at = at + 1
  end
  local head = if at ~= nil then source:sub(1, at - 1) else "" end
  local rest = if at ~= nil then source:sub(at) else source end
  return head .. "local record Example end " .. rest .. "\nExample." .. name .. "()\n"
end

--- Returns the unresolved name in `text` for an `unknown_variable` or `unknown_type` finding, regardless of the
--- message wording. Returns nil for any other finding or if the span is more than a single name.
local function unknown_name(text: string, line: Driver.Told): string?
  local problem = line.problem
  if problem == nil or (problem.code ~= "unknown_variable" and problem.code ~= "unknown_type") then
    return nil
  end
  return text:sub(problem.offset, problem.offset + problem.length - 1):match("^[%w_]+$")
end

--- Returns the helper names declared by a top-level `line` of an example file (`local function f`, `local record R`,
--- `local type T = ...`, `local a <const>, b = ...`). Returns an empty table for anything else, including a
--- `require`: a `require` is an import, which the shown text carries for the names its function uses.
local function declared_names(line: string): {string}
  local out: mut {string} = {}
  if line:match("^local%s") == nil or line:match("=%s*require%s*%(") ~= nil or
      line:match("^local%s+record%s+Example%f[^%w_]") ~= nil or
      line:match("^local%s+Example%f[^%w_]") ~= nil then
    return out
  end
  local named = line:match("^local%s+function%s+([%w_]+)")
  for _, keyword in ipairs({ "record", "type", "enum", "interface" }) do
    named = named or line:match("^local%s+" .. keyword .. "%s+([%w_]+)")
  end
  if named ~= nil then
    out[1] = named
    return out
  end
  local names = assert(line:sub(7):match("^([^=:]*)"), "the pattern matches an empty head at worst")
  for name in (names:gsub("<[%w_]+>", "")):gmatch("[%w_]+") do
    out[#out + 1] = name
  end
  return out
end

--- Returns a reason why a shown example lacks `name`, based on its `file` text. If a top-level helper declares
--- `name`, it was too long to carry. If `name` is `Example` and a helper calls `Example.x`, the copied text has no
--- `Example` table. Returns nil otherwise.
local function helper_trouble(file: string, name: string): string?
  local helper = ""
  local sibling: string? = nil
  for line in file:gmatch("[^\n]+") do
    local declared = declared_names(line)
    if #declared > 0 then
      helper = declared[1]
      for _, each in ipairs(declared) do
        if each == name then
          return "uses helper " .. name .. ", too long to carry: inline it"
        end
      end
    elseif line:match("^%S") ~= nil and line:match("^end") == nil and
        line:match("^[})%]]") == nil then
      helper = ""
    end
    if helper ~= "" and name == "Example" and sibling == nil then
      sibling = line:match("Example%.([%w_]+)")
      if sibling ~= nil then
        return "helper " .. helper .. " calls Example." .. sibling ..
          ", which a copy does not carry"
      end
    end
  end
  return nil
end

--- Returns the stage and code of `problem` in the format a marker uses.
local function key_of(problem: Driver.Problem): string
  return problem.stage .. " " .. problem.code
end

--- Filters `said` (the checker's findings for `text`, the chunk named by `where`) against the markers in `text`.
--- Returns each finding on a line that the line's markers for that stage do not hold (with a count if `marks` is
--- true), and each marker that holds more occurrences of a code than its line has. A build refusal has a code that no
--- marker holds and is returned as is. `marks` is false for a guide block, which carries no markers.
local function held(where: string, text: string, said: {Driver.Told}, marks: boolean): {string}
  local out: mut {string} = {}
  -- The findings and the markers by line and `<stage> <code>`.
  local found: mut {integer: mut {string: integer}} = {}
  local order: mut {string} = {}
  for _, line in ipairs(said) do
    local place = line.problem
    if place ~= nil and place.stage ~= "build" then
      local key = key_of(place)
      local on = found[place.y] or {}
      found[place.y] = on
      if on[key] == nil then
        order[#order + 1] = tostring(place.y) .. " " .. key
      end
      on[key] = (on[key] or 0) + 1
    end
  end
  local marked: mut {integer: mut {string: integer}} = {}
  local marked_lines: mut {integer} = {}
  if marks then
    for _, mark in ipairs(Markers.read(text, where).marks) do
      for _, segment in ipairs(mark.segments) do
        for code, n in pairs(segment.counts) do
          local on = marked[mark.line] or {}
          if marked[mark.line] == nil then
            marked[mark.line] = on
            marked_lines[#marked_lines + 1] = mark.line
          end
          local key = segment.stage .. " " .. code
          on[key] = (on[key] or 0) + n
        end
      end
    end
  end
  local function allowed(y: integer, key: string): integer
    return (marked[y] or {})[key] or 0
  end
  local told: mut {string: boolean} = {}
  for _, line in ipairs(said) do
    local place = line.problem
    if place == nil or place.stage == "build" then
      -- The checker's own count for a code is reported again below by the markers.
      if line.count == nil then
        out[#out + 1] = line.text
      end
    elseif (assert(found[place.y])[key_of(place)] or 0) > allowed(place.y, key_of(place)) then
      out[#out + 1] = line.text
    end
  end
  for _, entry in ipairs(order) do
    local y = assert(math.tointeger(tonumber(entry:match("^(%d+)"))))
    local key = assert(entry:match("^%d+ (.*)$"))
    local code = assert(key:match("^%S* (%S+)$"))
    local n, has = assert(assert(found[y])[key]), allowed(y, key)
    if marks and n > has and told[entry] ~= true then
      told[entry] = true
      out[#out + 1] = where .. ": " .. String.counted(n, "error") .. " of " .. code .. " on line " .. tostring(y) ..
        " of the text shown, marked " .. tostring(has) .. " rather than add a marker; follow the fix above"
    end
  end
  table.sort(marked_lines)
  for _, y in ipairs(marked_lines) do
    local keys: mut {string} = {}
    for key in pairs(assert(marked[y])) do
      keys[#keys + 1] = key
    end
    table.sort(keys)
    for _, key in ipairs(keys) do
      local n = assert(assert(marked[y])[key])
      local has = (found[y] or {})[key] or 0
      local code = assert(key:match("^%S* (%S+)$"))
      if n > has then
        out[#out + 1] = where .. ": line " .. tostring(y) .. " of the text shown: its marker holds " ..
          String.counted(n - has, "finding") .. " of " .. code .. " that the line does not have; remove the marker"
      end
    end
  end
  return out
end

--- Compiles every public example's rendered source as a reader copies it, and returns the findings. A missing name
--- that the example's file declares as a helper is reported as too long to carry. `root` is the tree root whose
--- example files are read for that check.
local function examples(db: Build, options: function(): Alone.Options?, string, root: string,
                        kept?: example_checks.Kept): mut {string}
  local rows, trouble = db:rows(
    "SELECT file, line, name, source FROM examples WHERE " ..
      symbols.public_only("module", true) .. " ORDER BY file, line")
  if rows == nil then
    return { "reading the examples: " .. tostring(trouble) }
  end
  -- Findings per example, indexed by position in `rows`: cached entries kept under their key, and the rest compiled
  -- in one build.
  local found: mut {integer: {string}} = {}
  local items: mut {{string}} = {}
  local missed: mut {integer} = {}
  local keys: mut {integer: string} = {}
  local files: mut {integer: string} = {}
  for i, row in ipairs(rows) do
    local where = row:text(1) .. ":" .. tostring(row:integer(2)) .. ": example " .. row:text(3)
    local text = chunk(row:text(3), row:text(4))
    local file, _ = Fs.read(root .. "/" .. row:text(1))
    files[i] = file or ""
    local key = check_memo.key(if kept ~= nil then kept.salt else "" end, "example",
      where .. "\0" .. text .. "\0" .. (file or ""))
    keys[i] = key
    local lines = recalled(kept, key)
    if lines ~= nil then
      found[i] = lines
    else
      items[#items + 1] = { where, text }
      missed[#missed + 1] = i
    end
  end
  if #items > 0 then
    local made, made_trouble = options()
    if made == nil then return { made_trouble } end
    local said = problems(made, items)
    for at, i in ipairs(missed) do
      local where, text = assert(assert(items[at])[1]), assert(assert(items[at])[2])
      local file = assert(files[i])
      local told: mut {string: boolean} = {}
      local left: mut {Driver.Told} = {}
      for _, line in ipairs(assert(said[at])) do
        local name = unknown_name(text, line)
        local helper = if name ~= nil then helper_trouble(file, name) else nil end
        if helper == nil then
          left[#left + 1] = line
        elseif told[helper] ~= true then
          told[helper] = true
          left[#left + 1] = { text = where .. ": " .. helper, file = where }
        end
      end
      local out = held(where, text, left, true)
      found[i] = out
      keep(kept, assert(keys[i]), out)
    end
  end
  local out: mut {string} = {}
  for i = 1, #rows do
    for _, line in ipairs(assert(found[i])) do
      out[#out + 1] = line
    end
  end
  return out
end

--- The line number a finding begins with, and the text after it (`:5: ...`).
local record Placed
  line: integer
  rest: string
end

--- Returns the line of `file` that `said` begins with, or nil if `said` does not begin with `file` and a line number.
local function place_in(said: string, file: string): Placed?
  if not String.starts_with(said, file .. ":") then return nil end
  local digits, rest = said:sub(#file + 2):match("^(%d+)(:.*)$")
  local line = math.tointeger(tonumber(digits or ""))
  if line == nil or rest == nil then return nil end
  return { line = line, rest = rest }
end

--- Compiles the project formed by the `file=` blocks `files` in `guide_file` and returns each compiler finding mapped
--- to its line in `guide_file`.
---
--- TODO: hold the project to what `cosmic check` reports beside the compiler: who may require a module
--- ([`lang.positions`]), the shape of a `cmd/<name>/main.tl`, a `.d.tl` that names no kind, and two files of one
--- module.
local function project(files: {doctest.FileWrite}, guide_file: string, options: Alone.Options): {string}
  local out: mut {string} = {}
  local entries: mut {{string}} = {}
  local kinds: mut {string: string} = {}
  local by_path: mut {string: doctest.FileWrite} = {}
  for _, each in ipairs(files) do
    if each.path:match("%.tmpl$") ~= nil then
      local source, trouble = Template.compile(each.content, each.path)
      if source == nil then
        local said = tostring(trouble)
        local placed = place_in(said, each.path)
        out[#out + 1] = if placed ~= nil then
          guide_file .. ":" .. tostring(each.line + placed.line) .. placed.rest .. " (in " .. each.path .. ")"
          else guide_file .. ":" .. tostring(each.line) .. ": " .. said end
      else
        local name = each.path:gsub("%.tmpl$", ""):gsub("/init$", ""):gsub("/", ".")
        entries[#entries + 1] = { each.path, source, name }
        kinds[each.path] = "module"
        by_path[each.path] = each
      end
    elseif each.path:match("%.tl$") ~= nil then
      -- Prepends a comment line for each line of the guide before the file starts. Line numbers then match the guide,
      -- and the file's opening doc block stays first.
      local text = ("--\n"):rep(each.line) .. each.content:gsub("^#![^\n]*", "--")
      entries[#entries + 1] = { each.path, text }
      kinds[each.path] = analysis_schema.kind_of(each.path, each.content)
      by_path[each.path] = each
    end
  end
  -- A file that requires a template refused above would be refused for that alone.
  if #out > 0 or #entries == 0 then return out end
  local pipeline = require("internal.build.pipeline")
  local built = pipeline.over(entries, kinds, options)
  for _, source in ipairs(built.index.sources) do
    local path = source.filename
    local each = by_path[path]
    if each ~= nil then
      local module: Module.Plan = { path = source.module, file = path, kind = kinds[path] or "module", source = source.text,
        source_hash = "", requires = {}, tests = {}, inputs = nil }
      for line in pipeline.examine(module, built):gmatch("[^\n]+") do
        -- A template is not padded, so a finding is at its own line.
        local placed = place_in(line, path)
        if analysis_schema.is_declaration(module.kind) and
            String.starts_with(line, path .. ": the generator wrote no Lua: ") then
          -- A declaration writes no Lua; the generator only reports that when the checker accepts it.
        elseif placed ~= nil then
          local at = if path:match("%.tmpl$") ~= nil then each.line + placed.line else placed.line end
          out[#out + 1] = guide_file .. ":" .. tostring(at) .. placed.rest .. " (in " .. path .. ")"
        else
          out[#out + 1] = guide_file .. ":" .. tostring(each.line) .. ": " .. line
        end
      end
    end
  end
  return out
end

--- Compiles each example in a guide alone and returns any findings (`file` is the guide's path, named in findings).
--- An example with `file=` companions is a project entry that reads those files through `tmp`. It compiles with `tmp`
--- in scope as a string, and any other missing name is still refused. The companions of each example are compiled as
--- a project.
local function guided(text: string, file: string, options: Alone.Options): {string}
  local entries, trouble = doctest.entries(text)
  if entries == nil then
    return { file .. ": " .. trouble }
  end
  local out: mut {string} = {}
  local items: mut {{string}} = {}
  for _, entry in ipairs(entries) do
    local source = entry.source
    if entry.companions then
      source = 'local tmp: string = ""\nlocal _ = tmp\n' .. source
    end
    items[#items + 1] = { file .. ":" .. tostring(entry.line) .. ": example", source .. "\n" }
  end
  for i, said in ipairs(problems(options, items)) do
    local item = assert(items[i])
    for _, line in ipairs(held(assert(item[1]), assert(item[2]), said, false)) do
      out[#out + 1] = line
    end
  end
  local projects, projects_trouble = doctest.projects(text)
  if projects == nil then
    return { file .. ": " .. projects_trouble }
  end
  for _, files in ipairs(projects) do
    for _, line in ipairs(project(files, file, options)) do
      out[#out + 1] = line
    end
  end
  return out
end

--- Returns the findings for the guide from `kept`, or runs [`guided`] and stores them.
local function guide(text: string, file: string, options: function(): Alone.Options?, string,
                     kept?: example_checks.Kept): {string}
  local key = check_memo.key(if kept ~= nil then kept.salt else "" end, "guide", file .. "\0" .. text)
  local recall = recalled(kept, key)
  if recall ~= nil then return recall end
  local made, made_trouble = options()
  if made == nil then return { made_trouble } end
  local lines = guided(text, file, made)
  keep(kept, key, lines)
  return lines
end

--- Findings ignored in a doc comment block, which is a program fragment rather than a full program: names taken from
--- surrounding code and names left for later code.
local FRAGMENT <const>: {string: boolean} = { unknown_variable = true, unknown_type = true, require_unknown = true,
  unused_variable = true, unused_function = true, unused_argument = true, unused_type = true, unused_label = true, unread = true }

--- Compiles each indented code block in the doc comments of the standard library's public modules, adding the
--- `require` lines it omits, and returns any findings. Each finding names its location in the file. Only a block with
--- no findings is cached in `kept` under its own text, so a block that only moved is not compiled again.
local function commented(db: Build, options: function(): Alone.Options?, string, root: string,
                         kept?: example_checks.Kept): {string}
  local rows, trouble = db:rows("SELECT DISTINCT file, module FROM docs WHERE file GLOB 'cosmic/*.tl' AND " ..
      symbols.public_only("module", true) .. " ORDER BY file")
  if rows == nil then
    return { "reading the docs: " .. tostring(trouble) }
  end
  local texts: mut {string: string} = {}
  -- The module each name is bound to by custom, or "" if two modules share the name.
  local custom: mut {string: string} = {}
  for _, row in ipairs(rows) do
    local text, read_trouble = Fs.read(root .. "/" .. row:text(1))
    if text == nil then return { tostring(read_trouble) } end
    texts[row:text(1)] = text
    local name = comment_blocks.returned(text)
    if name ~= nil and name:find("^%u") ~= nil then
      custom[name] = if custom[name] == nil then row:text(2) else "" end
    end
  end
  local items: mut {{string}} = {}
  local blocks: mut {comment_blocks.Block} = {}
  local keys: mut {string} = {}
  for _, row in ipairs(rows) do
    local file = row:text(1)
    local text = assert(texts[file])
    local names: mut {string: string} = {}
    for name, module in pairs(custom) do
      if module ~= "" then names[name] = module end
    end
    for name, module in pairs(comment_blocks.required(text)) do
      names[name] = module
    end
    local own = comment_blocks.returned(text)
    if own ~= nil then names[own] = row:text(2) end
    for _, block in ipairs(comment_blocks.blocks(text)) do
      local implied = comment_blocks.implied(block, names)
      local key = check_memo.key(if kept ~= nil then kept.salt else "" end, "comment", implied .. "\0" .. block.source)
      if recalled(kept, key) == nil then
        items[#items + 1] = { file, comment_blocks.chunk(block, implied) }
        blocks[#blocks + 1] = block
        keys[#keys + 1] = key
      end
    end
  end
  if #items == 0 then return {} end
  local made, made_trouble = options()
  if made == nil then return { made_trouble } end
  local out: mut {string} = {}
  for i, said in ipairs(problems(made, items)) do
    local lines: mut {string} = {}
    local parses = true
    for _, line in ipairs(said) do
      local problem = line.problem
      if problem ~= nil and (problem.stage == "syntax" or problem.code == "not_a_statement") then
        parses = false
      end
      if problem ~= nil then
        if FRAGMENT[problem.code] ~= true then lines[#lines + 1] = line.text end
      elseif line.count == nil then
        -- A build error with no source location.
        lines[#lines + 1] = line.text
      end
    end
    if not parses and not comment_blocks.meant(assert(blocks[i])) then lines = {} end
    if #lines == 0 then keep(kept, assert(keys[i]), {}) end
    for _, line in ipairs(lines) do
      out[#out + 1] = line
    end
  end
  return out
end

--- Checks all examples in the tree at `root`: the examples in projection `db`, the doc comment blocks, and each guide
--- in `guides`. `guides` defaults to the user guides (each Markdown file directly under `doc/guides/`, read from
--- `doc/guides/<name>.md`).
---
--- Guides under `doc/guides/internal/` are excluded: their examples require the tree's own modules, which a reader
--- with only the binary does not have. The tree compiles and runs them as tests.
---
--- Returns findings not covered by an example's markers, and markers that cover no finding. If `kept` is given, it
--- caches each example's and guide's findings: an item whose key it holds is not compiled again, and its kept
--- findings are returned.
function example_checks.run(db: Build, root: string, guides?: {string}, kept?: example_checks.Kept): {string}
  -- Reads the standard library declarations once, and only for an example that no key holds.
  local made: Alone.Options? = nil
  local made_trouble = ""
  local tried = false
  local function options(): Alone.Options?, string
    if not tried then
      tried = true
      made, made_trouble = require("lang.alone").options()
    end
    if made ~= nil then return made, "" end
    return nil, made_trouble
  end
  local out = examples(db, options, root, kept)
  if tried and made == nil then return out end
  for _, line in ipairs(commented(db, options, root, kept)) do
    out[#out + 1] = line
  end
  local named = guides
  if named == nil then
    -- A tree with no guides has no such directory.
    local listed, _ = Fs.list(root .. "/doc/guides")
    local found: mut {string} = {}
    for _, entry in ipairs(listed or {}) do
      local name = entry:match("^(.+)%.md$")
      if name ~= nil then found[#found + 1] = name end
    end
    table.sort(found)
    named = found
  end
  for _, name in ipairs(named) do
    local file = "doc/guides/" .. name .. ".md"
    local text, read_trouble = Fs.read(root .. "/" .. file)
    if text == nil then
      local said = tostring(read_trouble)
      out[#out + 1] = said
    else
      for _, line in ipairs(guide(text, file, options, kept)) do
        out[#out + 1] = line
      end
    end
  end
  return out
end

--- Number of shares [`example_checks.fan`] splits the examples into. This exceeds the number of worker copies so each
--- copy gets a similar amount of work.
local SHARES <const> = 16

--- Compiles the examples that [`example_checks.run`] checks across copies of this process
--- ([`internal.build.memo_fan`]) and stores each result in `kept`. A later run then only compiles examples whose
--- findings are not cached. This runs once per salt; after that, few entries are missing and the main run compiles
--- them itself. `opened` runs in each copy to reopen the projection, because a copy cannot use a database opened by
--- this process. Returns the number of rows the copies made.
function example_checks.fan(opened: function(): Build?, root: string, guides: {string}?, kept: example_checks.Kept): integer
  local ran = check_memo.key(kept.salt, "ran", "")
  if kept.get(ran) ~= nil then return 0 end
  local made = MemoFan.fan(SHARES, function(pieces: {integer}, keep_row: function(key: string, value: string))
    local db = opened()
    if db == nil then return end
    local own: mut {integer: boolean} = {}
    for _, piece in ipairs(pieces) do
      own[piece - 1] = true
    end
    -- Treats any example in another copy's share as already passed.
    local _ = example_checks.run(db, root, guides, {
      get = function(key: string): string?
        local share = (tonumber(key:sub(1, 8), 16) or 0) % SHARES
        return if own[math.tointeger(share) or 0] == true then nil else "" end
      end,
      put = keep_row,
      salt = kept.salt,
    })
  end, kept.put, 1)
  kept.put(ran, "")
  return made
end

return example_checks
