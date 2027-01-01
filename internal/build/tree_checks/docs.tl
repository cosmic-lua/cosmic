--- Tree checks for docs:
---
--- - every type an API names is a member of its module
--- - no two doc anchors share a name
--- - every docs query a compile advertises is answered
--- - every exported function is used somewhere or names its caller (`@entry`)
--- - every verb's spec is listed and readable
--- - no public doc cites the build or carries a TODO
--- - no module that words a failure is absent from the error catalog

local Sqlite = require("cosmic.sqlite")
local docs = require("internal.build.docs")
local Doc = require("cosmic.doc")
local Lexer = require("lang.lexer")
local ErrorRender = require("lang.error_render")
local link_text = require("internal.cosmic.link_text")
local symbols = require("internal.cosmic.symbols")
local String = require("cosmic.string")
local _ = require("internal.build.reads.all")
local tree_common = require("internal.build.tree_checks.common")
local type build_schema = require("internal.build.schema")
local type Build = build_schema.Build

local nth = tree_common.nth

local record tree_docs
end

--- Returns the SQL clause that restricts `column` to `files`, and the values it binds. Returns "" and an empty list
--- when `files` is nil.
local function among(column: string, files?: {string: boolean}): string, {Sqlite.Value}
  local values: mut {Sqlite.Value} = {}
  if files == nil then return "", values end
  local marks: mut {string} = {}
  for file in pairs(files) do
    values[#values + 1] = { text = file }
    marks[#marks + 1] = "?"
  end
  return " AND " .. column .. " IN (" .. table.concat(marks, ", ") .. ")", values
end

--- Returns `source` without the line comments and blank lines at its end, or a comment after the code on its last
--- line. The grammar has no long comments, so it does not look for them.
local function code_end(source: string): string
  local text = source
  while true do
    local cut = text:match("^(.*)\n[ \t]*%-%-[^\n]*%s*$")
    if cut == nil then break end
    text = cut
  end
  return text:match("^(.-)[ \t]*%-%-[^\n]*%s*$") or text
end

--- Returns the name of the record that `source` returns, or nil if there is none. The record name is taken from the
--- returned record itself (`return Child`), a local declaration (`local module: Module`), or the capitalized name
--- (`return module`). A comment after the return is ignored.
local function returned_record(source: string): string?
  local returned = code_end(source):match("\nreturn ([%w_]+)%s*$")
  if returned == nil then return nil end
  local record = source:match("\nlocal " .. returned .. "%s*:%s*([%w_]+)")
  if record == nil then
    if source:find("\nlocal record " .. returned .. "%f[^%w_]") ~= nil then
      record = returned
    else
      record = returned:sub(1, 1):upper() .. returned:sub(2)
    end
  end
  return record
end

--- Returns the declaration text of `record` in `source`, or nil if `record` is not declared there.
local function record_body(source: string, record: string): string?
  local from = source:find("\nlocal record " .. record .. "%f[^%w_]")
  if from == nil then return nil end
  local to = source:find("\nend\n", from, true)
  return source:sub(from, to or #source)
end

--- Returns true if the returned record `record` (with declaration text `body`) has the type `name` as a member. A
--- member is `type Any = Name` or a nested declaration in `body`, or an assignment `record.Name = ...` in `source`.
--- If `body` is nil, `source` is searched instead.
local function member_type(source: string, record: string?, body: string?,
                           name: string): boolean
  for line in (body or source):gmatch("[^\n]+") do
    -- `type View = View`, or `type View = Types.View`: an alias of a sibling's record of that name.
    if line:find("^%s+type [%w_]+%s*=%s*" .. name .. "%f[^%w_]") ~= nil or
        line:find("^%s+type " .. name .. "%s*=%s*[%w_]+%." .. name .. "%f[^%w_]") ~= nil or
        line:find("^%s+record " .. name .. "%f[^%w_]") ~= nil or
        line:find("^%s+enum " .. name .. "%f[^%w_]") ~= nil or
        line:find("^%s+interface " .. name .. "%f[^%w_]") ~= nil then
      return true
    end
  end
  if record ~= nil then
    return source:find("\n" .. record .. "%." .. name .. "%s*=") ~= nil
  end
  return false
end

--- Returns every type named by a public `cosmic/` module's API that the module does not export as `Module.Name`, as
--- `<file>:<line>: <module>: <Name> ...`.
---
--- A caller writes `local stream: integer | Child.Stdout`. A type declared `local` and not re-exported on the
--- module's record is listed by `cosmic docs` and named in a type error, but [`Child.Stdout`] is "unknown type". The
--- check reaches top-level types of the module (a record, enum, interface or type) named in an exported member's
--- signature, and types named by their members. It includes methods declared outside their record and skips members
--- starting with `_` (private by convention). The returned record is not a member of itself, and `internal/cosmic/`
--- is not checked.
---
--- Members are found by text rather than name resolution: `type Any = Name` in the returned record's body, a nested
--- declaration in that body, or `Record.Name = ...`. When `files` is given, only modules in those files (paths from
--- the tree root) are checked.
function tree_docs.unnamed_types(db: Build, files?: {string: boolean}): {string}
  local named, values = among("d.file", files)
  local rows, trouble = db:rows(
    "SELECT d.module, d.symbol, d.kind, d.signature, d.file, d.line, d.exported " ..
      "FROM docs d WHERE d.file GLOB 'cosmic/*.tl' AND d.file NOT GLOB '*_test.tl' " ..
      "AND d.file NOT GLOB '*.d.tl'" .. named .. " ORDER BY d.module, d.line", values)
  if rows == nil then
    return { "reading the docs: " .. tostring(trouble) }
  end
  if #rows == 0 then return {} end
  local of_files, paths = among("file", files)
  local sources, why = db:rows(
    "SELECT path, CAST(inflate(source) AS TEXT) FROM modules WHERE 1" .. of_files, paths)
  if sources == nil then
    return { "reading the modules: " .. tostring(why) }
  end
  local text: mut {string:string} = {}
  for _, row in ipairs(sources) do
    text[row:text(1)] = row:text(2)
  end
  local by_module: mut {string:mut {Sqlite.Row}} = {}
  local order: mut {string} = {}
  for _, row in ipairs(rows) do
    local module = row:text(1)
    if by_module[module] == nil then order[#order + 1] = module end
    local held = by_module[module] or {}
    by_module[module] = held
    table.insert(held, row)
  end
  local out: mut {string} = {}
  for _, module in ipairs(order) do
    local members = assert(by_module[module], "every module of the order has its rows")
    local source = text[module] or ""
    local record = returned_record(source)
    local body = if record ~= nil then record_body(source, record) else nil end
    local tops: mut {string:Sqlite.Row} = {}
    for _, row in ipairs(members) do
      if row:text(2) ~= "" and not row:text(2):find("[.:]") and row:text(2) ~= record and
          (row:text(3) == "record" or row:text(3) == "enum" or row:text(3) == "interface" or
              row:text(3) == "type") then
        tops[row:text(2)] = row
      end
    end
    local reached: mut {string:boolean} = {}
    local pending: mut {string} = {}
    local function names_in(signature: string)
      for name in pairs(tops) do
        if reached[name] ~= true and signature:find("%f[%w_.]" .. name .. "%f[^%w_]") ~= nil then
          reached[name] = true
          pending[#pending + 1] = name
        end
      end
    end
    for _, row in ipairs(members) do
      if row:integer(7) == 1 and row:text(2) ~= "" and not row:text(2):find("[.:]") and
          (row:text(3) == "function" or row:text(3) == "method" or row:text(3) == "field" or
              row:text(3) == "value") then
        names_in(row:text(4))
      end
    end
    while #pending > 0 do
      local name = pending[#pending]
      pending[#pending] = nil
      for _, row in ipairs(members) do
        local head = row:text(2):sub(1, #name + 1)
        if (head == name .. "." or head == name .. ":") and
            row:text(2):sub(#name + 2, #name + 2) ~= "_" and
            (row:text(3) == "function" or row:text(3) == "method" or row:text(3) == "field") then
          names_in(row:text(4))
        end
      end
    end
    local unnamed: mut {string} = {}
    for name in pairs(reached) do
      if not member_type(source, record, body, name) then unnamed[#unnamed + 1] = name end
    end
    table.sort(unnamed)
    for _, name in ipairs(unnamed) do
      local row = assert(tops[name], "a reached name is one of the tops")
      local owner = record or module:match("[^.]+$") or module
      out[#out + 1] = row:text(5) .. ":" .. tostring(row:integer(6)) .. ": " .. module .. ": " .. name ..
        " is named by the API but is no member of the module: add `type " .. name .. " = " ..
        name .. "` to " .. owner .. ", so a caller can write " .. owner .. "." .. name
    end
  end
  return out
end

--- One row of the public catalog, as `anchors` reads it.
local record Row
  module: string
  symbol: string
  kind: string
  signature: string
  text: string
  file: string
  line: string
end

--- Returns true if `signature` names the type `name` as a whole word.
local function mentions(signature: string, name: string): boolean
  return signature:find("%f[%w_]" .. name .. "%f[^%w_]") ~= nil
end

--- Known doc anchor records in the tree, as `<module> <record>`. Each must still be recognized as an anchor, so a
--- change to what counts as an anchor cannot leave the check vacuous.
local anchors_expected: {string} = { "cosmic.layout Layout", "cosmic.entrypoint Entrypoint", "cosmic.errno Errno" }

--- Returns every pair of doc anchors in `db` that share a bare name, sorted, as
--- `<file>:<line>: <module> <symbol> and <module> <symbol>: ...`, followed by each entry in `expected` (defaulting to
--- the tree's own anchors) that is not recognized as an anchor.
---
--- For a name that resolves to a doc anchor, `cosmic docs <name>` shows that anchor alone (doc/design.md, principle
--- 8). By design, a bare name matches every symbol ending in it (`cosmic docs read` lists each `X.read`). A real
--- member that shares an anchor's name ([`Proc.Relaunch.argv`] beside [`Entrypoint.argv`]) is listed beside it, as
--- any two members are. Two anchors sharing a bare name are refused. Otherwise a reader asking for `test` would also
--- be shown the layout rule for test files.
---
--- A doc anchor is a record in a public `cosmic/` module that exists to be looked up, not passed around. Every field
--- is a documented `string` (`tests: string` in [`cosmic.layout`]'s `Layout`), no function or method in the public
--- catalog takes or returns the record, and no field holds it (`examples?: {Example}` in [`cosmic.flags`]'s
--- `Command`). [`cosmic.shape`]'s `Failure` also has only strings, but `failures` returns it, so its fields are an
--- API, not anchors.
function tree_docs.anchors(db: Build, expected?: {string}): {string}
  local rows, trouble = db:rows(
    "SELECT module, symbol, kind, signature, text, file, line FROM docs WHERE " ..
      symbols.public_only("module", true) .. " ORDER BY module, id")
  if rows == nil then
    return { "reading the public catalog: " .. tostring(trouble) }
  end
  local all: mut {Row} = {}
  for _, r in ipairs(rows) do
    all[#all + 1] = { module = r:text(1), symbol = r:text(2), kind = r:text(3), signature = r:text(4),
      text = r:text(5), file = r:text(6), line = tostring(r:integer(7)) }
  end
  -- What takes, returns or holds a value: a function, a method, or a field, whose type may be a function or
  -- hold the record (`examples?: {Example}`).
  local callable: mut {string} = {}
  -- Index of whole words in signatures, so a one-word record name is looked up once instead of searched across every
  -- signature (which takes seconds over the tree's catalog).
  local words: mut {string: boolean} = {}
  local of_module: mut {string: mut {Row}} = {}
  for _, r in ipairs(all) do
    if r.kind == "function" or r.kind == "method" or r.kind == "field" then
      callable[#callable + 1] = r.signature
      for word in r.signature:gmatch("[%w_]+") do
        words[word] = true
      end
    end
    local rows_of = of_module[r.module] or {}
    rows_of[#rows_of + 1] = r
    of_module[r.module] = rows_of
  end
  local by_name: mut {string: mut {Row}} = {}
  local found: mut {string: boolean} = {}
  for _, owner in ipairs(all) do
    if owner.kind == "record" then
      local prefix = owner.symbol .. "."
      local fields: mut {Row} = {}
      local anchor = true
      for _, r in ipairs(of_module[owner.module] or {}) do
        if String.starts_with(r.symbol, prefix) and r.symbol:find(".", #prefix + 1, true) == nil then
          local name = r.symbol:sub(#prefix + 1)
          fields[#fields + 1] = r
          if r.kind ~= "field" or r.signature ~= name .. ": string" or r.text == "" then
            anchor = false
          end
        end
      end
      if owner.symbol:find("^[%w_]+$") ~= nil then
        if words[owner.symbol] == true then anchor = false end
      else
        for _, signature in ipairs(callable) do
          if mentions(signature, owner.symbol) then anchor = false end
        end
      end
      if anchor then
        found[owner.module .. " " .. owner.symbol] = true
        for _, r in ipairs(fields) do
          local name = r.symbol:sub(#prefix + 1)
          local list = by_name[name] or {}
          list[#list + 1] = r
          by_name[name] = list
        end
      end
    end
  end
  local out: mut {string} = {}
  for name, list in pairs(by_name) do
    for i = 2, #list do
      local first, other = nth(list, 1), nth(list, i)
      out[#out + 1] = string.format(
        "%s:%s: %s %s and %s %s: `cosmic docs %s` returns both; rename one",
        other.file, other.line, first.module, first.symbol, other.module, other.symbol, name)
    end
  end
  table.sort(out)
  for _, name in ipairs(expected or anchors_expected) do
    if found[name] ~= true then
      out[#out + 1] = name .. " is not recognized as a doc anchor"
    end
  end
  return out
end

--- Returns the worked examples a reader is pointed to or expected to find after a compile failure. Includes every
--- query [`lang.error_render`] advertises, plus the guide to a type's shape, which no hint names but a malformed type
--- diagnostic leaves the reader to look up.
local function queries_expected(): {string}
  local out: mut {string} = {}
  out[#out + 1] = ErrorRender.queries.arguments
  out[#out + 1] = ErrorRender.queries.record_key
  out[#out + 1] = "enums_arrays_maps_tuples"
  table.sort(out)
  return out
end

--- Returns each exported function in `db`'s own modules that no code uses, neither in its own file nor in a test
--- ([`Doc.unused`]). A hit is either dead code or a function called from outside the tree's typed code, which must
--- name its caller with `@entry <who calls it>` in its doc.
function tree_docs.unused_exports(db: Build): {string}
  local view, trouble = docs.view({ db }, { false })
  if view == nil then
    return { "reading the docs: " .. trouble }
  end
  local found, why = Doc.unused(view)
  if found == nil then
    return { "reading the uses: " .. tostring(why) }
  end
  local out: mut {string} = {}
  for _, unused in ipairs(found) do
    if not unused.own_file and not unused.tests then
      out[#out + 1] = unused.file .. ":" .. tostring(unused.line) .. ": " .. unused.symbol ..
        " is exported and used nowhere: delete it, or, where code outside the tree's typed code calls it (a snippet, " ..
        "emitted code, a user of public API), give its doc a line `@entry <who calls it>`"
    end
  end
  return out
end

--- Returns each query in `wanted` (defaulting to the queries a compile failure points to) that `cosmic docs` does not
--- resolve from `db`.
function tree_docs.queries(db: Build, wanted?: {string}): {string}
  local looked, trouble = docs.view({ db }, { true })
  if looked == nil then
    return { "reading the docs: " .. trouble }
  end
  local out: mut {string} = {}
  for _, query in ipairs(wanted or queries_expected()) do
    local found, lookup_trouble = Doc.lookup(looked, query)
    if found == nil then
      out[#out + 1] = "`cosmic docs " .. query .. "`: " .. tostring(lookup_trouble)
    elseif #found == 0 then
      out[#out + 1] = "`cosmic docs " .. query .. "` returns nothing, though a " ..
        "compile's failure points its reader there"
    end
  end
  return out
end

--- The public doc text that may cite an implementation path, by
--- `<module> <symbol> <rule>` (`doc_rules`' name; `(module)` for a
--- module's own doc), and why each stays.
local doc_exempt: mut {string: string} = {}

doc_exempt["cmd.cosmic.help.todos (module) todo"] = "`cosmic todos` lists the tree's " ..
  "`TODO:` comments: the marker is the verb's subject"

--- A rule for public docs: its `name`, the Lua `pattern` that finds a candidate, an optional `breaks` predicate
--- (given the surrounding text and the tree's module names; when omitted, every match breaks the rule), and the `fix`
--- message saying what to do instead.
local record DocRule
  name: string
  pattern: string
  breaks?: function(before: string, hit: string, after: string, modules: {string: boolean}): boolean
  fix: string
end

--- Returns true if `hit` (an `internal.build.<name>` found in prose) names a module of the tree or a package under
--- one, such as [`internal.build.confine`], not "the build."
local function names_a_module(hit: string, modules: {string: boolean}): boolean
  local name = hit:match("^internal%.build%.([%w_.]*[%w_])")
  while name ~= nil and name ~= "" do
    if modules["internal.build." .. name] == true then return true end
    name = name:match("^(.*)%.[^.]*$")
  end
  return false
end

local doc_rules: {DocRule} = {
  { name = "todo", pattern = "TODO:", fix = "move the TODO to a `--` comment where the better fix would go" },
  { name = "path", pattern = "%f[%w_]internal/build/", fix = "say what a caller needs, not where the build keeps it" },
  { name = "path", pattern = "%f[%w_]internal%.build%.[%w_]+[%w_.]*", fix = "say what a caller needs, not which build module does it",
    breaks = function(before: string, hit: string, _a: string, modules: {string: boolean}): boolean
      return before ~= "/" and before ~= "." and names_a_module(hit, modules)
    end },
  { name = "path", pattern = "%f[%w_]core/", fix = "say what a caller needs, not which C file does it" },
  { name = "path", pattern = "internal%.cosmic%f[^%w_]",
    fix = "say what a caller needs, not which internal module does it" },
  { name = "path", pattern = "internal/cosmic/", fix = "say what a caller needs, not which internal module does it" },
  { name = "path", pattern = "%f[%w_]vendor/", fix = "say what a caller needs, not which vendored tree does it" },
  -- A C file's name: a word of three letters or more and `.c` or `.h`,
  -- not a system header in angle brackets nor the tail of a dotted name.
  { name = "path", pattern = "%f[%w_][%l_][%l_][%l_]+%.[ch]%f[^%w_]",
    fix = "say what a caller needs, not which C file does it",
    breaks = function(before: string, _h: string, after: string, _m: {string: boolean}): boolean
      return before ~= "<" and before ~= "." and after ~= ">" and after ~= "."
    end },
}

--- Returns every public doc in `db` that carries a `TODO:` or cites an implementation path, one line per hit as
--- `<file>:<line>: <module> <symbol>: ...` with the fix. Also lists each entry in `excused` (defaulting to
--- `doc_exempt`) that nothing matches. Checked docs are `---` blocks from public sources (see [`symbols.shown_docs`]:
--- public modules, [`core/syscalls.h`], which is [`cosmic.sys`], and the shipped user guides) and `--` comment runs
--- adjacent to a declaration, which `cosmic docs` folds into its doc text.
---
--- A doc is what `cosmic docs` shows a caller ([`link_text.unlinked`]: without link definitions that a code span's
--- link reads), in a binary that carries neither the build nor the C. A TODO belongs in a `--` comment set off from
--- the doc by a blank line (doc/writing.md). A path or an `internal.build.` module is an implementation detail; the
--- doc instead states what a caller can rely on.
---
--- Refused paths are `internal/build/`, an `internal.build.<module>` in the tree, `core/`, `internal.cosmic`,
--- `internal/cosmic/`, `vendor/`, and a C file name (`foo.c`, not a header in angle brackets). `build.zig` is a file
--- name, not a module. When `files` is given, only docs in those files (paths from the tree root) are checked, as
--- when `cosmic fix` runs over selected paths; unused exemptions are not reported because unchecked files may match
--- them.
function tree_docs.public_docs(db: Build, excused?: {string: string}, files?: {string: boolean}): {string}
  excused = excused or doc_exempt
  local named, values = among("d.file", files)
  local rows, trouble = db:rows(
    "SELECT d.module, d.symbol, d.text, d.file, d.line FROM docs d WHERE " ..
      symbols.shown_docs("d", true) .. " AND d.text <> ''" .. named .. " ORDER BY d.file, d.line, d.id", values)
  if rows == nil then
    return { "reading the public docs: " .. tostring(trouble) }
  end
  local names, names_trouble = db:rows("SELECT path FROM modules")
  if names == nil then
    return { "reading the modules: " .. tostring(names_trouble) }
  end
  local modules: mut {string: boolean} = {}
  for _, row in ipairs(names) do
    modules[row:text(1)] = true
  end
  local out: mut {string} = {}
  local found: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    local text = " " .. link_text.unlinked(row:text(3)) .. " "
    local seen: mut {string: boolean} = {}
    for _, rule in ipairs(doc_rules) do
      local at = 1
      while true do
        local from, to = text:find(rule.pattern, at)
        if from == nil or to == nil then break end
        at = to + 1
        local hit = text:sub(from, to)
        -- The whole word around the match, for the finding.
        local start, stop = from, to
        while start > 1 and not text:sub(start - 1, start - 1):match("%s") do start = start - 1 end
        while stop < #text and not text:sub(stop + 1, stop + 1):match("%s") do stop = stop + 1 end
        local word = text:sub(start, stop)
        local before, after = text:sub(from - 1, from - 1), text:sub(to + 1, to + 1)
        local breaks = rule.breaks
        if breaks == nil or breaks(before, hit, after, modules) then
          local key = row:text(1) .. " " .. (if row:text(2) ~= "" then row:text(2) else "(module)" end) .. " " .. rule.name
          found[key] = true
          if excused[key] == nil and seen[word] ~= true then
            seen[word] = true
            out[#out + 1] = row:text(4) .. ":" .. tostring(row:integer(5)) .. ": " .. row:text(1) .. " " ..
              (if row:text(2) ~= "" then row:text(2) else "(module)" end) .. ": its doc text has `" .. word ..
              "` (" .. rule.name .. " rule) -- " .. rule.fix
          end
        end
      end
    end
  end
  local stale: mut {string} = {}
  local unexcused: {string: string} = {}
  for key in pairs(if files == nil then excused else unexcused end) do
    if found[key] ~= true then
      stale[#stale + 1] = key .. ": exempt, but its doc does not break the rule; " ..
        "remove the exemption"
    end
  end
  table.sort(stale)
  for _, line in ipairs(stale) do
    out[#out + 1] = line
  end
  return out
end

--- The modules whose failures carry literal text the catalog leaves out, each with why.
local uncataloged <const>: {string: string} = {
  ["cosmic.volume.srv"] = "a program that writes to its file `new` gets them as an answer, and no function returns them",
  ["cosmic.web.input"] = "it keeps the failure on the request, and a parse words a refusal field by field, not as a Failure",
  ["internal.cosmic.loading"] = "it gives the failure as a field of what came of a load, and cosmic.load returns it",
  ["internal.cosmic.resolver_question"] = "it keeps the failure of a try on the question, and internal.cosmic.resolver returns the first",
}

--- The argument position holding the message for each [`cosmic.failure`] `Failure` function when it is not the first;
--- 0 for a function that takes a prefix instead of a message.
local message_at <const>: {string: integer} = { within = 2, of_errno = 2, system = 3, refuser = 0 }

--- Returns the local name that `tokens` bind to [`cosmic.failure`] (`local Failure = require("cosmic.failure")`), or
--- nil if none is bound.
local function failure_name(tokens: Lexer.Tokens): string?
  for i, word in ipairs(tokens.text) do
    if word == "require" then
      local at = if tokens.text[i + 1] == "(" then i + 2 else i + 1 end
      if tokens.kind[at] == "string" and tokens.value[at] == "cosmic.failure" and tokens.text[i - 1] == "=" then
        -- `local Failure <const> =` has its attribute between the name and the `=`.
        return tokens.text[if tokens.text[i - 2] == ">" then i - 5 else i - 2 end]
      end
    end
  end
  return nil
end

--- Returns the line number of the first failure that the Teal `source` words itself, or nil if there is none. Matches
--- a call to [`cosmic.failure`]'s record (under the name `source` requires it by) whose message holds string literals
--- totaling six or more letters, or a `refuse` call with such an argument. Six letters is what the catalog treats as
--- a message ([`internal.build.syntax_analyzer`]).
---
--- Reads tokens rather than `return` shapes, so shapes the analyzer does not follow are still seen here. A string
--- used as an index or in a comparison does not count toward a message.
--
-- TODO: see a failure worded through a helper of another name (`return fail("...")`) or an alias of a constructor, once the
-- `uses` rows hold the calls a module makes of its own functions.
local function worded_failure(source: string): integer?
  local tokens = Lexer.lex(source, "module.tl").tokens
  local record = failure_name(tokens)
  for i, word in ipairs(tokens.text) do
    local before = tokens.text[i - 1]
    local constructs = record ~= nil and before == "." and tokens.text[i - 2] == record
    if tokens.kind[i] == "identifier" and tokens.text[i + 1] == "(" and
        (constructs or (word == "refuse" and before ~= "function")) then
      local wanted = if constructs then message_at[word] or 1 else nil end
      local depth, letters, argument, at = 0, 0, 1, i + 1
      while at <= #tokens.text do
        local text = tokens.text[at]
        if tokens.kind[at] == "string" then
          local after = tokens.text[at - 1]
          local worded = after ~= "[" and after ~= "==" and after ~= "~="
          if worded and (wanted == nil or wanted == argument) then
            letters = letters + #((tokens.value[at] or ""):gsub("%A", ""))
          end
        elseif text == "(" or text == "{" or text == "[" then
          depth = depth + 1
        elseif text == ")" or text == "}" or text == "]" then
          depth = depth - 1
          if depth == 0 then break end
        elseif text == "," and depth == 1 then
          argument = argument + 1
        end
        at = at + 1
      end
      if letters >= 6 then return tokens.y[i] end
    end
  end
  return nil
end

--- Returns each module in `db` (excluding tests, fixtures, and examples) that words a failure ([`worded_failure`])
--- and has no `error` row in the catalog, unless named in `excused` (defaulting to [`uncataloged`]). Also lists each
--- module in `excused` that has catalog rows or words no failure.
---
--- The catalog holds what the analyzer finds from the shape of a `return`. If a module returns its failures in a
--- shape the analyzer does not recognize, it loses all its rows, and `cosmic docs` and error guidance lose the module
--- with no other sign.
function tree_docs.uncataloged(db: Build, excused?: {string: string}): {string}
  local allowed = excused or uncataloged
  local rows, trouble = db:rows(
    "SELECT m.path, m.file, CAST(inflate(m.source) AS TEXT) FROM modules m WHERE m.kind NOT IN ('test', 'example') " ..
      "AND m.file NOT GLOB '*_fixture.tl' AND m.path IN (SELECT from_module FROM uses WHERE module = 'cosmic.failure' AND symbol <> '') " ..
      "AND m.path NOT IN (SELECT module FROM catalog WHERE kind = 'error') ORDER BY m.path")
  if rows == nil then
    return { "reading the modules with no catalog rows: " .. tostring(trouble) }
  end
  local out: mut {string} = {}
  local found: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    local path = row:text(1)
    local line = worded_failure(row:text(3))
    if line ~= nil then
      found[path] = true
      if allowed[path] == nil then
        out[#out + 1] = row:text(2) .. ":" .. tostring(line) .. ": words a failure, but the error catalog has no row of " ..
          path .. ": return it from a function of the module itself as `return nil, Failure.new(\"...\")` or " ..
          "`return refuse(\"...\")`, teach internal/build/syntax_analyzer.tl's `static_text` the shape it has, or say why " ..
          "in internal/build/tree_checks/docs.tl's `uncataloged`"
      end
    end
  end
  local stale: mut {string} = {}
  for path in pairs(allowed) do
    if found[path] ~= true then
      stale[#stale + 1] = path .. " is named in internal/build/tree_checks/docs.tl's `uncataloged`, but has catalog " ..
        "rows or words no failure; remove it"
    end
  end
  table.sort(stale)
  for _, line in ipairs(stale) do
    out[#out + 1] = line
  end
  return out
end

return tree_docs
