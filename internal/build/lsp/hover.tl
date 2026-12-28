--- Hover support for `cosmic lsp` ([`internal.build.lsp.session`]). Shows docs for the symbol under the cursor from
--- the binary's own docs and the project's last build, as `cosmic docs` finds them. If the first part of a name is a
--- local bound to `require`, lookup resolves it in that module: with `local Fs = require("cosmic.fs")`, [`Fs.read`]
--- resolves to [`cosmic.fs.read`].
---
--- The project's build comes from the stage ([`source.View`]'s `where`), so hover does not inspect the project's own
--- paths. A build writes a new projection, `cosmic.db`, and renames it into place ([`internal.build.writer`]), so an
--- open handle on the old file would keep reading it forever. On each docs read, the device and inode at the
--- projection path are compared with those of the opened file; if they differ, the docs are reopened.

local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local build_paths = require("internal.build.paths")
local docs = require("internal.build.docs")
local Doc = require("cosmic.doc")
local link_text = require("internal.cosmic.link_text")
local lines = require("internal.build.lsp.lines")
local protocol = require("internal.build.lsp.protocol")
local source = require("internal.build.lsp.source")

local record hover
  --- The docs state for one session.
  record Docs
    root: string
    --- The databases to read docs from; defaults to [`Store.databases()`].
    store: {Sqlite.Handle}?
    --- Called with each error message, without a trailing newline.
    err: function(line: string)
    --- The tree's view of the working database, whose stage found what the root is.
    tree: source.View
    --- The docs databases once opened, and the device and inode of the projection among them ("" if there is none).
    mut sources: docs.Sources?
    mut projection: string
    mut view: Doc.View?
    --- The error message from reading the docs, if a read attempt failed.
    mut view_trouble: string?
  end
end

local type Docs = hover.Docs

--- Returns the docs state for `tree` at `root`, reading from `store` when given.
function hover.new(root: string, tree: source.View, store: {Sqlite.Handle}?,
                   err: function(line: string)): Docs
  return { root = root, store = store, err = err, tree = tree, sources = nil, projection = "",
    view = nil, view_trouble = nil }
end

--- Returns the device and inode of the build projection found by the stage, plus those of the rows kept beside it if
--- present, or "" if there is no projection.
local function projection_of(d: Docs): string
  local where = d.tree.where
  if where == nil then return "" end
  local directory = where.directory
  if directory == nil then return "" end
  local layout = build_paths.under(directory)
  local st, _ = Fs.stat(layout.projection)
  if st == nil then return "" end
  local left, _ = Fs.stat(layout.left)
  return tostring(st.dev) .. ":" .. tostring(st.ino) ..
    (if left == nil then "" else ":" .. tostring(left.dev) .. ":" .. tostring(left.ino) end)
end

--- Closes the opened docs databases and clears the cached view.
local function closed(d: Docs)
  local sources = d.sources
  if sources ~= nil then
    for _, db in ipairs(sources.opened) do
      local _, _ = db:close()
    end
  end
  d.sources, d.view, d.view_trouble = nil, nil, nil
end

--- Returns the docs databases. Reopens them if a projection path now refers to a different file because a build
--- rewrote it.
function hover.sources(d: Docs): docs.Sources
  local sources = d.sources
  local projection = projection_of(d)
  if sources ~= nil and projection ~= d.projection then
    closed(d)
    sources = nil
  end
  if sources == nil then
    local where = d.tree.where
    local known: docs.Known? = nil
    if where ~= nil then known = { directory = where.directory, own_tree = where.standing.own } end
    sources = docs.databases(d.store or Store.databases(), d.root, known)
    d.sources, d.projection = sources, projection
  end
  return sources
end

--- Returns SQLite's `data_version` for `handle` (a handle from [`hover.sources`]), or "" if it cannot be read.
--- `data_version` changes when another connection commits to the file (such as a build writing it in place) and stays
--- unchanged otherwise. Writes through `handle` itself do not change it, and docs never write through their handles.
--- Reading it only checks the file header, so a key can include it on every check.
function hover.version(handle: Sqlite.Handle): string
  local row, _ = handle:one("PRAGMA data_version")
  if row == nil then return "" end
  return tostring(row:integer(1))
end

--- Returns the docs view loaded once from the databases that [`hover.sources`] returns, or nil if they cannot be read
--- (reporting the error once).
function hover.view(d: Docs): Doc.View?
  local sources = hover.sources(d)
  if d.view ~= nil or d.view_trouble ~= nil then return d.view end
  local view, trouble = docs.view(sources.handles, sources.public)
  d.view = view
  d.view_trouble = trouble
  if view == nil then d.err("cosmic: lsp: no docs: " .. trouble) end
  return view
end

--- Returns the dotted name under byte `x` of `line`, up to the end of the word the cursor is in: for example,
--- [`Fs.read`] when the cursor is anywhere in its `read`.
local function name_at(line: string, x: integer): string?
  local first = x
  while first > 1 do
    if line:sub(first - 1, first - 1):match("[%w_%.]") == nil then break end
    first = first - 1
  end
  local last = x
  while last <= #line do
    if line:sub(last, last):match("[%w_]") == nil then break end
    last = last + 1
  end
  local name = line:sub(first, last - 1):gsub("^%.+", "")
  if name:match("^[%a_]") == nil then return nil end
  return name
end

--- Returns `name` with its leading identifier replaced by the module bound to it by a `require` in `text` (for
--- example, [`Fs.read`] becomes [`cosmic.fs.read`]). Returns nil if no `require` binds it.
local function resolved(text: string, name: string): string?
  local head, rest = name:match("^([%a_][%w_]*)(.*)$")
  if head == nil or rest == nil then return nil end
  for alias, module in text:gmatch("local%s+([%a_][%w_]*)%s*=%s*require%s*%(?%s*[\"']([%w_%.]+)[\"']") do
    if alias == head then return module .. rest end
  end
  return nil
end

--- Returns the hover for `text` at `where` (with the character offset in `encoding` units), or nil if nothing is
--- documented there.
function hover.at(d: Docs, text: string, where: protocol.Position, encoding: string): protocol.Hover?
  local line = lines.lines_of(text).texts[where.line + 1] or ""
  local name = name_at(line, lines.byte_of(line, where.character, encoding))
  if name == nil then return nil end
  local view = hover.view(d)
  if view == nil then return nil end
  local queries: mut {string} = {}
  local through = resolved(text, name)
  if through ~= nil then queries[#queries + 1] = through end
  queries[#queries + 1] = name
  for _, query in ipairs(queries) do
    local found, _ = Doc.exact(view, query)
    local entry: Doc.Entry? = nil
    -- A worked example ([`Search.named`]) is not a declaration of the name.
    if found ~= nil and found[1] ~= nil and assert(found[1]).kind ~= "example" then
      entry = found[1]
    end
    if entry ~= nil then
      local title = entry.module
      if entry.symbol ~= "" then title = title .. "." .. entry.symbol end
      local parts: mut {string} = { "**" .. title .. "**" }
      if entry.signature ~= "" then
        parts[#parts + 1] = "```teal\n" .. entry.signature .. "\n```"
      end
      if entry.text ~= "" then parts[#parts + 1] = link_text.untagged(entry.text) end
      return { contents = { kind = "markdown", value = table.concat(parts, "\n\n") } }
    end
  end
  return nil
end

--- Closes the opened docs databases. They are reopened on the next read.
function hover.close(d: Docs)
  closed(d)
end

return hover
