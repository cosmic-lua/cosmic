--- The checks of the tree over its docs: every type an API names a member of its module, no two doc anchors sharing
--- a name, every docs query a compile advertises answered, every exported function used somewhere or naming its caller
--- (`@entry`), every verb's spec listed and readable, no public doc citing the build or carrying a TODO, and no literal
--- plural after a number.

local Sqlite = require("cosmic.sqlite")
local docs = require("internal.build.docs")
local Doc = require("cosmic.doc")
local ErrorRender = require("internal.build.error_render")
local link_text = require("internal.cosmic.link_text")
local PluralSites = require("internal.build.plural_sites")
local symbols = require("internal.cosmic.symbols")
local String = require("cosmic.string")
local _ = require("internal.build.reads.all")
local tree_common = require("internal.build.tree_checks.common")
local type build_schema = require("internal.build.schema")
local type Build = build_schema.Build

local nth = tree_common.nth

local record tree_docs
  --- What [`plurals`] finds in one text of a file ([`PluralSites.found_in`]).
  type Plurals = PluralSites.Plurals
end

--- `source` without the line comments and blank lines at its end, nor a
--- comment after the code of its last line. (The grammar has no long
--- comments, so none is looked for.)
local function code_end(source: string): string
  local text = source
  while true do
    local cut = text:match("^(.*)\n[ \t]*%-%-[^\n]*%s*$")
    if cut == nil then break end
    text = cut
  end
  return text:match("^(.-)[ \t]*%-%-[^\n]*%s*$") or text
end

--- The name of the record `source` returns, or nil for none: the returned
--- name is the record itself (`return Child`), a record declared beside it
--- (`local module: Module`) or its capitalized form (`return module`). A
--- comment after the return is no part of it.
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

--- The text of the declaration of the record `record` in `source`, or nil
--- where it is not declared there.
local function record_body(source: string, record: string): string?
  local from = source:find("\nlocal record " .. record .. "%f[^%w_]")
  if from == nil then return nil end
  local to = source:find("\nend\n", from, true)
  return source:sub(from, to or #source)
end

--- Whether the returned record `record` (with `body`, its text) has the
--- type `name` as a member: `type Any = Name` or a nested declaration in
--- its body, or an assignment `record.Name = ...` beside it. Where the body
--- cannot be found the whole of `source` stands in for it.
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

--- Every type a public `cosmic/` module's API names that the module does
--- not export as `Module.Name`, as `<file>:<line>: <module>: <Name> ...`.
---
--- A caller writes `local stream: integer | Child.Stdout`; a type that
--- the module declares `local` and its record does not re-export is
--- listed by `cosmic docs` and named in a type error, but [`Child.Stdout`]
--- is "unknown type". The types reached are those of the module's own
--- top level (a record, enum, interface or type) that a signature of an
--- exported member names, and then those that a member of such a type
--- names, a method declared outside its record included and a member
--- whose name starts with `_` (private by convention) left out. The returned
--- record itself is no member of itself, and `internal/cosmic/` is not
--- asked.
---
--- A member is found by text, not by resolving the name: `type Any = Name`
--- in the returned record's body, a nested declaration there, or
--- `Record.Name = ...`.
function tree_docs.unnamed_types(db: Build): {string}
  local rows, trouble = db:rows(
    "SELECT d.module, d.symbol, d.kind, d.signature, d.file, d.line, d.exported " ..
      "FROM docs d WHERE d.file GLOB 'cosmic/*.tl' AND d.file NOT GLOB '*_test.tl' " ..
      "AND d.file NOT GLOB '*.d.tl' ORDER BY d.module, d.line")
  if rows == nil then
    return { "reading the docs: " .. tostring(trouble) }
  end
  local sources, why = db:rows(
    "SELECT path, CAST(inflate(source) AS TEXT) FROM modules")
  if sources == nil then
    return { "reading the modules: " .. tostring(why) }
  end
  local text: mut {string:string} = {}
  for _, row in ipairs(sources) do
    text[row:text(1)] = row:text(2)
  end
  local by_module: mut {string:Sqlite.Rows} = {}
  local order: mut {string} = {}
  for _, row in ipairs(rows) do
    if by_module[row:text(1)] == nil then
      by_module[row:text(1)] = {}
      order[#order + 1] = row:text(1)
    end
    table.insert(by_module[row:text(1)], row) -- checked: overload_none -- untyped: call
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

--- Whether `signature` names the type `name` as a whole word.
local function mentions(signature: string, name: string): boolean
  return signature:find("%f[%w_]" .. name .. "%f[^%w_]") ~= nil
end

--- The records the tree's doc anchors are known to be, as
--- `<module> <record>`: each must still be taken for one, so a change
--- to what counts as an anchor cannot leave the check vacuous.
local anchors_expected: {string} = { "cosmic.layout Layout", "cosmic.entrypoint Entrypoint", "cosmic.errno Errno" }

--- Every pair of doc anchors in `db` that share a bare name, as
--- `<file>:<line>: <module> <symbol> and <module> <symbol>: ...`,
--- sorted, and then each of `expected` (by default the tree's own
--- anchors) that is no longer taken for one.
---
--- For a name that resolves to a doc anchor, `cosmic docs <name>`
--- shows that one anchor alone (doc/design.md, principle 8). A bare name
--- matches every symbol ending in it -- `cosmic docs read` lists each
--- `X.read`, by design -- so a real member that shares an anchor's name
--- ([`Proc.Relaunch.argv`] beside [`Entrypoint.argv`]) is listed beside it
--- as any two members are. What is refused is two anchors sharing one:
--- a reader asking for `test` would also be shown the layout
--- rule for test files.
---
--- A doc anchor is a record of a public `cosmic/` module that exists to
--- be looked up, not passed around: every field of it is a documented
--- `string` (`tests: string` in [`cosmic.layout`]'s `Layout`), no function
--- or method in the public catalog takes or returns it, and no field holds it
--- (`examples?: {Example}` in [`cosmic.flags`]'s `Command`). [`cosmic.shape`]'s
--- `Failure` has only strings too, but `failures` hands it out, so its
--- fields are an API's, not anchors.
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
  -- Each whole word of a signature, so that a record whose name is one word is looked up once and not searched for in
  -- every signature: over the tree's catalog, that search took seconds.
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
        "%s:%s: %s %s and %s %s: `cosmic docs %s` answers both -- rename one",
        other.file, other.line, first.module, first.symbol, other.module, other.symbol, name)
    end
  end
  table.sort(out)
  for _, name in ipairs(expected or anchors_expected) do
    if found[name] ~= true then
      out[#out + 1] = name .. " is no longer taken for a doc anchor"
    end
  end
  return out
end

--- The worked examples a reader is pointed to or expected to find by a
--- compile's failure: every one [`internal.build.error_render`] advertises, and the
--- guide to a type's shape, which no hint names but a malformed type's
--- diagnostic leaves its reader to look up.
local function queries_expected(): {string}
  local out: mut {string} = {}
  out[#out + 1] = ErrorRender.queries.arguments
  out[#out + 1] = ErrorRender.queries.record_key
  out[#out + 1] = "enums_arrays_maps_tuples"
  table.sort(out)
  return out
end

--- Each exported function of `db`'s own modules that no code uses, not its own file's and not a test's
--- ([`Doc.unused`]): dead code, or a call from outside the tree's typed code its doc should name with a line
--- `@entry <who calls it>`.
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

--- Each of `wanted` (by default what a compile's failure points to) that
--- `cosmic docs` does not resolve from `db`.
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
      out[#out + 1] = "`cosmic docs " .. query .. "` answers nothing, though a " ..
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

--- The rules a public doc is held to: a name, the Lua pattern that
--- finds a candidate, whether the candidate breaks the rule (given the
--- text around it and the tree's module names), and what to do instead.
local record DocRule
  name: string
  pattern: string
  breaks: function(before: string, hit: string, after: string, modules: {string: boolean}): boolean
  fix: string
end

--- Whether `hit`, an `internal.build.<name>` found in prose, names a module of the
--- tree (or a package under one): [`internal.build.confine`], not "the build."
local function names_a_module(hit: string, modules: {string: boolean}): boolean
  local name = hit:match("^internal%.build%.([%w_.]*[%w_])")
  while name ~= nil and name ~= "" do
    if modules["internal.build." .. name] == true then return true end
    name = name:match("^(.*)%.[^.]*$")
  end
  return false
end

local doc_rules: {DocRule} = {
  { name = "todo", pattern = "TODO:", fix = "move the TODO to a `--` comment where the better fix would go",
    breaks = function(_b: string, _h: string, _a: string, _m: {string: boolean}): boolean
      return true
    end },
  { name = "path", pattern = "%f[%w_]internal/build/", fix = "say what a caller needs, not where the build keeps it",
    breaks = function(_b: string, _h: string, _a: string, _m: {string: boolean}): boolean
      return true
    end },
  { name = "path", pattern = "%f[%w_]internal%.build%.[%w_]+[%w_.]*", fix = "say what a caller needs, not which build module does it",
    breaks = function(before: string, hit: string, _a: string, modules: {string: boolean}): boolean
      return before ~= "/" and before ~= "." and names_a_module(hit, modules)
    end },
  { name = "path", pattern = "%f[%w_]core/", fix = "say what a caller needs, not which C file does it",
    breaks = function(_b: string, _h: string, _a: string, _m: {string: boolean}): boolean
      return true
    end },
  { name = "path", pattern = "internal%.cosmic%f[^%w_]",
    fix = "say what a caller needs, not which internal module does it",
    breaks = function(_b: string, _h: string, _a: string, _m: {string: boolean}): boolean
      return true
    end },
  { name = "path", pattern = "internal/cosmic/", fix = "say what a caller needs, not which internal module does it",
    breaks = function(_b: string, _h: string, _a: string, _m: {string: boolean}): boolean
      return true
    end },
  { name = "path", pattern = "%f[%w_]vendor/", fix = "say what a caller needs, not which vendored tree does it",
    breaks = function(_b: string, _h: string, _a: string, _m: {string: boolean}): boolean
      return true
    end },
  -- A C file's name: a word of three letters or more and `.c` or `.h`,
  -- not a system header in angle brackets nor the tail of a dotted name.
  { name = "path", pattern = "%f[%w_][%l_][%l_][%l_]+%.[ch]%f[^%w_]",
    fix = "say what a caller needs, not which C file does it",
    breaks = function(before: string, _h: string, after: string, _m: {string: boolean}): boolean
      return before ~= "<" and before ~= "." and after ~= ">" and after ~= "."
    end },
}

--- Every `---` doc text that a public source shows in `db` (see
--- `symbols.shown_docs`: a public module's, [`core/syscalls.h`]'s, which
--- is [`cosmic.sys`], and the shipped user guides'), and every `--` run
--- adjacent to a declaration, which `cosmic docs` folds into its doc
--- text, that carries a `TODO:` or cites an implementation path, one
--- line per hit as `<file>:<line>: <module> <symbol>: ...` with the
--- fix, and then each name in `excused` (by default `doc_exempt`) that
--- nothing matches any more.
---
--- A doc is what `cosmic docs` shows a caller ([`link_text.unlinked`]:
--- no definition a code span's link reads), in a binary that carries
--- neither the build nor the C. A TODO belongs in a `--` comment set
--- off from the doc by a blank line (doc/writing.md); a path or an `internal.build.`
--- module is a fact about the implementation, which the doc says as
--- what a caller can rely on. The paths refused are `internal/build/`, a
--- `internal.build.<module>` the tree has, `core/`, `internal.cosmic`,
--- `internal/cosmic/`, `vendor/` and a C file's name (`foo.c`, not a
--- header in angle brackets). `build.zig` is a file name, not a module.
--- @param files where given, the files (paths from the tree's root) whose docs are checked, as a run of `cosmic fix` over
---   some paths checks them: no word is said of an exemption, since the files not named may match it
function tree_docs.public_docs(db: Build, excused?: {string: string}, files?: {string: boolean}): {string}
  excused = excused or doc_exempt
  local named = ""
  local values: mut {Sqlite.Value} = {}
  if files ~= nil then
    local marks: mut {string} = {}
    for file in pairs(files) do
      values[#values + 1] = { text = file }
      marks[#marks + 1] = "?"
    end
    named = " AND d.file IN (" .. table.concat(marks, ", ") .. ")"
  end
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
        if rule.breaks(before, hit, after, modules) then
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
      stale[#stale + 1] = key .. ": exempt, but its doc no longer breaks the rule -- " ..
        "remove the exemption"
    end
  end
  table.sort(stale)
  for _, line in ipairs(stale) do
    out[#out + 1] = line
  end
  return out
end

--- The literal plurals after a number that may stay, by
--- `<file>:<noun>`, and why each does. An entry masks every place in
--- that file that puts `<noun>` after a number, so the reason holds for
--- all of them.
local plural_exempt: mut {string: string} = {}

plural_exempt["internal/build/vendor.tl:files"] = "runs on the bootstrap release " ..
  "(bin/vendor), which cannot require internal.build.plural"
plural_exempt["internal/build/confine.tl:paths"] = "a count above the unveil limit, so never 1; " ..
  "every worker loads internal.build.confine, and none loads internal.build.plural"
plural_exempt["cmd/cosmic/fetch.tl:digests"] = "\"name different sha256 digests\": two differ, so never 1"
plural_exempt["internal/build/test_key.tl:tables"] = "a label before its value (\"tables <digest>\"), not a count"
plural_exempt["cosmic/net.tl:bytes"] = "SOCKET_NAME_MAX is the platform's sun_path size, never 1"
plural_exempt["internal/build/patch.tl:matches"] = "runs on the bootstrap release " ..
  "(bin/vendor applies patches), which cannot require internal.build.plural"
plural_exempt["internal/build/zig_fetch.tl:attempts"] = "runs on the bootstrap release " ..
  "(bin/zig), which cannot require internal.build.plural"

--- The lines [`plurals`] says of `sources` (`{file, source}` pairs), and the `<file>:<noun>` keys found, which an exemption in
--- `excused` matches; `read` as [`plurals`] takes it.
local function plural_lines(sources: {{string}}, excused: {string: string}, read?: {string: tree_docs.Plurals}):
    mut {string}, {string: boolean}
  local out: mut {string} = {}
  local found: mut {string: boolean} = {}
  for _, row in ipairs(sources) do
    local file_name, source_text = row[1], row[2]
    local kept = if read ~= nil and file_name ~= nil then read[file_name] else nil end
    local sites: {{string}}?
    local parse_trouble: string?
    if file_name == nil or source_text == nil then
      out[#out + 1] = "a source to check for plurals is a file's path and its text"
      sites = {}
    elseif kept ~= nil and kept.source == source_text then
      sites = kept.sites
    else
      sites, parse_trouble = PluralSites.of_source(source_text, file_name)
    end
    if sites == nil then
      out[#out + 1] = (file_name or "?") .. ": cannot read it to check its plurals: " .. (parse_trouble or "")
    else
      for _, site in ipairs(sites) do
        local line, noun, literal, fix = site[1], site[2], site[3], site[4]
        if file_name ~= nil and line ~= nil and noun ~= nil and literal ~= nil and fix ~= nil then
          local key = file_name .. ":" .. noun
          found[key] = true
          if excused[key] == nil then
            out[#out + 1] = file_name .. ":" .. line .. ": `" .. literal ..
              "` puts the literal plural `" .. noun .. "` after a number, which reads \"1 " ..
              noun .. "\" -- " .. fix
          end
        end
      end
    end
  end
  return out, found
end

--- Every place in the Teal sources under `internal/build/`, `cmd/` and
--- `cosmic/` of `db` (a test's excepted), and in `extra` (`{file,
--- source}` pairs), that puts a literal plural noun
--- after a number, as `<file>:<line>: ...` with the fix, and then each
--- name in `excused` (by default `plural_exempt`) that nothing matches
--- any more.
---
--- The two spellings refused are a value that is not provably a string
--- joined to a literal by `..` (`#rows .. " tests"`, `tostring(n) ..
--- " files"`, `(a - b) .. " rows"`, `count .. " closure stores"`), and a
--- `%d` in a literal followed by one (`"%d files"`). Either prints "1
--- tests"; `plural.count(n, "test")` is right for every count, and
--- [`plural.noun`] when the line prints the number itself. The noun is
--- the first word of the literal after its space, or the second when
--- the first is not a verb or particle; a value in front of a verb
--- (`name .. " needs"`) is passed over, and a count spelled by a name
--- in front of a plural that is right for it (a count that cannot be 1)
--- goes in `plural_exempt` with the reason.
--- @param read what [`PluralSites.found_in`] found before the checks, by file: a
---   file whose text is the one read there is not parsed again
function tree_docs.plurals(db: Build, extra?: {{string}}, excused?: {string: string},
                           read?: {string: tree_docs.Plurals}): {string}
  excused = excused or plural_exempt
  -- The files are those a run of some paths holds to the plurals too ([`PluralSites.read_by_check`]), so the two agree.
  local rows, trouble = db:rows(
    "SELECT file, CAST(inflate(source) AS TEXT) FROM modules WHERE kind <> 'test' " ..
      "AND file GLOB '*.tl' AND file NOT GLOB '*.d.tl' AND (file GLOB 'internal/build/*' " ..
      "OR file GLOB 'cmd/*' OR file GLOB 'cosmic/*' OR file GLOB 'internal/cosmic/*' OR file GLOB 'ci/*') ORDER BY file")
  if rows == nil then
    return { "reading the sources: " .. tostring(trouble) }
  end
  local sources: mut {{string}} = {}
  for _, row in ipairs(rows) do
    local file = row:text(1)
    if PluralSites.read_by_check(file) then sources[#sources + 1] = { file, row:text(2) } end
  end
  for _, row in ipairs(extra or {}) do
    sources[#sources + 1] = row
  end
  local out, found = plural_lines(sources, excused, read)
  local stale: mut {string} = {}
  for key in pairs(excused) do
    if found[key] ~= true then
      stale[#stale + 1] = key .. ": exempt, but nothing there writes a literal plural " ..
        "after a number any more -- remove the exemption"
    end
  end
  table.sort(stale)
  for _, tail in ipairs(stale) do
    out[#out + 1] = tail
  end
  return out
end

--- [`plurals`] over `sources` alone (`{file, source}` pairs, each file a path from the tree's root), with no word on an
--- exemption nothing matches: what a run of `cosmic fix` over some paths holds them to, where the whole tree's check
--- takes its sources from the projection. A file [`plurals`] does not read is passed over.
function tree_docs.plurals_of(sources: {{string}}, excused?: {string: string}): {string}
  local read: mut {{string}} = {}
  for _, row in ipairs(sources) do
    local file = row[1]
    if file ~= nil and PluralSites.read_by_check(file) then read[#read + 1] = row end
  end
  local out, _ = plural_lines(read, excused or plural_exempt)
  return out
end

return tree_docs
