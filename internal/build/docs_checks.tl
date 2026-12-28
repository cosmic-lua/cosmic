--- The checks over what `cosmic docs` shows a user, which
--- [`internal.build.tree_checks`] runs beside its own: the pages a release binary
--- renders (`rendered`), the names those pages and the guides and
--- help texts refer to (`references`), and what a search in words finds
--- (`searches`).
---
--- Each reads the tree's projection, `cosmic.db`, through
--- [`internal.build.docs`]'s own view marked as a public source: the view a
--- project sees of the binary it builds with, so a page here is the
--- page a user gets, made by the code that makes it.

local help_source = require("internal.build.help_source")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local build_schema = require("internal.build.schema")
local type Build = build_schema.Build
local String = require("cosmic.string")
local docs = require("internal.build.docs")
local Doc = require("cosmic.doc")
local symbols = require("internal.cosmic.symbols")
local writer = require("internal.build.writer")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): the docs, examples, uses or links of the database it is handed.
local _ = require("internal.build.reads.all")

local record docs_checks
  --- What `rendered` lets stand, each with its reason.
  record Exempt
    --- Public members without a doc comment, by `<module>.<symbol>`.
    undocumented: {string: string}
    --- Records a module returns that no public signature names, by
    --- `<module>.<record>`.
    surfaces: {string: string}
  end

  --- A search in words and what it must find.
  record Search
    query: string
    --- Symbols of which at least one must appear among the first three results. A trailing `.` matches every symbol
    --- under a prefix (`Hash.` matches any symbol of `Hash`).
    reaches: {string}
  end
end

--- Builds and opens the release-binary subset of the projection at `whole` ([`internal.build.writer`]'s `carried`),
--- containing only the rows a public source has so queries never touch the rest. Writes the database at `scratch`,
--- opens it and unlinks it so nothing is left behind. If `kept` is true, leaves the file at `scratch` for another
--- process to open, and the caller removes it when done.
function docs_checks.carried(whole: string, scratch: string, kept?: boolean): Build?, string
  local made, made_trouble = writer.carried(whole, scratch)
  if not made then
    return nil, made_trouble
  end
  local db, open_trouble = Sqlite.open(scratch, { schema = build_schema.Build })
  if kept == true then
    if db == nil then
      local _, _ = Fs.remove(scratch)
      return nil, tostring(open_trouble)
    end
    return db, ""
  end
  local removed, remove_trouble = Fs.remove(scratch)
  if db == nil then
    return nil, tostring(open_trouble)
  end
  if not removed then
    local _, _ = db:close()
    return nil, tostring(remove_trouble)
  end
  return db, ""
end

--- The kinds whose page lists other symbols, which only the renderer
--- knows how to list.
local containers: {string: boolean} = {
  record = true, interface = true, enum = true, type = true,
}

--- The records a module returns whose members are not named for it, so
--- the page cannot tell them from a `local` type of the module's own,
--- by `<module>.<record>`, and why each is shown. None today: a module
--- whose value is typed by such a record says so in its own row's
--- signature (`local module: Module`), which names it.
local surfaces: {string: string} = {}

--- The backticked `cosmic docs <query>` and `Module.symbol` references
--- that name nothing, by the text between the backticks, and why each
--- is fine.
local unresolved: mut {string: string} = {}

unresolved["cosmic docs Tally.words"] = "the project guide's own module, which its " ..
  "reader has just written"

--- The public members left without a doc comment, by
--- `<module>.<symbol>` as `cosmic docs` names them, and why each is
--- fine or what it waits on.
local undocumented: {string: string} = {}

--- Lua pattern for what precedes an internal path (`internal/cosmic/`, `internal/build/`, `core/`) or a build module
--- name (`internal.cosmic.`) in a rendered page's text.
local boundary = "[^%w_/%.]"

local internal_paths: {string} = { "internal/cosmic/", "internal/build/", "core/", "internal%.cosmic%." }

--- Returns the internal path named in `line` outside a code sample, or nil if there is none.
local function internal_in(line: string): string?
  -- Each path has one of the two, and few lines have either.
  if line:find("/", 1, true) == nil and line:find("internal.", 1, true) == nil then return nil end
  local padded = " " .. line
  for _, pattern in ipairs(internal_paths) do
    local from = padded:find(boundary .. pattern)
    if from ~= nil then
      return (padded:match(boundary .. "(" .. pattern .. "[%w_/%.]*)", from))
    end
  end
  return nil
end

--- Returns the lines of a rendered page that are prose or listings. Excludes the first line (the location line, such
--- as `cosmic.fs Fs.read (cosmic/fs.tl:37)`, which names the file on purpose) and example source code, which is a
--- worked program and may contain any text.
local function shown_prose(lines: {string}): {string}
  local out: mut {string} = {}
  local source = false
  local example = false
  for at, line in ipairs(lines) do
    if at > 1 then
      if line:match("^  example ") ~= nil then
        example = true
        source = false
        out[#out + 1] = line
      elseif example and line:sub(1, 4) == "    " then
        source = true
      elseif line:match("^  %S") ~= nil then
        example = false
        source = false
        out[#out + 1] = line
      elseif not source then
        out[#out + 1] = line
      end
    end
  end
  return out
end

--- Returns true if a rendered line lists a member whose name a module keeps to itself: a field, value or function
--- written `_name`.
local function private_member(line: string): boolean
  return line:match("^%s+_[^_][%w_]*%??:") ~= nil or
    line:match("^%s+function [%w_%.]*[%.:]_[^_][%w_]*%(") ~= nil or
    line:match("^%s+function _[^_][%w_]*%(") ~= nil or
    line:match("^%s+_[^_][%w_]*%(") ~= nil
end

--- Returns the rendering problems found in the projection `db` when read as a public source. Every public module,
--- record, enum, interface, type and function is looked up as `cosmic docs <name>` would; modules and types are
--- rendered, and fields and enum values are checked by their row and by the page of the type that lists them.
---
--- - Every name the index lists resolves to a page, and so does every name a type's page lists under a type it stands
---   for ([`Child.Options.fds`], [`Sqlite.Handle.exec`]).
--- - No `local` type is shown unless a public signature names it (a record the module returns is named by its members
---   instead), and no `_`-named member is listed.
--- - No `--` appears in a signature, where a comment inside a function body would surface.
--- - Every public function and every field of a public record has a doc comment; `exempt.undocumented` lists the
---   exceptions and why, and an exempted member that is now documented is reported as stale.
--- - No internal path (`internal/cosmic/`, `internal/build/`, `core/`) appears in prose, including a note under an
---   inherited member. The first line of a page, which locates the declaration in its file, is not prose, and an
---   example's source is a program of its own. A member inherited from an `internal.cosmic` type is shown without a
---   location, so no internal file is named for it.
---
--- `exempt` holds the exemptions to allow and defaults to the tree's own. If `files` is given, only the modules in
--- those files (by path from the root, for a narrowed `cosmic fix <paths>`) are checked. An exemption for another
--- module is not reported as stale.
function docs_checks.rendered(db: Build, exempt?: docs_checks.Exempt, files?: {string: boolean}): {string}
  local excused = (exempt and exempt.undocumented) or undocumented
  local kept = (exempt and exempt.surfaces) or surfaces
  local out: mut {string} = {}
  local read_view, view_trouble = docs.view({ db }, { true })
  if read_view == nil then
    return { "reading the view: " .. view_trouble }
  end
  local view: Doc.View = read_view
  local read_public, _ = symbols.public_modules(db)
  local public = read_public or {}
  local index, index_trouble = Doc.index(view)
  if index == nil then
    return { "reading the index: " .. tostring(index_trouble) }
  end
  local modules: {Doc.Summary} = index
  local rows, trouble = db:rows(
    "SELECT d.module, d.symbol, d.source_symbol, d.kind, d.signature, d.text, d.file, d.line " ..
      "FROM docs d WHERE d.module GLOB 'cosmic.*' AND d.module NOT LIKE '%\\_example' ESCAPE '\\' " ..
      "AND " .. symbols.shown_docs("d", true) .. " ORDER BY d.module, d.id")
  if rows == nil then
    return { "reading the docs: " .. tostring(trouble) }
  end
  local shown: Sqlite.Rows = rows
  -- The modules to check: all modules, or only those declared in `files`.
  local judged: {string: boolean}? = nil
  if files ~= nil then
    local declared: mut {string: boolean} = {}
    for _, row in ipairs(shown) do
      if files[row:text(7)] == true then declared[row:text(1)] = true end
    end
    judged = declared
  end
  local function judges(module: string): boolean
    return judged == nil or judged[module] == true
  end

  -- Several modules declare `Entry.path`, so one lookup serves each.
  local looked: mut {string: Doc.Lookup} = {}
  local function lookup(name: string): Doc.Lookup?
    local found = looked[name]
    if found == nil then
      local fresh, found_trouble = Doc.lookup(view, name)
      if fresh == nil then
        local said = name .. ": " .. tostring(found_trouble)
        out[#out + 1] = said
        return nil
      end
      looked[name] = fresh
      found = fresh
    end
    return found
  end

  -- Checks a container's rendered page against what a reader may see, and checks each name it lists under a type it
  -- stands for.
  local function inspect(label: string, entry: Doc.Entry)
    local lines, render_trouble = Doc.render(view, entry)
    if lines == nil then
      local said = label .. ": " .. tostring(render_trouble)
      out[#out + 1] = said
      return
    end
    for _, line in ipairs(lines) do
      if private_member(line) then
        table.insert(out, label .. ": lists a member the module keeps to itself: " ..
            String.trim(line))
      end
    end
    for _, line in ipairs(shown_prose(lines)) do
      local path = internal_in(line)
      if path ~= nil then
        out[#out + 1] = label .. ": names " .. path .. " in its prose"
        break
      end
    end
    -- A type that stands for another lists its target's members, and each must resolve as `Type.member`.
    local alias = entry.signature:match("^type ") ~= nil
    local inherited = false
    for _, line in ipairs(lines) do
      local title = line:match("^  ([%a ]+):$")
      if title ~= nil then
        inherited = title:match("^inherited ") ~= nil or title == "methods" or
          (alias and title ~= "options")
      elseif line:match("^  %S") ~= nil then
        inherited = false
      elseif inherited and line:match("^    [%a_]") ~= nil then
        -- A mutable field is listed with `mut`.
        local name = assert(line:match("^    mut ([%w_]+)") or line:match("^    ([%w_]+)"),
          "a line that starts with a letter or an underscore has a name")
        local asked = entry.source_symbol .. "." .. name
        local reached = lookup(asked)
        local found = false
        if reached ~= nil then
          for _, item in ipairs(reached) do
            if item.module == entry.module and item.source_symbol == asked then
              found = true
            end
          end
        end
        if reached ~= nil and not (found and reached.exact) then
          out[#out + 1] = label .. ": lists `" .. name .. "`, but `cosmic docs " ..
            asked .. "` does not return it"
        end
      end
    end
  end

  -- A module's page and the index's line for it.
  for _, summary in ipairs(modules) do
    local found = if judges(summary.module) then lookup(summary.module) else nil end
    if found ~= nil and (#found == 0 or not found.exact) then
      out[#out + 1] = "the index lists " .. summary.module .. ", but `cosmic docs " ..
        summary.module .. "` does not resolve it"
    end
    if found ~= nil and public[summary.module] == true then
      local answered = false
      for _, entry in ipairs(found) do
        if entry.module == summary.module and entry.symbol == "" then
          answered = true
          inspect(summary.module, entry)
          -- A module typed as another record has a row with no text if it has no doc comment.
          if entry.text:match("%S") == nil then
            out[#out + 1] = summary.module .. ": no doc comment of its own; write one at the top of its file"
          end
        end
      end
      if not answered then
        out[#out + 1] = summary.module .. ": `cosmic docs " .. summary.module ..
          "` does not return its page"
      end
    end
  end

  -- A `local` type is shown only if a public signature names it, or if it is the record the module returns, whose
  -- members are named for it ([`Fs.read`] is `read`). Nothing else private to a module is shown.
  local signatures: mut {string: mut {string}} = {}
  local canonical: mut {string: boolean} = {}
  for _, row in ipairs(shown) do
    local module, symbol, source_symbol, signature = row:text(1), row:text(2), row:text(3), row:text(5)
    local held = signatures[module] or {}
    signatures[module] = held
    table.insert(held, " " .. signature .. " ")
    if symbol ~= source_symbol then
      local stem = assert(source_symbol:match("^[^.:]*"), "the pattern ^[^.:]* matches the empty text")
      canonical[module .. "\n" .. stem] = true
    end
  end

  local used: mut {string: boolean} = {}
  local kept_used: mut {string: boolean} = {}
  for _, row in ipairs(shown) do
    local module, symbol, source_symbol, kind, signature, text =
      row:text(1), row:text(2), row:text(3), row:text(4), row:text(5), row:text(6)
    local key = module .. "." .. source_symbol
    local where = row:text(7) .. ":" .. tostring(row:integer(8)) .. ": " .. key
    if symbol ~= "" and judges(module) then
      if signature:gsub("^local ", ""):find("--", 1, true) ~= nil then
        table.insert(out, where .. ": the signature has a comment in it: " ..
            signature:gsub("%s+", " "))
      end
      if source_symbol:find("[.:]_[^_]") ~= nil or source_symbol:find("^_[^_]") ~= nil then
        out[#out + 1] = where .. ": a member the module keeps to itself is shown"
      end
      for line in String.lines(text) do
        local path = internal_in(line)
        if path ~= nil then
          out[#out + 1] = where .. ": names " .. path .. " in its prose"
          break
        end
      end
      -- A function or a container has a page of its own to reach.
      if kind == "function" or kind == "method" or containers[kind] == true then
        local found = lookup(source_symbol)
        local answer: Doc.Entry? = nil
        if found ~= nil then
          for _, entry in ipairs(found) do
            if entry.module == module and entry.source_symbol == source_symbol then
              answer = entry
            end
          end
        end
        if found ~= nil and answer == nil then
          out[#out + 1] = where .. ": `cosmic docs " .. source_symbol .. "` does not return it"
        elseif answer ~= nil and containers[kind] == true then
          inspect(module .. " " .. source_symbol, answer)
        end
      end
      if signature:sub(1, 6) == "local " and source_symbol:find("[.:]") == nil and
          containers[kind] == true and canonical[module .. "\n" .. source_symbol] ~= true then
        local named = false
        local module_signatures = assert(signatures[module], "every module of the rows has its signatures")
        for _, other in ipairs(module_signatures) do
          if other:find("[^.%w_]" .. source_symbol .. "[^%w_]") ~= nil and
              other ~= " " .. signature .. " " then
            named = true
            break
          end
        end
        if not named then
          if kept[key] ~= nil then
            kept_used[key] = true
          else
            out[#out + 1] = where .. ": a `local` " .. kind ..
              " that no public signature names is shown"
          end
        end
      end
      -- `type Result = Result` re-exports a type and uses the type's own docs.
      local under = source_symbol:match("^(.*)%.[^.]*$")
      local is_field = kind == "field" and under ~= nil and signature:sub(1, 5) ~= "type "
      if (kind == "function" or kind == "method" or is_field) and text:match("%S") == nil then
        if excused[key] ~= nil then
          used[key] = true
        else
          out[#out + 1] = where .. ": no doc comment (write one, or name it in " ..
            "`undocumented` with the reason)"
        end
      end
    end
  end
  -- An exemption names its module and then the symbol ([`cosmic.fs.Fs.read`]). When only some modules are checked,
  -- exemptions for other modules are neither used nor stale. The longest module name that a key starts with owns it:
  -- `cosmic.mcp.server.X` does not belong to cosmic.mcp.
  local all_modules: mut {string: boolean} = {}
  if judged ~= nil then
    for _, row in ipairs(shown) do
      all_modules[row:text(1)] = true
    end
  end
  local function judged_key(key: string): boolean
    if judged == nil then return true end
    local owner = ""
    for module in pairs(all_modules) do
      if #module > #owner and key:sub(1, #module + 1) == module .. "." then owner = module end
    end
    return judged[owner] == true
  end
  for key, reason in pairs(excused) do
    if used[key] ~= true and judged_key(key) then
      out[#out + 1] = key .. ": excused (" .. reason .. "), but it is documented or gone"
    end
  end
  for key, reason in pairs(kept) do
    if kept_used[key] ~= true and judged_key(key) then
      out[#out + 1] = key .. ": kept as a surface (" .. reason .. "), but it is gone"
    end
  end
  table.sort(out)
  return out
end

--- Returns every backticked span in `text` outside fenced blocks, with line breaks replaced by spaces. Doc comments
--- can wrap anywhere.
local function spans(text: string): {string}
  local out: mut {string} = {}
  local prose = (text:gsub("```.-```", " "):gsub("%s+", " "))
  for span in prose:gmatch("`([^`]+)`") do
    out[#out + 1] = span
  end
  return out
end

--- Returns true if `word` is a placeholder the reader fills in (`<module>`, `[verb]`, `...`, or an option) rather
--- than a name to resolve.
local function placeholder(word: string): boolean
  return word:find("[<>%[%]]") ~= nil or word:find("...", 1, true) ~= nil or
    word:sub(1, 1) == "-"
end

--- Returns the broken references in `db` and `help`: a backticked `cosmic docs <q>` whose query finds no page, a
--- `cosmic help <verb>` that names no verb, or a `Module.symbol` ([`Fs.read`]) of a public module that resolves to no
--- symbol. Checks each public module's docs (the module's own and its symbols'), each user guide, and every text
--- `cosmic help` prints.
---
--- `help` maps each query to the text `cosmic help` prints (see [`internal.build.help_source`]'s `texts`) and
--- defaults to empty. `verbs` lists the verbs `cosmic help <verb>` accepts and defaults to the verbs dispatch
--- provides ([`internal.build.help_source`]'s `verbs`). `allowed` maps intentionally dangling references (by the text
--- between the backticks) to their reasons and defaults to the tree's own. An entry in `allowed` that now resolves is
--- reported as stale.
---
--- If `files` is given, checks only the docs in those files (by path under the tree's root). In that mode, help texts
--- are skipped and stale `allowed` entries are not reported, because detecting stale entries requires all files.
function docs_checks.references(db: Build, help?: {string: string},
                                verbs?: {string}, allowed?: {string: string},
                                files?: {string: boolean}): {string}
  help = help or {}
  local dangling = allowed or unresolved
  local danglers: mut {string: boolean} = {}
  local known: mut {string: boolean} = { exit = true }
  for _, verb in ipairs(verbs or help_source.verbs().order) do
    known[verb] = true
  end
  local read_view, view_trouble = docs.view({ db }, { true })
  if read_view == nil then
    return { "reading the view: " .. view_trouble }
  end
  local view: Doc.View = read_view
  local index, index_trouble = Doc.index(view)
  if index == nil then
    return { "reading the index: " .. tostring(index_trouble) }
  end
  -- The record a library module returns is its last name, capitalized: `Fs` for [`cosmic.fs`]. A module that a closed
  -- directory keeps to itself counts too, so a public page naming its symbol ([`Router.match`]) is checked against
  -- what a reader can look up.
  local records: mut {string: boolean} = {}
  local library, library_trouble = db:rows("SELECT path FROM modules WHERE kind = 'module' AND " ..
      symbols.library_modules("path"))
  if library == nil then
    return { "reading the modules: " .. tostring(library_trouble) }
  end
  -- Each library module that a closed directory keeps to itself, by its name and by its file. A public page that
  -- names such a module sends its reader to a page `cosmic docs` does not have.
  local kept: mut {string: boolean} = {}
  local read_public, _ = symbols.public_modules(db)
  local public = read_public or {}
  for _, row in ipairs(library) do
    local path = row:text(1)
    local last = path:match("[^.]+$")
    if last ~= nil then
      records[last:sub(1, 1):upper() .. last:sub(2)] = true
    end
    if public[path] ~= true then
      kept[path] = true
      kept[path:gsub("%.", "/") .. ".tl"] = true
      kept[path:gsub("%.", "/") .. "/init.tl"] = true
    end
  end
  local rows, trouble = db:rows(
    "SELECT d.module, d.symbol, d.text, d.file, d.line FROM docs d WHERE " ..
      "d.module NOT LIKE '%\\_example' ESCAPE '\\' AND d.text <> '' AND " ..
      symbols.shown_docs("d", true) .. " ORDER BY d.module, d.id")
  if rows == nil then
    return { "reading the docs: " .. tostring(trouble) }
  end
  local texts: Sqlite.Rows = rows

  local out: mut {string} = {}
  local answered: mut {string: boolean} = {}
  -- Maps each removed query in cosmic.removed to what to write instead. `cosmic docs` still finds a removed name, but
  -- a page that names it is stale.
  local gone: mut {string: string} = {}
  -- Returns true if `query` resolves as an exact symbol, a worked example by its own name
  -- (`cosmic docs records_interfaces_methods`, [`Search.named`]), or a multi-word query.
  local function resolves(query: string): boolean
    local words: mut {string} = {}
    for word in query:gmatch("%S+") do
      words[#words + 1] = word
    end
    local asked = Doc.asked(words)
    if asked == nil then
      return true
    end
    if #asked > 1 then
      for _, one in ipairs(asked) do
        if not resolves(one) then return false end
      end
      return true
    end
    local cached = answered[query]
    if cached == nil then
      local found, _ = Doc.lookup(view, query)
      cached = found ~= nil and #found > 0 and (found.exact or query:find(" ", 1, true) ~= nil)
      local top = if found ~= nil then found[1] else nil end
      if top ~= nil and top.kind == "removed" then
        gone[query] = top.text
        cached = false
      end
      answered[query] = cached
    end
    return cached
  end
  --- Returns true if `span` is a private library module or a symbol under one (`cosmic.web.router.Router.match`).
  local function names_kept(span: string): boolean
    local name: string? = span
    while name ~= nil do
      if public[name] == true then return false end
      if kept[name] == true then return true end
      name = name:match("^(.+)%.[^.]+$")
    end
    return false
  end
  local function check(where: string, text: string, module?: string)
    for _, span in ipairs(spans(text)) do
      local problem: string? = nil
      local query = span:match("^cosmic docs (.+)$")
      local verb = span:match("^cosmic help (%S+)$")
      if query ~= nil then
        query = query:gsub("^([\"'])(.*)%1$", "%2")
        if not placeholder(query) and not resolves(query) then
          local removal = gone[query]
          problem = if removal ~= nil then "names a removed symbol: " .. removal else
            "finds nothing" end
        end
      elseif verb ~= nil then
        if not placeholder(verb) and known[verb] ~= true then
          problem = "names no verb"
        end
      elseif names_kept(span) then
        problem = "names a module the library keeps to itself"
      else
        local chain = span:match("^(%u[%w]*[%.:][%w_%.:]*[%w_])")
        local head = if chain ~= nil then chain:match("^[%w]+") else nil end
        if chain ~= nil and head ~= nil and records[head] == true and
            (#chain == #span or span:sub(#chain + 1, #chain + 1):match("[%s(]") ~= nil) then
          chain = chain:gsub(":", ".")
          -- A name declared in the module itself wins, as it does for links: a local class's member (`Client.serve`
          -- in cosmic.tailscale) is not another module's `client`.
          if not resolves(chain) and (module == nil or not resolves(module .. "." .. chain)) then
            local removal = gone[chain]
            problem = if removal ~= nil then "names a removed symbol: " .. removal else
              "names no symbol" end
          end
        end
      end
      if problem ~= nil then
        if dangling[span] ~= nil then
          danglers[span] = true
        else
          out[#out + 1] = where .. ": `" .. span .. "` " .. problem
        end
      end
    end
  end
  for _, row in ipairs(texts) do
    if files == nil or files[row:text(4)] == true then
      check(row:text(4) .. ":" .. tostring(row:integer(5)) .. ": " .. row:text(1) ..
          (if row:text(2) ~= "" then " " .. row:text(2) else "" end), row:text(3), row:text(1))
    end
  end
  if files ~= nil then
    table.sort(out)
    return out
  end
  for name, text in pairs(help) do
    check("`cosmic help" .. (if name ~= "" then " " .. name else "" end) .. "`", text)
  end
  for span, reason in pairs(dangling) do
    if danglers[span] ~= true then
      out[#out + 1] = "`" .. span .. "` is allowed to dangle (" .. reason ..
        "), but it resolves or is gone"
    end
  end
  table.sort(out)
  return out
end

--- What a person types and the symbols they mean by it.
local SEARCHES: {docs_checks.Search} = {
  { query = "read a file", reaches = { "Fs.read" } },
  { query = "reading files", reaches = { "Fs.read" } },
  { query = "run a program", reaches = { "Child.run" } },
  { query = "parse json", reaches = { "Json.decode" } },
  { query = "write a test", reaches = { "Layout", "cosmic.layout", "cosmic.test" } },
  { query = "sleep", reaches = { "Clock.sleep" } },
  { query = "http get", reaches = { "Http.get" } },
  { query = "sha256", reaches = { "Hash." } },
  { query = "temporary directory", reaches = { "Fs.mkdtemp" } },
  { query = "command line options", reaches = { "Flags.parse" } },
}

--- Returns a report for each word search in `wanted` whose expected symbol is not among the first three results over
--- `db`. Each report includes the results returned and where each is, because a word added to a doc comment there may
--- have pushed the expected symbol below them. `wanted` lists the searches and what each must find, and defaults to
--- the standard library searches.
function docs_checks.searches(db: Build, wanted?: {docs_checks.Search}): {string}
  local view, view_trouble = docs.view({ db }, { true })
  if view == nil then
    return { "reading the view: " .. view_trouble }
  end
  local out: mut {string} = {}
  for _, search in ipairs(wanted or SEARCHES) do
    local found, trouble = Doc.lookup(view, search.query)
    if found == nil then
      out[#out + 1] = "`cosmic docs " .. search.query .. "`: " .. tostring(trouble)
    else
      local answers: mut {string} = {}
      local reached = false
      for at = 1, math.min(#found, 3) do
        local entry = assert(found[at])
        local name = if entry.symbol == "" then entry.module else entry.source_symbol end
        answers[at] = name .. " (" .. entry.file .. ":" .. tostring(entry.line) .. ")"
        for _, reach in ipairs(search.reaches) do
          reached = reached or name == reach or (reach:sub(-1) == "." and String.starts_with(name, reach))
        end
      end
      if not reached then
        out[#out + 1] = "`cosmic docs " .. search.query .. "` does not find " .. table.concat(search.reaches, " or ") ..
          " in its first three results: " .. (if #answers > 0 then table.concat(answers, ", ") else "none" end) ..
          "; reword the doc comment that uses these words"
      end
    end
  end
  return out
end

return docs_checks
