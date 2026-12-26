--- What cosmic says of itself as pages of the web, one for each address that a person may be sent to: a module
--- (`docs/cosmic.csv`), a code of the checker (`errors/nil_not_allowed`), a guide (`guides/sql`) and a verb (`help/test`), with a list
--- of each kind (`docs`). They hold what `cosmic docs` and `cosmic help` say of the same name, read from the database that
--- a cosmic carries. `cosmic desktop` serves them ([`cmd/cosmic/desktop.tl`]), and desktop/programs.sh writes them for
--- the published site.
---
--- A page is text that is there at once: it needs no script and does not start the desktop. Each is made as Markdown, which
--- its address with `.md` after it gives as it is, for a program. A script, pages.js, only searches: it reads
--- `names.json`, which says where each name is, and it takes a name that has no page of its own (`docs/Csv.decode`) there.

local Array = require("cosmic.array")
local Cli = require("cmd.cosmic.cli")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Highlight = require("cosmic.highlight")
local Html = require("cosmic.html")
local Json = require("cosmic.json")
local Markdown = require("cosmic.markdown")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local link_resolve = require("internal.build.link_resolve")
local link_text = require("internal.cosmic.link_text")

local record Pages
  --- One page, as it is written.
  record Page
    title: string
    --- One sentence on what it is, as Markdown, for a list, a search engine and the preview in a chat.
    about: string
    --- Its text, as Markdown.
    markdown: string
  end

  --- Every page of one cosmic, by its address without the first `/`.
  record Book
    pages: {string: Page}
    --- Where each name is: a symbol, a module, a code, a guide or a verb, and the address of it.
    names: {string: string}
    --- The programs of the examples that run in the desktop, by the module and the name of each, as in
    --- cosmic.csv.decode.
    programs: {string: string}
    --- Which cosmic it is of, in words.
    version: string
  end

  --- A file of the site.
  record File
    type: string
    data: string
    --- Set where the address has no page.
    lost?: boolean
  end
end

--- The kinds of page, in the order of the line at the top of each.
local KINDS <const>: {{string}} = { { "docs", "Library" }, { "guides", "Guides" }, { "errors", "Errors" }, { "help", "Commands" } }

--- What a stage of the compiler is called where a person reads of its errors.
local STAGES <const>: {string: string} = {
  build = "the build", declaration = "declarations", generator = "the code generator", lexer = "the lexer",
  scope = "scopes", syntax = "the syntax", type = "types", warning = "warnings",
}

--- Where the source of cosmic is to be read.
local SOURCE <const> = "https://github.com/cosmic-lua/cosmic/blob/main/"

--- The columns of a command's help, which a page shows whole on a desk.
local WIDTH <const> = 92

--- The words of a guide's name that are not written as they are said.
local WRITTEN <const>: {string: string} = { api = "API", http = "HTTP", mcp = "MCP", sql = "SQL" }

--- The examples that need what a tab of a browser has not, such as a FIFO, a signal, a UDP socket or a file of cosmic's own
--- tree. desktop/tests/try.cjs runs every other one there.
local HOST <const>: {string: boolean} = {
  ["cosmic.child.run"] = true,
  ["cosmic.child.supervisor"] = true,
  ["cosmic.clock.span"] = true,
  ["cosmic.mdns.browse"] = true,
  ["cosmic.mdns.found"] = true,
  ["cosmic.mdns.group"] = true,
  ["cosmic.mdns.resolve"] = true,
  ["cosmic.mdns.responder"] = true,
  ["cosmic.mdns.several"] = true,
  ["cosmic.net.connect"] = true,
  ["cosmic.net.datagram"] = true,
  ["cosmic.net.interfaces"] = true,
  ["cosmic.net.multicast"] = true,
  ["cosmic.poll.readable"] = true,
  ["cosmic.poll.spawn"] = true,
  ["cosmic.poll.writable"] = true,
  ["cosmic.proc.find"] = true,
  ["cosmic.proc.user"] = true,
  ["cosmic.signal.guard"] = true,
  ["cosmic.signal.watch"] = true,
  ["cosmic.sqlite.private_and_migrated"] = true,
  ["cosmic.sqlite.snapshot"] = true,
  ["cosmic.stream.from_fd"] = true,
  ["cosmic.stream.to_fd"] = true,
  ["cosmic.tls.certs"] = true,
  ["cosmic.tls.client"] = true,
  ["cosmic.tls.leaf"] = true,
  ["cosmic.web.assets.embedded"] = true,
  ["cosmic.wireguard.start"] = true,
}

--- A row of `docs`.
local record Row
  symbol: string
  name: string
  kind: string
  signature: string
  text: string
  file: string
end

--- `text` with its first letter large.
local function capital(text: string): string
  return (text:gsub("^%l", string.upper))
end

--- `line` up to its first `mark` with a space after it, or none. A mark in code ends nothing.
local function up_to(line: string, mark: string): string?
  local stop = line:find(mark .. " ", 1, true)
  while stop ~= nil do
    local said = line:sub(1, stop)
    local _, marks = said:gsub("`", "")
    if marks % 2 == 0 then return said end
    stop = line:find(mark .. " ", stop + 1, true)
  end
  return nil
end

--- The longest that a page's one sentence may be in bytes, before it ends at a colon.
local LONG <const> = 160

--- The first sentence of `text`, on one line.
local function sentence(text: string): string
  local first = link_text.unlinked(text):match("^%s*(.-)\n%s*\n") or link_text.unlinked(text)
  local line = String.trim((first:gsub("%s+", " ")))
  local said = up_to(line, ".") or line
  if #said > LONG then said = up_to(said, ":") or said end
  return (said:gsub(":$", "."))
end

--- What a list says of `text`: its first sentence, as Markdown.
local function brief(text: string): string
  local said = sentence(text)
  return if said == "" then "" else ": " .. said end
end

--- `text` in a fence that nothing in it closes.
local function fenced(text: string, language: string): string
  local fence = "```"
  while text:find(fence, 1, true) ~= nil do fence = fence .. "`" end
  return fence .. language .. "\n" .. text:gsub("\n+$", "") .. "\n" .. fence
end

--- `text` with each link to a name (`` [`Fs.read`] ``) as one to its address in `to`, or as the name alone where it has none.
--- A link to a file, which a text of the file `file` names from its own folder, goes to the guide that it is, or to the source.
--- Code is left as it is.
local function linked(text: string, to: {string: string}, file: string): string
  local folder = file:match("^(.*/)") or ""
  local function placed(path: string, part: string): string
    if path == "" or path:find("^/") ~= nil or path:find("^%a+:") ~= nil then
      return "](" .. path .. part .. ")"
    end
    local parts: mut {string} = {}
    for part_of in (folder .. path):gmatch("[^/]+") do
      if part_of == ".." then
        parts[#parts] = nil
      elseif part_of ~= "." then
        parts[#parts + 1] = part_of
      end
    end
    local whole = table.concat(parts, "/")
    local guide = whole:match("^doc/guides/([%w-]+)%.md$")
    return "](" .. (if guide ~= nil then "/guides/" .. guide else SOURCE .. whole end) .. part .. ")"
  end
  local out: mut {string} = {}
  local fence: string? = nil
  for line in String.lines(link_text.untagged(text)) do
    local mark = line:match("^%s*(```+)")
    if mark ~= nil then
      if fence == nil then fence = mark elseif #mark >= #fence then fence = nil end
      out[#out + 1] = line
    elseif fence ~= nil or line:find("^    ") ~= nil then
      out[#out + 1] = line
    else
      local at_home = line:gsub("()%]%(([^%s%)#]*)(#?[^%s%)]*)%)", function(at: integer, path: string, part: string): string
        local _, marks = line:sub(1, at):gsub("`", "")
        return if marks % 2 == 1 then "](" .. path .. part .. ")" else placed(path, part) end
      end)
      out[#out + 1] = (at_home:gsub("%[`([^`%]]+)`%]()", function(name: string, after: integer): string
        if at_home:find("^[%(%[]", after) ~= nil then return "[`" .. name .. "`]" end
        local at = to[name]
        return if at ~= nil then "[`" .. name .. "`](/" .. at .. ")" else "`" .. name .. "`" end
      end))
    end
  end
  return table.concat(out, "\n")
end

--- The program of an example: what its function holds, after the requires above it.
local function program(source: string): string
  local out: mut {string} = {}
  local inside = false
  local at = 1
  -- Where the string or comment that holds the start of a line ends: it is what the program reads, so it stays as it is.
  local spans, next_span, held_to = Highlight.spans(source, "teal"), 1, 0
  for line in String.lines(source) do
    while next_span <= #spans and spans[next_span]!.offset < at do
      held_to = spans[next_span]!.offset + spans[next_span]!.length
      next_span = next_span + 1
    end
    local held = held_to > at
    at = at + #line + 1
    if held then
      out[#out + 1] = line
    elseif line:find("^function Example%.") ~= nil then
      inside = true
    elseif inside and line == "end" then
      inside = false
    else
      out[#out + 1] = if inside then (line:gsub("^  ", "")) else line end
    end
  end
  return String.trim(table.concat(out, "\n"))
end

--- What a book is made of, while it is made.
local record Making
  db: Sqlite.Handle
  pages: mut {string: Pages.Page}
  names: mut {string: string}
  programs: mut {string: string}
  --- Where the names that the texts of a module link to are, by module.
  links: mut {string: mut {string: string}}
end

--- Gives `name` to `address`, unless another has it.
local function called(making: Making, name: string, address: string)
  if making.names[name] == nil then making.names[name] = address end
end

--- Whether a declaration of `kind` holds others, which are listed under it.
local function holds(kind: string): boolean
  return kind == "record" or kind == "interface" or kind == "enum"
end

--- The name of what holds `row`, or none for a row that stands alone. The value of an enum may have a dot in it.
local function parent_of(row: Row): string?
  if row.kind == "value" then
    local value = row.signature:match('^"(.*)"$')
    if value ~= nil and row.name:sub(-#value - 1) == "." .. value then
      return row.name:sub(1, -#value - 2)
    end
  end
  return row.name:match("^(.*)%.[^.]*$")
end

--- The rows of the module `module` that a caller of it can name, each name once: the one that has a text.
local function rows_of(db: Sqlite.Handle, module: string): ({Row}) | (nil, Failure)
  local found, why = db:rows("SELECT symbol, source_symbol, kind, signature, text, file FROM docs WHERE module = ?1 AND (exported = 1 OR symbol = '') ORDER BY id",
    { { text = module } })
  if found == nil then return nil, why end
  local out: mut {Row} = {}
  local at: mut {string: integer} = {}
  for _, row in ipairs(found) do
    local one: Row = { symbol = row:text(1), name = row:text(2), kind = row:text(3), signature = (row:text(4):gsub("^local ", "")), text = row:text(5), file = row:text(6) }
    -- The values of an enum may share a name: each is its own signature.
    local key = if one.kind == "value" then one.name .. " " .. one.signature else one.name end
    local before = at[key]
    if before == nil then
      out[#out + 1] = one
      at[key] = #out
    elseif out[before]!.text == "" and one.text ~= "" then
      out[before] = one
    end
  end
  return out
end

--- The examples of `module`, as sections by the name each has.
local function examples_of(making: Making, module: string): (mut {string: string}, {string}) | (nil, Failure)
  local found, why = making.db:rows("SELECT name, text, source FROM examples WHERE module = ?1 ORDER BY id", { { text = module } })
  if found == nil then return nil, why end
  local out: mut {string: string} = {}
  local order: mut {string} = {}
  for _, row in ipairs(found) do
    local name = row:text(1)
    local source, whole = program(row:text(3)), module .. "." .. name
    out[name] = link_text.unlinked(row:text(2)) .. "\n\n" .. fenced(source, "teal")
    if HOST[whole] == nil then
      making.programs[whole] = source .. "\n"
      out[name] = out[name]! .. "\n\n[Try it](/try/" .. whole .. ")"
    end
    order[#order + 1] = name
  end
  return out, order
end

--- The page of the module `module`: its text, then its functions with their examples, then its types.
local function module_page(making: Making, module: string, rows: {Row}): (Pages.Page) | (nil, Failure)
  local to = making.links[module] or {}
  local examples, order = examples_of(making, module)
  if examples == nil then return nil, order end
  local text = ""
  local file = if rows[1] ~= nil then rows[1].file else "" end
  local under: mut {string: mut {Row}} = {}
  local own: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    if row.symbol == "" then
      text = row.text
    else
      local parent = parent_of(row) or ""
      local held: mut {Row} = under[parent] or {}
      held[#held + 1] = row
      under[parent] = held
      -- The record that a module returns stands for the module.
      if parent == "" and row.name:lower() == module:match("([%w_]+)$")!:gsub("_", "") then
        own[row.name] = true
      end
    end
  end
  local calls: mut {string} = {}
  local types: mut {string} = {}
  for _, row in ipairs(rows) do
    local parent = parent_of(row) or ""
    if row.symbol ~= "" and holds(row.kind) then
      local lines: mut {string} = {}
      for _, member in ipairs(under[row.name] or {}) do
        -- A call has a section of its own, and so has a type.
        if not holds(member.kind) and member.kind ~= "function" then
          local said = String.trim(linked(member.text, to, file)):gsub("\n", "\n  ")
          lines[#lines + 1] = "- `" .. member.signature:gsub("%s+", " ") .. "`" .. (if said ~= "" then ": " .. said else "" end)
        end
      end
      if not (own[row.name] == true) or #lines > 0 or row.text ~= "" then
        types[#types + 1] = "## `" .. row.name .. "`\n\n" .. fenced(row.signature, "teal") .. "\n\n" .. linked(row.text, to, file) .. "\n\n" .. table.concat(lines, "\n")
      end
    elseif row.symbol ~= "" and (row.kind == "function" or parent == "") then
      local last = row.name:match("[^.]*$") or ""
      local example = examples[last]
      examples[last] = nil
      calls[#calls + 1] = "## `" .. row.name .. "`\n\n" .. fenced(row.signature, "teal") .. "\n\n" .. linked(row.text, to, file) ..
        (if example ~= nil then "\n\n" .. example else "" end)
    end
  end
  local parts: mut {string} = { "# " .. module, linked(text, to, file) }
  for _, list in ipairs({ calls, types }) do
    for _, part in ipairs(list) do
      parts[#parts + 1] = part
    end
  end
  for _, name in ipairs(order) do
    local left = examples[name]
    if left ~= nil then
      parts[#parts + 1] = "## Example: " .. name:gsub("_", " ") .. "\n\n" .. left
    end
  end
  return { title = module, about = sentence(text), markdown = table.concat(parts, "\n\n") .. "\n" }
end

--- The links of the texts to the names that have a page, for each module that has some.
local function read_links(making: Making, homes: {string: {string: string}}): (true) | (nil, Failure)
  local found, why = making.db:rows("SELECT DISTINCT from_module, module, symbol, text FROM links WHERE kind = 'symbol'")
  if found == nil then return nil, why end
  for _, row in ipairs(found) do
    local module, name = row:text(2), row:text(4):match("^`(.*)`$")
    local home = homes[module]
    if home ~= nil and name ~= nil then
      local from = making.links[row:text(1)] or {}
      making.links[row:text(1)] = from
      local whole = home[row:text(3)]
      from[name] = "docs/" .. module .. (if whole ~= nil and whole ~= "" then "#" .. whole else "" end)
    end
  end
  return true
end

--- A page that lists others: each section a title and its lines.
local function list_page(title: string, about: string, sections: {{string}}): Pages.Page
  local parts: mut {string} = { "# " .. title, about }
  for _, section in ipairs(sections) do
    if #section > 1 then
      if section[1] ~= "" then parts[#parts + 1] = "## " .. section[1]! end
      parts[#parts + 1] = table.concat(section, "\n", 2)
    end
  end
  return { title = title, about = about, markdown = table.concat(parts, "\n\n") .. "\n" }
end

--- The modules, and the list of them.
local function add_modules(making: Making, modules: {string}, rows: {string: {Row}}): (true) | (nil, Failure)
  local lines: mut {string} = { "" }
  for _, module in ipairs(modules) do
    local address = "docs/" .. module
    local page, why = module_page(making, module, rows[module]!)
    if page == nil then return nil, why end
    making.pages[address] = page
    lines[#lines + 1] = "- [`" .. module .. "`](/" .. address .. ")" .. (if page.about ~= "" then ": " .. page.about else "" end)
    called(making, module, address)
    called(making, module:gsub("^cosmic%.", ""), address)
  end
  -- What has a section of its own takes its name before a field does.
  for _, fields in ipairs({ false, true }) do
    for _, module in ipairs(modules) do
      local address = "docs/" .. module
      local text = making.pages[address]!.markdown
      local function told(name: string): boolean
        return text:find("\n## `" .. name .. "`\n", 1, true) ~= nil
      end
      for _, row in ipairs(rows[module]!) do
        local whole = holds(row.kind) or row.kind == "function"
        if row.symbol ~= "" and row.kind ~= "value" and whole ~= fields then
          -- A field stands in the section of what holds it, but another name of a type in that type's. A record that stands
          -- for its module has no section where there is nothing to say of it.
          local alias = row.signature:match("^type [%w_]+ = ([%w_]+)$")
          local home = if whole then row.name elseif alias ~= nil and told(alias) then alias else parent_of(row) or row.name end
          called(making, row.name, address .. (if told(home) then "#" .. home else "" end))
        end
      end
    end
  end
  making.pages["docs"] = list_page("Library", "The modules that every cosmic program can use. In a terminal, `cosmic docs` says the same.", { lines })
  return true
end

--- The codes of the checker, and the list of them by what finds each.
local function add_errors(making: Making): (true) | (nil, Failure)
  local found, why = making.db:rows("SELECT symbol, text FROM catalog WHERE kind = 'code' ORDER BY symbol")
  if found == nil then return nil, why end
  local by: mut {string: mut {string}} = {}
  for _, row in ipairs(found) do
    local code = row:text(1)
    local title, rule, reason, fix = row:text(2):match("^([^\n]*)\nrule: ([^\n]*)\nwhy: ([^\n]*)\nfix: ([^\n]*)$")
    if title == nil or rule == nil or reason == nil or fix == nil then
      return nil, Failure.new(code .. ": the catalog's row of it is not whole")
    end
    local function said(text: string): string return capital(linked(text, making.names, "")) end
    local stage = STAGES[title:match("^%l+") or ""] or "cosmic"
    local address = "errors/" .. code
    making.pages[address] = {
      title = code, about = capital(link_text.unlinked(rule)) .. ".",
      markdown = "# " .. said(rule) .. "\n\n`" .. code .. "`, " .. (if stage == "warnings" then "a warning" else "an error of " .. stage end) ..
        ".\n\n" .. said(reason) .. ".\n\n## How to mend it\n\n" .. said(fix) .. ".\n\n## In a terminal\n\n" .. fenced("cosmic docs " .. code, "sh") .. "\n",
    }
    called(making, code, address)
    local list: mut {string} = by[stage] or { capital((stage:gsub("^the ", ""))) }
    by[stage] = list
    local line = "- [`" .. code .. "`](/" .. address .. "): " .. link_text.unlinked(rule)
    list[#list + 1] = line
  end
  local sections: mut {{string}} = {}
  for _, stage in ipairs({ "types", "declarations", "scopes", "the syntax", "the lexer", "the code generator", "the build", "warnings" }) do
    sections[#sections + 1] = by[stage] or {}
  end
  making.pages["errors"] = list_page("Errors", "What each error of cosmic means, and how to mend it. An error names its code at the end of its first line.", sections)
  return true
end

--- The guides, and the list of them.
local function add_guides(making: Making): (true) | (nil, Failure)
  local found, why = making.db:rows("SELECT module, text, file FROM docs WHERE module GLOB 'doc.guides.*' AND module NOT GLOB 'doc.guides.internal.*' AND symbol = '' ORDER BY module")
  if found == nil then return nil, why end
  local lines: mut {string} = { "" }
  for _, row in ipairs(found) do
    local module, text = row:text(1), row:text(2)
    local name = module:sub(#"doc.guides." + 1)
    -- A skill is a file for an agent, which begins with lines for it.
    local body = text:gsub("^%-%-%-\n.-\n%-%-%-\n", "")
    local after = body:gsub("^%s*#[^\n]*\n", "")
    local about = sentence(after)
    local title = capital((name:gsub("-", " "):gsub("%l+", WRITTEN)))
    local shown = linked(body, making.links[module] or {}, row:text(3))
    making.pages["guides/" .. name] = { title = title, about = about, markdown = (if shown:find("^%s*# ") ~= nil then "" else "# " .. title .. "\n\n" end) .. shown .. "\n" }
    lines[#lines + 1] = "- [" .. title .. "](/guides/" .. name .. ")" .. brief(after)
    called(making, name, "guides/" .. name)
  end
  making.pages["guides"] = list_page("Guides", "How to do one thing with cosmic, from its start to its end.", { lines })
  return true
end

--- The verbs, and the list of them in the order of `cosmic help`.
local function add_verbs(making: Making): (true) | (nil, Failure)
  local sections: mut {{string}} = {}
  for _, group in ipairs(Cli.groups) do
    local lines: mut {string} = { capital(group[1]!) }
    for slot, verb in ipairs(group) do
      local command = Cli.verbs[verb]
      if slot > 1 and command ~= nil then
        local module = "cmd.cosmic.help." .. verb
        local rows, why = rows_of(making.db, module)
        if rows == nil then return nil, why end
        local text = ""
        for _, row in ipairs(rows) do
          if row.symbol == "" then text = row.text end
        end
        local title = "cosmic " .. verb
        making.pages["help/" .. verb] = { title = title, about = capital(command.about or title) .. ".",
          markdown = "# " .. title .. "\n\n" .. fenced(Flags.help(command, title, WIDTH), "text") .. "\n\n" .. linked(text, making.links[module] or {}, "") .. "\n" }
        lines[#lines + 1] = "- [`" .. title .. "`](/help/" .. verb .. "): " .. (command.about or "")
        called(making, title, "help/" .. verb)
        called(making, verb, "help/" .. verb)
      end
    end
    sections[#sections + 1] = lines
  end
  making.pages["help"] = list_page("Commands", "What `cosmic` does in a terminal. `cosmic help` lists the same.", sections)
  return true
end

--- Every page of the cosmic whose own database is `db`, or nil and why it cannot be read.
function Pages.read(db: Sqlite.Handle): (Pages.Book) | (nil, Failure)
  local making: Making = { db = db, pages = {}, names = {}, programs = {}, links = {} }
  local public, why = db:rows("SELECT path FROM public_modules WHERE path GLOB 'cosmic.*' ORDER BY path")
  if public == nil then return nil, why end
  local modules: mut {string} = {}
  local rows: mut {string: {Row}} = {}
  local homes: mut {string: {string: string}} = {}
  for _, row in ipairs(public) do
    local module = row:text(1)
    local read, unread = rows_of(db, module)
    if read == nil then return nil, unread end
    if #read > 0 then
      modules[#modules + 1] = module
      rows[module] = read
      local home: mut {string: string} = {}
      for _, one in ipairs(read) do
        -- A field stands in the section of what holds it.
        local parent = parent_of(one)
        home[one.symbol] = if holds(one.kind) or one.kind == "function" or parent == nil then one.name else parent end
      end
      homes[module] = home
    end
  end
  local ok, trouble = read_links(making, homes)
  if ok == nil then return nil, trouble end
  -- The first that takes a name keeps it, as the first is what `cosmic docs` shows of it.
  local made, unmade = add_modules(making, modules, rows)
  if made == nil then return nil, unmade end
  for _, add in ipairs({ add_errors, add_guides, add_verbs }) do
    local added, missing = add(making)
    if added == nil then return nil, missing end
  end
  local stamp = Store.stamp()
  return { pages = making.pages, names = making.names, programs = making.programs, version = if stamp ~= nil then "cosmic " .. stamp.version else "cosmic, built from its source" end }
end

--- The characters of `html`, as a browser reads them from what [`Html.escape`] made.
local function plain(html: string): string
  return (html:gsub("<[^>]*>", ""):gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"'):gsub("&#39;", "'"):gsub("&amp;", "&"))
end

--- `code` with the parts that [`Highlight.spans`] tells apart in classes, which style.css colors.
local function colored(code: string, language: Highlight.Language): string
  local out: mut {string} = {}
  local done = 1
  for _, span in ipairs(Highlight.spans(code, language)) do
    out[#out + 1] = Html.raw(Html.escape(code:sub(done, span.offset - 1)))
    done = span.offset + span.length
    out[#out + 1] = '<span class="h-' .. span.kind .. '">' .. Html.raw(Html.escape(code:sub(span.offset, done - 1))) .. "</span>"
  end
  out[#out + 1] = Html.raw(Html.escape(code:sub(done)))
  return table.concat(out)
end

--- What a page's Markdown is as HTML, with an id for each heading and the colors of its code.
local function body(markdown: string): string
  local html = Html.raw(Markdown.html(markdown))
  local used: mut {string: boolean} = {}
  html = html:gsub("<(h[1-6])>(.-)</h[1-6]>", function(tag: string, inner: string): string
    -- A symbol's heading has the symbol as its id, and any other what GitHub gives it.
    local symbol = inner:match("^<code>(.*)</code>$")
    local id = if symbol ~= nil then plain(symbol) else link_resolve.slug(plain(inner)) end
    local free, count = id, 0
    while used[free] == true do
      count = count + 1
      free = id .. "-" .. tostring(count)
    end
    used[free] = true
    return "<" .. tag .. ' id="' .. Html.raw(Html.escape(free)) .. '">' .. inner .. "</" .. tag .. ">"
  end)
  return (html:gsub('<pre><code( ?[^>]*)>(.-)</code></pre>', function(class: string, inner: string): string
    local language: Highlight.Language? = "teal"
    if class ~= "" then language = Highlight.language(class:match('language%-([^"]*)') or "") end
    if language == nil then return "<pre><code>" .. inner .. "</code></pre>" end
    return "<pre><code>" .. colored(plain(inner), language) .. "</code></pre>"
  end))
end

--- The page at `address` of `book` as a whole document.
local function document(book: Pages.Book, address: string, page: Pages.Page): string
  local function safe(text: string): string return Html.raw(Html.escape(text)) end
  local about = page.about:gsub("`", "")
  local kind = address:match("^%w+") or ""
  local tops: mut {string} = {}
  for _, one in ipairs(KINDS) do
    tops[#tops + 1] = '<a href="/' .. one[1]! .. '"' .. (if one[1] == kind then ' aria-current="true"' else "" end) .. ">" .. one[2]! .. "</a>"
  end
  return [[<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="referrer" content="no-referrer">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'self'; style-src 'self'; font-src 'self'; img-src 'self' data:; connect-src 'self'; form-action 'none'; base-uri 'none'">
<title>]] .. safe(page.title) .. [[ - cosmic</title>
<meta name="description" content="]] .. safe(about) .. [[">
<meta property="og:site_name" content="cosmic">
<meta property="og:title" content="]] .. safe(page.title) .. [[">
<meta property="og:description" content="]] .. safe(about) .. [[">
<meta name="theme-color" content="#0a0a0a">
<link rel="icon" href="/icon-192.png">
<link rel="alternate" type="text/markdown" href="/]] .. safe(address) .. [[.md">
<link rel="stylesheet" href="/style.css">
<link rel="stylesheet" href="/pages.css">
<header><a class="home" href="/">cosmic</a><nav>]] .. table.concat(tops) .. [[</nav><input id="search" type="search" placeholder="Search" aria-label="Search all names" autocomplete="off" spellcheck="false" hidden><a class="open" href="/">Open desktop</a>
<ul id="found" hidden></ul></header>
<main class="page">
]] .. body(page.markdown) .. [[</main>
<footer>]] .. safe(capital(book.version)) .. [[. <a href="/]] .. safe(address) .. [[.md">This page as Markdown</a></footer>
<script type="module" src="/pages.js"></script>
</html>
]]
end

--- The file of the site at `path`, without its first `/`: a page, its Markdown, or the names. Nil where `book` has none there.
function Pages.file(book: Pages.Book, path: string): Pages.File?
  if path == "names.json" then
    return { type = "application/json", data = assert(Json.encode(book.names)) }
  end
  local example = book.programs[path:match("^try/(.*)%.txt$") or ""]
  if example ~= nil then return { type = "text/plain; charset=utf-8", data = example } end
  local page = book.pages[path]
  if page ~= nil then
    return { type = "text/html; charset=utf-8", data = document(book, path, page) }
  end
  local source = book.pages[path:match("^(.*)%.md$") or ""]
  if source ~= nil then return { type = "text/markdown; charset=utf-8", data = source.markdown } end
  return nil
end

--- Whether `path`, without its first `/`, is of the pages: the list of a kind, a page of one, or the names.
function Pages.holds(path: string): boolean
  if path == "names.json" or path:find("^try/.*%.txt$") ~= nil then return true end
  local kind = path:match("^(%w+)/") or path:gsub("%.md$", "")
  for _, one in ipairs(KINDS) do
    if one[1] == kind then return true end
  end
  return false
end

--- The file at `path` of `book`, as [`Pages.file`] gives it. A page that `book` has not is the list of its kind, whose
--- script looks for the name; nil and why for any other path.
function Pages.found(book: Pages.Book, path: string): (Pages.File) | (nil, Failure)
  local file = Pages.file(book, path)
  if file ~= nil then return file end
  local list = Pages.file(book, path:match("^(%w+)/") or "")
  if list == nil then return nil, Failure.new(path .. ": there is no such page") end
  return { type = list.type, data = list.data, lost = true }
end

--- Writes the pages of this cosmic in the folder `folder`, where the rules of cmd/cosmic/static/desktop/_redirects look for them: `docs/cosmic.csv.html`
--- and `text/docs/cosmic.csv.md` for the address docs/cosmic.csv, and in each folder `404.html`, the list of its kind, for the names that have no
--- page. How many pages there are, or nil and why not.
--- @entry desktop/programs.sh
function Pages.write(folder: string): (integer) | (nil, Failure)
  local databases = Store.databases()
  local book, why = Pages.read(Array.at(databases, #databases))
  if book == nil then return nil, why end
  local count = 0
  local function put(path: string, from: string): (true) | (nil, Failure)
    local file = assert(Pages.file(book, from))
    return Fs.write(folder .. "/" .. path, file.data)
  end
  for _, one in ipairs(KINDS) do
    for _, at in ipairs({ one[1]!, "text/" .. one[1]! }) do
      local made, unmade = Fs.mkdirs(folder .. "/" .. at)
      if made == nil then return nil, unmade end
      local wrote, unwritten = put(at .. "/404.html", one[1]!)
      if wrote == nil then return nil, unwritten end
    end
  end
  for address in pairs(book.pages) do
    for from, path in pairs({ [address] = address .. ".html", [address .. ".md"] = (if address:find("/", 1, true) ~= nil then "text/" else "" end) .. address .. ".md" }) do
      local wrote, unwritten = put(path, from)
      if wrote == nil then return nil, unwritten end
    end
    count = count + 1
  end
  local tries, untried = Fs.mkdirs(folder .. "/text/try")
  if tries == nil then return nil, untried end
  for name in pairs(book.programs) do
    local wrote, unwritten = put("text/try/" .. name .. ".txt", "try/" .. name .. ".txt")
    if wrote == nil then return nil, unwritten end
  end
  local wrote, unwritten = put("names.json", "names.json")
  if wrote == nil then return nil, unwritten end
  return count
end

return Pages
