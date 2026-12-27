--- The pages of a site that show what cosmic says of itself ([`cmd.cosmic.docs_book`]). `cosmic desktop` serves them
--- ([`cmd/cosmic/desktop_site.tl`]), and desktop/programs.sh writes them for the published site.
---
--- A page is text that is there at once: it needs no script and does not start the desktop. Each is made as Markdown, which
--- its address with `.md` after it gives as it is, for a program. A script, pages.js, only searches: it reads
--- `names.json`, which says where each name is, and it takes a name that has no page of its own (`docs/Csv.decode`) there.

local Array = require("cosmic.array")
local DocsBook = require("cmd.cosmic.docs_book")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Highlight = require("cosmic.highlight")
local Html = require("cosmic.html")
local Json = require("cosmic.json")
local Markdown = require("cosmic.markdown")
local Store = require("cosmic.store")
local link_resolve = require("internal.build.link_resolve")

local record Pages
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

--- `text` with its first letter large.
local function capital(text: string): string
  return (text:gsub("^%l", string.upper))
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
local function document(book: DocsBook.Book, address: string, page: DocsBook.Page): string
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
function Pages.file(book: DocsBook.Book, path: string): Pages.File?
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
function Pages.found(book: DocsBook.Book, path: string): (Pages.File) | (nil, Failure)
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
  local book, why = DocsBook.read(Array.at(databases, #databases))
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
