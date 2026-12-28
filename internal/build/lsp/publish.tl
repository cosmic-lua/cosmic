--- Publishes diagnostics for the open documents of a `cosmic lsp` session ([`internal.build.lsp.session`]). Opening
--- or changing a document publishes its diagnostics ([`internal.build.lsp.check`]), and any other open document whose
--- diagnostics may be affected is republished only if its diagnostics changed.
---
--- - A save, or a disk change reported by the editor, stages the tree again and rechecks every open document.
--- - If a check finds that a document requires different modules than before, every other open document is rechecked,
---   because an import cycle may now reach it ([`check.moved`]). Closing a document whose requires differed from the
---   staged file does the same.
--- - If an edit or close changes what a module provides to the modules that require it, each open document that
---   directly or transitively requires it ([`graph.dependents`]) is rechecked one at a time
---   ([`internal.build.lsp.dependents`]).

local check = require("internal.build.lsp.check")
local graph = require("internal.build.lsp.graph")
local protocol = require("internal.build.lsp.protocol")

local record publish
  --- One session's open documents by URI, its checker, and the encoding used for position characters.
  record Open
    checker: check.Checker
    documents: {string:check.Document}
    encoding: string
  end
end

local type Open = publish.Open

--- Returns the publication of `document`'s diagnostics.
local function one(o: Open, document: check.Document): string
  return protocol.publication(document.uri, check.diagnose(o.checker, document, o.encoding))
end

--- Returns the diagnostics publications for each document in `documents` whose diagnostics changed since its last
--- publication, in the order given.
local function changed(o: Open, documents: {check.Document}): {string}
  local out: mut {string} = {}
  for _, document in ipairs(documents) do
    local before = document.published
    local now = check.diagnose(o.checker, document, o.encoding)
    if before == nil or table.concat(now, ",") ~= table.concat(before, ",") then
      out[#out + 1] = protocol.publication(document.uri, now)
    end
  end
  return out
end

--- Returns every open document except `except`, sorted by URI.
local function others(o: Open, except: check.Document?): {check.Document}
  local uris: mut {string} = {}
  for uri, document in pairs(o.documents) do
    if document ~= except then uris[#uris + 1] = uri end
  end
  table.sort(uris)
  local out: mut {check.Document} = {}
  for _, uri in ipairs(uris) do
    local document = o.documents[uri]
    if document ~= nil then out[#out + 1] = document end
  end
  return out
end

--- Stages the tree again and returns the diagnostics publications for each open document whose diagnostics changed,
--- because a document may require a file saved or changed on disk.
function publish.restaged(o: Open): {string}
  check.stale(o.checker)
  local out = changed(o, others(o, nil))
  -- Every document was checked: what a check asked for ([`check.moved`]) is done.
  check.moved(o.checker)
  return out
end

--- Returns the diagnostics publication for `document`. If checking `document` finds that it requires different
--- modules than before, also returns the publications for every other open document whose diagnostics changed.
function publish.with(o: Open, document: check.Document): {string}
  local out: mut {string} = { one(o, document) }
  if not check.moved(o.checker) then return out end
  for _, publication in ipairs(changed(o, others(o, document))) do
    out[#out + 1] = publication
  end
  check.moved(o.checker)
  return out
end

--- Closes `document` (already removed from the open documents) and returns a publication clearing its diagnostics. If
--- `document` had different requires than the staged file, also returns the publications for every other open
--- document whose diagnostics changed. If only its text differed from the staged file, its dependents are rechecked
--- once, one at a time ([`internal.build.lsp.dependents`]).
function publish.closed(o: Open, document: check.Document): {string}
  check.closed(o.checker, document)
  local cleared: {string} = {}
  local out: mut {string} = { protocol.publication(document.uri, cleared) }
  if not check.moved(o.checker) then return out end
  for _, publication in ipairs(changed(o, others(o, nil))) do
    out[#out + 1] = publication
  end
  check.moved(o.checker)
  return out
end

--- Returns the URIs of open documents (excluding `name`) that directly or transitively require `name`'s module, in
--- order ([`graph.dependents`]). These are the documents whose diagnostics may change with what `name` provides.
function publish.dependents(o: Open, name: string): {string}
  local open = o.checker.open
  local opened: mut {string:{string}} = {}
  for file, other in pairs(open) do
    local requires = other.requires
    if requires ~= nil then opened[file] = requires end
  end
  local out: mut {string} = {}
  for _, file in ipairs(graph.dependents(o.checker.source, name, opened)) do
    local other = open[file]
    if other ~= nil and file ~= name then out[#out + 1] = other.uri end
  end
  return out
end

--- Rechecks one dependent (`document`) and returns its diagnostics publication if its diagnostics changed since the
--- last publication.
function publish.again(o: Open, document: check.Document): {string}
  return changed(o, { document })
end

return publish
