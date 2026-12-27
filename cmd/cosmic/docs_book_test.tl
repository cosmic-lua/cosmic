--- What cosmic says of itself ([`cmd.cosmic.docs_book`]), as the cosmic that runs this reads it from its own database.

local Array = require("cosmic.array")
local DocsBook = require("cmd.cosmic.docs_book")
local Highlight = require("cosmic.highlight")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local Test = require("cosmic.test")
local link_resolve = require("internal.build.link_resolve")

-- The database of the tool, which the grant asks for.
Test.policy{ grants = { { path = "o/cosmic.db", letters = "r" } } }

local function book_of(): DocsBook.Book
  local databases = Store.databases()
  return assert(DocsBook.read(Array.at(databases, #databases)))
end

--- Every link of a page, and every name, leads to a page, and to a heading that is on it: a symbol's, or another by the id that GitHub gives it.
local function test_every_link_leads_somewhere()
  local book = book_of()
  local ids: mut {string: {string: boolean}} = {}
  for address, page in pairs(book.pages) do
    local found: mut {string: boolean} = {}
    for line in String.lines(page.markdown) do
      local heading = line:match("^#+ (.*)$")
      if heading ~= nil then
        found[heading:match("^`([^`]*)`$") or link_resolve.slug((heading:gsub("`", "")))] = true
      end
    end
    ids[address] = found
  end
  local wrong: mut {string} = {}
  local function leads(from: string, target: string)
    local example = target:match("^try/(.*)$")
    local address, id = target:match("^([^#]*)#?(.*)$")
    local there = ids[address or ""]
    local ok = if example ~= nil then book.programs[example] ~= nil else there ~= nil and (id == "" or there[id or ""] == true) end
    if not ok then wrong[#wrong + 1] = from .. " -> " .. target end
  end
  for address, page in pairs(book.pages) do
    -- What is quoted, as an agent's own words are, links nowhere here, nor does code.
    local prose = page.markdown:gsub("\n>[^\n]*", ""):gsub("\n```.-\n```", ""):gsub("`[^`\n]*`", "``")
    for target in prose:gmatch("%]%(/([^%s)]*)%)") do
      leads(address, target)
    end
  end
  for name, address in pairs(book.names) do
    leads(name, address)
  end
  table.sort(wrong)
  assert(#wrong == 0, tostring(#wrong) .. " links lead nowhere:\n" .. table.concat(wrong, "\n", 1, math.min(#wrong, 40)))
end

local function test_a_name_leads_to_what_it_names()
  local book = book_of()
  assert(book.names["Flags.Spool"] == "docs/cosmic.flags#Spool", "another name of a type leads to the type")
  assert(book.names["Csv.Options.delimiter"] == "docs/cosmic.csv#Csv.Options")
  assert(book.names["Csv.decode"] == "docs/cosmic.csv#Csv.decode" and book.names["csv"] == "docs/cosmic.csv")
  assert(book.names["nil_not_allowed"] == "errors/nil_not_allowed" and book.names["cosmic test"] == "help/test")
end

--- The program of an example that runs in a browser is there, and a link beside it.
local function test_an_example_that_a_browser_runs_is_a_program()
  local book = book_of()
  assert(book.programs["cosmic.csv.decode"]!:find('^local Csv = require%("cosmic.csv"%)\n\nlocal records') ~= nil)
  assert(book.pages["docs/cosmic.csv"]!.markdown:find("[Try it](/try/cosmic.csv.decode)", 1, true) ~= nil)
  assert(book.programs["cosmic.signal.watch"] == nil)
  assert(book.pages["docs/cosmic.signal"]!.markdown:find("](/try/cosmic.signal.watch)", 1, true) == nil)
  assert(book.pages["docs/cosmic.archive"]!.markdown:find('- `"tar.gz"`', 1, true) ~= nil, "the value of an enum may have a dot in it")
end

--- A program of a page is what its example runs: each string and comment of more than one line is as it is there.
local function test_an_example_keeps_its_strings()
  local databases = Store.databases()
  local rows = assert(Array.at(databases, #databases):rows("SELECT module, name, source FROM examples"))
  local book, several = book_of(), 0
  for _, row in ipairs(rows) do
    local page = book.pages["docs/" .. row:text(1)]
    if page ~= nil then
      local source = row:text(3)
      for _, span in ipairs(Highlight.spans(source, "teal")) do
        local held = source:sub(span.offset, span.offset + span.length - 1)
        if held:find("\n", 1, true) ~= nil then
          several = several + 1
          assert(page.markdown:find(held, 1, true) ~= nil, row:text(1) .. " " .. row:text(2) .. " has not:\n" .. held)
        end
      end
    end
  end
  assert(several > 10, "some examples have such strings: " .. tostring(several))
end

--- What a list says of a page ends with a sentence, not with a dot in its code.
local function test_a_page_is_told_in_a_sentence()
  for address, page in pairs(book_of().pages) do
    local _, marks = page.about:gsub("`", "")
    assert(marks % 2 == 0, address .. ": " .. page.about)
  end
end
