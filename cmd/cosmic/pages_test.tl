--- The pages to read ([`cmd.cosmic.pages`]), as the cosmic that runs this makes them of its own database.

local Array = require("cosmic.array")
local DocsBook = require("cmd.cosmic.docs_book")
local Highlight = require("cosmic.highlight")
local Pages = require("cmd.cosmic.pages")
local Store = require("cosmic.store")
local Test = require("cosmic.test")

-- The database of the tool, which the grant asks for.
Test.policy{ grants = { { path = "o/cosmic.db", letters = "r" } } }

local function book_of(): DocsBook.Book
  local databases = Store.databases()
  return assert(DocsBook.read(Array.at(databases, #databases)))
end

--- Every address on a page, and every name, leads to a page, and to a heading that is on it.
local function test_every_address_leads_somewhere()
  local book = book_of()
  local ids: mut {string: {string: boolean}} = {}
  local html: mut {string: string} = {}
  for address in pairs(book.pages) do
    local text = assert(Pages.file(book, address)).data
    local found: mut {string: boolean} = {}
    for id in text:gmatch('<h%d id="([^"]*)"') do
      assert(found[id] == nil, address .. ": two headings are " .. id)
      found[id] = true
    end
    html[address], ids[address] = text, found
  end
  local wrong: mut {string} = {}
  local function leads(from: string, target: string)
    local example = target:match("^try/(.*)$")
    if example ~= nil then
      if book.programs[example] == nil then wrong[#wrong + 1] = from .. " -> " .. target end
      return
    end
    local page, id = target:match("^([^#]*)#?(.*)$")
    local there = ids[page or ""]
    if there == nil or (id ~= "" and there[id or ""] == nil) then
      wrong[#wrong + 1] = from .. " -> " .. target
    end
  end
  for address, text in pairs(html) do
    for target in text:match("<main.*</main>")!:gmatch('href="([^"]*)"') do
      if target:sub(1, 1) == "#" then
        leads(address, address .. target)
      elseif target:find("^%a+:") == nil then
        leads(address, target:sub(2))
      end
    end
  end
  for name, address in pairs(book.names) do
    leads(name, address)
  end
  table.sort(wrong)
  assert(#wrong == 0, tostring(#wrong) .. " addresses lead nowhere:\n" .. table.concat(wrong, "\n", 1, math.min(#wrong, 40)))
end

local function test_a_module_a_code_a_guide_and_a_verb_have_a_page()
  local book = book_of()
  local function holds(path: string, parts: {string})
    local file = assert(Pages.file(book, path), path)
    for _, part in ipairs(parts) do
      assert(file.data:find(part, 1, true) ~= nil, path .. " has no " .. part .. ":\n" .. file.data:sub(1, 3000))
    end
  end
  holds("docs", { '<a href="/docs/cosmic.csv"', "<title>Library - cosmic</title>" })
  holds("docs/cosmic.csv", { '<h2 id="Csv.decode">', '<span class="h-keyword">function</span>', 'href="/docs/cosmic.csv#Csv.records"' })
  -- The example of a function stands with it, as a program of its own.
  local source = assert(Pages.file(book, "docs/cosmic.csv.md"))
  assert(source.type:find("text/markdown", 1, true) ~= nil and source.data:find("function Example", 1, true) == nil)
  assert(source.data:match("## `Csv%.decode`(.-)\n## ")!:find('```teal\nlocal Csv = require("cosmic.csv")\n\nlocal records', 1, true) ~= nil)
  holds("errors", { '<a href="/errors/nil_not_allowed"' })
  holds("errors/nil_not_allowed", { "an error of types", '<h2 id="how-to-mend-it">', "&lt;value&gt;" })
  holds("guides/sql", { "<h1", 'aria-current="true">Guides' })
  holds("help/test", { "usage: cosmic test", "--bail" })
  -- The value of an enum may have a dot in it.
  holds("docs/cosmic.archive.md", { '- `"tar.gz"`', '- `"zip"`' })
  assert(book.pages["errors/any_use"]!.markdown:find("[`cosmic.shape`](/docs/cosmic.shape)", 1, true) ~= nil)
  assert(book.names["Flags.Spool"] == "docs/cosmic.flags#Spool", "another name of a type leads to the type")
  assert(book.names["Csv.Options.delimiter"] == "docs/cosmic.csv#Csv.Options")
  assert(book.names["Csv.decode"] == "docs/cosmic.csv#Csv.decode" and book.names["csv"] == "docs/cosmic.csv")
  assert(book.names["nil_not_allowed"] == "errors/nil_not_allowed" and book.names["cosmic test"] == "help/test")
end

--- The program of an example has an address, and a link beside it that opens it, but for one that no browser runs.
local function test_an_example_can_be_tried()
  local book = book_of()
  local program = assert(Pages.found(book, "try/cosmic.csv.decode.txt"))
  assert(program.data:find('^local Csv = require%("cosmic.csv"%)\n\nlocal records') ~= nil, program.data)
  local text = book.pages["docs/cosmic.csv"]!.markdown
  assert(text:find("[Try it](/try/cosmic.csv.decode)", 1, true) ~= nil)
  assert(book.programs["cosmic.signal.watch"] == nil and Pages.found(book, "try/cosmic.signal.watch.txt") == nil)
  assert(book.pages["docs/cosmic.signal"]!.markdown:find("](/try/cosmic.signal.watch)", 1, true) == nil)
end

--- A name with no page is answered with the list of its kind, and any other path is not of the pages.
local function test_a_name_with_no_page()
  local book = book_of()
  local list = assert(Pages.found(book, "docs/Csv.decode"))
  assert(list.lost == true and list.data == assert(Pages.found(book, "docs")).data)
  assert(assert(Pages.found(book, "docs/cosmic.csv")).lost == nil)
  for _, path in ipairs({ "docs", "docs.md", "docs/x", "help/x", "names.json", "try/x.txt" }) do
    assert(Pages.holds(path), path)
  end
  for _, path in ipairs({ "", "docsx", "doc/x", "app.js", "guide.md", "your/docs", "try/x" }) do
    assert(not Pages.holds(path), path)
    assert(Pages.found(book, path) == nil, path)
  end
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
