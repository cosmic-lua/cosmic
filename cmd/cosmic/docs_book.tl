--- Builds cosmic's self-documentation as one value for a program that displays it, such as a website. Each public
--- module, checker code, guide, and verb is a Markdown page at an address (`docs/cosmic.csv`,
--- `errors/nil_not_allowed`, `guides/sql`, `help/test`), with a list page for each kind (`docs`). The pages hold what
--- `cosmic docs` and `cosmic help` show for the same name, read from the database that cosmic carries.
--- `cosmic docs --book` prints the result as JSON.

local Array = require("cosmic.array")
local Cli = require("cmd.cosmic.cli")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Highlight = require("cosmic.highlight")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local link_text = require("internal.cosmic.link_text")

local record DocsBook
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
    --- Maps each symbol, module, code, guide, or verb name to its page address.
    names: {string: string}
    --- Example programs that run in the desktop, keyed by module and name (for example, cosmic.csv.decode).
    programs: {string: string}
    --- The cosmic version, as text.
    version: string
  end
end

--- Names for compiler stages shown to the reader.
local STAGES <const>: {string: string} = {
  build = "the build", declaration = "declarations", generator = "the code generator", lexer = "the lexer",
  scope = "scopes", syntax = "the syntax", type = "types",
}

--- Base URL for cosmic source files.
local SOURCE <const> = "https://github.com/cosmic-lua/cosmic/blob/main/"

--- Column width for command help text, sized to fit whole on a desktop.
local WIDTH <const> = 92

--- Acronyms in guide names that stay uppercase.
local WRITTEN <const>: {string: string} = { api = "API", http = "HTTP", mcp = "MCP", sql = "SQL" }

--- Examples that need features a browser tab lacks, such as a FIFO, a signal, a UDP socket or a file from cosmic's
--- own tree. desktop/tests/try.cjs runs every other example in the browser.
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

--- Returns `text` with its first letter capitalized.
local function capital(text: string): string
  return (text:gsub("^%l", string.upper))
end

--- Returns `line` up to its first `mark` followed by a space, or nil. A `mark` inside backticks does not match.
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

--- Maximum length in bytes of a page's summary sentence before it is cut at a colon.
local LONG <const> = 160

--- Returns the first sentence of `text`, on one line.
local function sentence(text: string): string
  local first = link_text.unlinked(text):match("^%s*(.-)\n%s*\n") or link_text.unlinked(text)
  local line = String.trim((first:gsub("%s+", " ")))
  local said = up_to(line, ".") or line
  if #said > LONG then said = up_to(said, ":") or said end
  return (said:gsub(":$", "."))
end

--- Returns the first sentence of `text` formatted as a Markdown list description.
local function brief(text: string): string
  local said = sentence(text)
  return if said == "" then "" else ": " .. said end
end

--- Wraps `text` in a code fence long enough that nothing inside `text` closes it.
local function fenced(text: string, language: string): string
  local fence = "```"
  while text:find(fence, 1, true) ~= nil do fence = fence .. "`" end
  return fence .. language .. "\n" .. text:gsub("\n+$", "") .. "\n" .. fence
end

--- Rewrites links in `text`. Each link to a name (`` [`Fs.read`] ``) points to its address in `to`, or keeps the name
--- alone if it has none. A link to a file, resolved from the folder of `file`, points to its guide or to the source.
--- Code is left unchanged.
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

--- Returns an example's program: the body of its function, after the leading requires.
local function program(source: string): string
  local out: mut {string} = {}
  local inside = false
  local at = 1
  -- Track where a string or comment spanning the start of a line ends, so its contents stay unchanged.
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

--- State held while building a book.
local record Making
  db: Sqlite.Handle
  pages: mut {string: DocsBook.Page}
  names: mut {string: string}
  programs: mut {string: string}
  --- Link targets for each module's texts, keyed by module.
  links: mut {string: mut {string: string}}
end

--- Maps `name` to `address` if `name` is not already taken.
local function called(making: Making, name: string, address: string)
  if making.names[name] == nil then making.names[name] = address end
end

--- Returns true if a declaration of `kind` contains members listed under it.
local function holds(kind: string): boolean
  return kind == "record" or kind == "interface" or kind == "enum"
end

--- Returns the name of the parent holding `row`, or nil for a top-level row. An enum value may contain a dot.
local function parent_of(row: Row): string?
  if row.kind == "value" then
    local value = row.signature:match('^"(.*)"$')
    if value ~= nil and row.name:sub(-#value - 1) == "." .. value then
      return row.name:sub(1, -#value - 2)
    end
  end
  return row.name:match("^(.*)%.[^.]*$")
end

--- Returns the rows of `module` that a caller can name, keeping each name once and preferring the row with text.
local function rows_of(db: Sqlite.Handle, module: string): ({Row}) | (nil, Failure)
  local found, why = db:rows("SELECT symbol, source_symbol, kind, signature, text, file FROM docs WHERE module = ?1 AND (exported = 1 OR symbol = '') ORDER BY id",
    { { text = module } })
  if found == nil then return nil, why end
  local out: mut {Row} = {}
  local at: mut {string: integer} = {}
  for _, row in ipairs(found) do
    local one: Row = { symbol = row:text(1), name = row:text(2), kind = row:text(3), signature = (row:text(4):gsub("^local ", "")), text = row:text(5), file = row:text(6) }
    -- Enum values may share a name, so distinguish them by signature.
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

--- Returns the examples of `module` as sections keyed by name.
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

--- Builds the page for `module`: its text, then its functions with their examples, then its types.
local function module_page(making: Making, module: string, rows: {Row}): (DocsBook.Page) | (nil, Failure)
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
        -- Functions and types each have their own section.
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

--- Records each module's links to names that have a page.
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

--- Builds a page that lists other pages. Each section holds a title followed by its lines.
local function list_page(title: string, about: string, sections: {{string}}): DocsBook.Page
  local parts: mut {string} = { "# " .. title, about }
  for _, section in ipairs(sections) do
    if #section > 1 then
      if section[1] ~= "" then parts[#parts + 1] = "## " .. section[1]! end
      parts[#parts + 1] = table.concat(section, "\n", 2)
    end
  end
  return { title = title, about = about, markdown = table.concat(parts, "\n\n") .. "\n" }
end

--- Adds the module pages and the page that lists them.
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
  -- Entries with their own section claim their name before fields do.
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
          -- A field links to its parent's section, and a type alias links to that type's section. A record that
          -- stands for its module has no section when there is nothing to say about it.
          local alias = row.signature:match("^type [%w_]+ = ([%w_]+)$")
          local home = if whole then row.name elseif alias ~= nil and told(alias) then alias else parent_of(row) or row.name end
          called(making, row.name, address .. (if told(home) then "#" .. home else "" end))
        end
      end
    end
  end
  making.pages["docs"] = list_page("Library", "The modules that every cosmic program can use. In a terminal, `cosmic docs` lists the same.", { lines })
  return true
end

--- Adds the checker error pages and a list grouped by stage.
local function add_errors(making: Making): (true) | (nil, Failure)
  local found, why = making.db:rows("SELECT symbol, text FROM catalog WHERE kind = 'code' ORDER BY symbol")
  if found == nil then return nil, why end
  local by: mut {string: mut {string}} = {}
  for _, row in ipairs(found) do
    local code = row:text(1)
    local title, rule, reason, fix = row:text(2):match("^([^\n]*)\nrule: ([^\n]*)\nwhy: ([^\n]*)\nfix: ([^\n]*)$")
    if title == nil or rule == nil or reason == nil or fix == nil then
      return nil, Failure.new(code .. ": the catalog row is incomplete")
    end
    local function said(text: string): string return capital(linked(text, making.names, "")) end
    local stage = STAGES[title:match("^%l+") or ""] or "cosmic"
    local address = "errors/" .. code
    making.pages[address] = {
      title = code, about = capital(link_text.unlinked(rule)) .. ".",
      markdown = "# " .. said(rule) .. "\n\n`" .. code .. "`, an error of " .. stage ..
        ".\n\n" .. said(reason) .. ".\n\n## How to fix it\n\n" .. said(fix) .. ".\n\n## In a terminal\n\n" .. fenced("cosmic docs " .. code, "sh") .. "\n",
    }
    called(making, code, address)
    local list: mut {string} = by[stage] or { capital((stage:gsub("^the ", ""))) }
    by[stage] = list
    local line = "- [`" .. code .. "`](/" .. address .. "): " .. link_text.unlinked(rule)
    list[#list + 1] = line
  end
  local sections: mut {{string}} = {}
  for _, stage in ipairs({ "types", "declarations", "scopes", "the syntax", "the lexer", "the code generator", "the build" }) do
    sections[#sections + 1] = by[stage] or {}
  end
  making.pages["errors"] = list_page("Errors", "What each error of cosmic means, and how to fix it. An error names its code at the end of its first line.", sections)
  return true
end

--- Adds the guide pages and the page that lists them.
local function add_guides(making: Making): (true) | (nil, Failure)
  local found, why = making.db:rows("SELECT module, text, file FROM docs WHERE module GLOB 'doc.guides.*' AND module NOT GLOB 'doc.guides.internal.*' AND symbol = '' ORDER BY module")
  if found == nil then return nil, why end
  local lines: mut {string} = { "" }
  for _, row in ipairs(found) do
    local module, text = row:text(1), row:text(2)
    local name = module:sub(#"doc.guides." + 1)
    -- A skill file for an agent starts with a front-matter block; strip it.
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

--- Adds the verb pages and lists them in `cosmic help` order.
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

--- Returns the book of pages built from `db`, or nil and a failure.
function DocsBook.read(db: Sqlite.Handle): (DocsBook.Book) | (nil, Failure)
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
        -- A field belongs to its parent's section.
        local parent = parent_of(one)
        home[one.symbol] = if holds(one.kind) or one.kind == "function" or parent == nil then one.name else parent end
      end
      homes[module] = home
    end
  end
  local ok, trouble = read_links(making, homes)
  if ok == nil then return nil, trouble end
  -- The first entry to claim a name keeps it, matching what `cosmic docs` shows.
  local made, unmade = add_modules(making, modules, rows)
  if made == nil then return nil, unmade end
  for _, add in ipairs({ add_errors, add_guides, add_verbs }) do
    local added, missing = add(making)
    if added == nil then return nil, missing end
  end
  local name = require("cmd.cosmic.version").build_name()
  return { pages = making.pages, names = making.names, programs = making.programs, version = if name ~= nil then "cosmic " .. name else "cosmic, built from its source" end }
end

--- Calls [`DocsBook.read`] on the running binary's own database.
function DocsBook.own(): (DocsBook.Book) | (nil, Failure)
  local databases = Store.databases()
  -- The binary's own database is always the last of them.
  return DocsBook.read(Array.at(databases, #databases))
end

return DocsBook
