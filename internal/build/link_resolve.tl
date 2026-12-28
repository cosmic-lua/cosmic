--- Resolves what a link names ([`internal.build.links`]) using a [`Context`] that describes the project. Both
--- `cosmic fix` (to check links) and the build (to index links in [`internal.build.link_index`]) use this resolution.
--- Because resolution reads only through its context, each caller provides its own view: `fix` uses the disk
--- ([`on_disk`]) and the project's databases, while the build uses its staged files and the projection it is writing.
--- See [`internal.build.links`] for the order in which a target is resolved.

local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local Globals = require("internal.cosmic.globals")
local link_text = require("internal.cosmic.link_text")

local record link_resolve
  --- A symbol a context names: its module and its `symbol` as
  --- `docs` holds it (`""` for the module's own row).
  record Symbol
    module: string
    symbol: string
    --- The file that declares the symbol, from the root, or nil or `""` if the context does not say.
    file?: string
    --- The symbol's kind, as `docs` holds it (`"module"`, `"function"`), and its name as its file declares it
    --- (`source_symbol`), or nil if the context does not say.
    kind?: string
    source?: string
    --- True if the symbol is private to its module: a `local` declaration the module never hands out, or what is
    --- declared under one.
    private?: boolean
    --- For a member named through an alias or an inheriting record, the file that declares that alias or record
    --- (which owns the name). `file` is the file that declares the member.
    alias_file?: string
  end

  --- What link resolution reads beyond the file, so a test can supply its own context.
  record Context
    --- The project's root, absolute.
    root: string
    --- Returns "file" or "dir" for what is at the absolute `path`, or nil.
    mut kind: function(path: string): string?
    --- Returns the text of the file at the absolute `path`, or nil.
    read: function(path: string): string?
    --- Returns each symbol that `query` names (step 2). Returns nil and an error message if the databases cannot be
    --- read.
    symbols: function(query: string): {Symbol}?, string
    --- Returns the symbols of `module` named `member`.
    member: function(module: string, member: string): {Symbol}?, string
    --- Returns the absolute `path` with every symbolic link followed, or nil if it cannot be resolved.
    real: function(path: string): string?
    --- Returns the reason `symbols` cannot cover the project's own code (it has no database yet), or nil if it can.
    unbuilt: function(): string?
    --- Returns true if the build made for this resolution refused `module`, so what `symbols` holds for `module` is
    --- from an earlier build and says nothing about its current members. Called after `symbols` or `member` has
    --- returned. Nil if no build was made.
    mut refused?: function(module: string): boolean
    --- Returns true if the tree ignores the path `relative` to the root. `kind` returns nil for an ignored path; no
    --- fresh checkout has it.
    mut ignored?: function(relative: string): boolean
    --- Returns the directories, from the root, that the file `relative` to the root also runs alone from a copy of,
    --- so a link the file gains may name only a file under one of those directories. Returns nil if the file runs
    --- only in the tree.
    mut apart?: function(relative: string): {string}?
    --- Returns a clause (such as `"the build refused typed.tl"`) explaining why `symbols` and `member` hold data from
    --- an earlier build than the tree, so they know nothing about a module new since then. Returns nil if they match
    --- the tree. Called after either has returned.
    mut stale?: function(): string?
    --- Returns how `module` in the tree differs from the build that `symbols` and `member` come from: `"new"` if that
    --- build had no such module, `"changed"` if it read another file or different text for `module` (so `module` may
    --- declare names they lack), or nil if it read the same. The field is nil if the context cannot compare them.
    mut since?: function(module: string): string?
    --- Returns the files in the tree named `basename`, each from the root: what a path that names no file may have
    --- meant. The field is nil if the context cannot list them.
    mut named_files?: function(basename: string): {string}
    --- Returns a digest of what `symbols` and `member` read, so each returns the same result for a query while the
    --- digest is unchanged. Nil if the context cannot say. Called again for each query.
    mut symbols_said?: function(): string?
    --- True if the caller reads only what a link names, for links `cosmic check` checks: a Markdown file's anchor is
    --- taken as written, and no question is asked for a hint on why a link names nothing.
    mut checked?: boolean
  end

  --- Resolves links, remembering what it looked up.
  record Resolver
    context: Context
    kinds: mut {string: string}
    headings: mut {string: {string: boolean}}
    symbols: mut {string: {Symbol}}
    members: mut {string: {Symbol}}
    mut trouble?: string
    --- The root with its links followed, once asked.
    mut real_root?: string
    --- The number of links that named no symbol while `context.unbuilt` said the symbols were incomplete, and so were
    --- not reported.
    mut unchecked: integer
    --- If set, records each question asked of the context since, by its kind and what it asked
    --- ([`link_resolve.answer`]), whether a cache or the context answered it. This tracks what a file's links read
    --- beyond its text, so a verdict kept for them stands only while each answer does.
    mut heard?: mut {string: boolean}
  end

  --- What one target resolved to, by `kind`:
  ---
  --- - "url": a URL, which is not checked;
  --- - "standard": a value this program's globals hold (`name`);
  --- - "declared": a name the linking file declares (`name`, dotted);
  --- - "symbol": a symbol of `module` (`symbol` as `docs` holds it),
  ---   declared in `file` (`""` when the context does not say);
  --- - "file": a file or directory, `path` from the root;
  --- - "anchor": a heading of the file at `path`, or a line of one
  ---   (`anchor`, as written).
  record Target
    kind: string
    name: string
    module: string
    symbol: string
    path: string
    anchor: string
    file: string
  end
end

--- Returns a resolver over `context`.
function link_resolve.resolver(context: link_resolve.Context): link_resolve.Resolver
  return { context = context, kinds = {}, headings = {}, symbols = {}, members = {},
    unchecked = 0 }
end

--- Records that `resolver` was asked `ask` of the `kind` named by [`link_resolve.answer`], if `resolver.heard` is
--- set.
local function hear(resolver: link_resolve.Resolver, kind: string, ask: string)
  local heard = resolver.heard
  if heard ~= nil then heard[kind .. "\0" .. ask] = true end
end

--- Returns true if `ignores` (the context's [`Context.ignored`]) ignores `relative`.
local function ignored_by(resolver: link_resolve.Resolver, ignores: function(string): boolean, relative: string): boolean
  hear(resolver, "i", relative)
  return ignores(relative)
end

--- Returns the reason the context's symbols lack the project's own code, or nil ([`Context.unbuilt`]).
local function unbuilt_why(resolver: link_resolve.Resolver): string?
  hear(resolver, "u", "")
  return resolver.context.unbuilt()
end

--- Returns what `resolver`'s context says is at `path`, asking once.
local function kind_at(resolver: link_resolve.Resolver, path: string): string?
  hear(resolver, "k", path)
  local cached = resolver.kinds[path]
  if cached == nil then
    cached = resolver.context.kind(path) or ""
    resolver.kinds[path] = cached
  end
  return if cached ~= "" then cached else nil end
end

--- Returns true if `code` is a pictograph or a mark that joins or varies one (which GitHub leaves out of an anchor).
local function pictograph(code: integer): boolean
  return (code >= 0x2190 and code <= 0x2BFF) or (code >= 0x1F000 and code <= 0x1FAFF) or
    (code >= 0xFE00 and code <= 0xFE0F) or code == 0x200D or code == 0x20E3
end

--- Returns a heading's anchor as GitHub makes it: lowercased, with pictographs and punctuation except `-` and `_`
--- dropped, and each space replaced by `-`.
function link_resolve.slug(heading: string): string
  local text = heading:gsub("%[([^%]]*)%]%b()", "%1")
  local out: mut {string} = {}
  if utf8.len(text) == nil then
    -- Not UTF-8: each byte past ASCII is kept as it is.
    for at = 1, #text do
      local c = text:sub(at, at)
      if String.byte_at(c, 1) >= 128 or c:match("[%w_%-]") ~= nil then
        out[#out + 1] = c:lower()
      elseif c == " " then
        out[#out + 1] = "-"
      end
    end
    return table.concat(out)
  end
  for _, code in utf8.codes(text) do
    local c = utf8.char(code)
    if code >= 128 then
      if not pictograph(code) then out[#out + 1] = c end
    elseif c:match("[%w_%-]") ~= nil then
      out[#out + 1] = c:lower()
    elseif c == " " then
      out[#out + 1] = "-"
    end
  end
  return table.concat(out)
end

--- Returns every anchor in Markdown `text`, GitHub's way: each `#` or underlined heading (with repeated headings
--- taking `-1`, `-2` and so on), and each `<a id>` or `<a name>`.
function link_resolve.anchors(text: string): {string: boolean}
  local out: mut {string: boolean} = {}
  local count: mut {string: integer} = {}
  local function heading(line: string)
    local slug = link_resolve.slug((line:gsub("%s+#+%s*$", "")))
    local seen = count[slug]
    if seen == nil then
      count[slug] = 0
      out[slug] = true
    else
      count[slug] = seen + 1
      out[slug .. "-" .. tostring((seen + 1))] = true
    end
  end
  local previous: string? = nil
  for line in String.lines(link_text.without_code(text)) do
    local atx = line:match("^ ? ? ?#+%s+(.-)%s*$")
    if atx ~= nil then
      heading(atx)
      previous = nil
    elseif previous ~= nil and (line:match("^ ? ? ?=+%s*$") ~= nil or
        line:match("^ ? ? ?%-+%s*$") ~= nil) then
      heading(String.trim(previous))
      previous = nil
    else
      previous = if line:match("%S") ~= nil then line else nil end
    end
    for _, attribute in ipairs({ "id", "name" }) do
      for name in line:gmatch("<a%s[^>]-" .. attribute .. "%s*=%s*[\"']([^\"']+)[\"']") do
        out[name] = true
      end
    end
  end
  return out
end

--- Returns the anchors of the file at `path`, reading it once. Returns an empty table if the context cannot read the
--- file.
local function headings_of(resolver: link_resolve.Resolver, path: string): {string: boolean}
  hear(resolver, "h", path)
  local cached = resolver.headings[path]
  if cached ~= nil then
    return cached
  end
  local text = resolver.context.read(path)
  local read: {string: boolean} = {}
  if text ~= nil then read = link_resolve.anchors(text) end
  resolver.headings[path] = read
  return read
end

--- Returns the reason `anchor` names nothing in the file at `path`, or nil if it is valid. A file other than Markdown
--- takes only a line anchor (`L12`, `L12-L20`).
local function anchor_problem(resolver: link_resolve.Resolver, path: string, anchor: string): string?
  if not String.ends_with(path, ".md") then
    if anchor:match("^L%d+$") ~= nil or anchor:match("^L%d+%-L%d+$") ~= nil then
      return nil
    end
    return "only a Markdown file's headings take an anchor"
  end
  if resolver.context.checked == true then return nil end
  local found = headings_of(resolver, path)
  if found[anchor:lower()] == true or found[anchor] == true then
    return nil
  end
  return "no heading of " .. Fs.basename(path) .. " has the anchor #" .. anchor
end

--- Returns `path` with each `.` and `..` resolved, or nil if it climbs past the top.
local function normalized(path: string): string?
  local parts: mut {string} = {}
  for part in path:gmatch("[^/]+") do
    if part == ".." then
      if #parts == 0 then return nil end
      parts[#parts] = nil
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return "/" .. table.concat(parts, "/")
end

--- Returns true if `path` is `root` or under it.
local function within(path: string, root: string): boolean
  return path == root or String.starts_with(path, root .. "/")
end

--- Returns the file or directory that `target` names from the file at `from`: first relative to `from`'s directory,
--- then relative to the root (or relative to the root alone if `target` starts with `/`).
---
--- Returns nil and an error message if nothing is found, using the reason from the first place checked: absent, the
--- root's `o/` (a stale build directory), `.git` (git's metadata), a path the tree ignores ([`Context.ignored`]), a
--- place outside the root, or a link that leads outside the root. Only the first place can be outside: `../x` from
--- `doc/` is `x` (absent), whatever `../x` from the root is. A path with a `/` that is absent says where it was
--- looked for; any other path may be a name as well, and gets the reason a name does.
local function located(resolver: link_resolve.Resolver, from: string, target: string): string?, string
  local root = resolver.context.root
  local ignores = resolver.context.ignored
  local bases: mut {string} = { root }
  if target:sub(1, 1) ~= "/" then
    table.insert(bases, 1, Fs.dirname(from))
  end
  local why: string? = nil
  local absent: mut {string} = {}
  for index, base in ipairs(bases) do
    local path = normalized(base .. "/" .. target)
    local reason: string? = nil
    local relative = if path ~= nil then path:sub(#root + 2) else "" end
    if path == nil or not within(path, root) then
      if index == 1 then reason = "it lies outside the project's root" end
    elseif relative == "o" or relative:sub(1, 2) == "o/" then
      -- Refused before it is looked at, so a stale build's output
      -- never enters what a projection is signed by ([`internal.build.link_index`]).
      reason = "it is under o/, a stale build directory"
    elseif ("/" .. relative .. "/"):find("/.git/", 1, true) then
      -- Git's own metadata, not the project's: in a worktree `.git` is a
      -- file, so a path through it resolves in one checkout and not
      -- another. Refused before it is looked at, as `o/` is.
      reason = "it is under .git, git's own metadata"
    elseif ignores ~= nil and ignored_by(resolver, ignores, relative) then
      reason = if ("/" .. relative .. "/"):find("/node_modules/", 1, true) ~= nil then
        "it is under node_modules/, absent from a fresh checkout: link the source that names the package, or write " ..
          "it as code text" else
        "it is ignored (.gitignore), so absent from a fresh checkout: link the source or rule that makes it, or " ..
          "write it as code text" end
    elseif kind_at(resolver, path) ~= nil then
      hear(resolver, "r", root)
      local real_root = resolver.real_root or resolver.context.real(root) or root
      resolver.real_root = real_root
      hear(resolver, "r", path)
      local real = resolver.context.real(path)
      if real == nil or not within(real, real_root) then
        reason = "a symbolic link leads it out of the project"
      else
        return path, ""
      end
    elseif absent[#absent] ~= relative then
      absent[#absent + 1] = relative
    end
    if why == nil and reason ~= nil then why = reason end
  end
  if why == nil and #absent > 0 and target:find("/", 1, true) ~= nil then
    why = "no file at " .. table.concat(absent, " or ")
  end
  return nil, why or "no declaration, symbol or file by that name"
end

--- Returns the relative path from directory `from` to `to`, both given from the root.
function link_resolve.relative_path(from: string, to: string): string
  local from_parts: mut {string} = {}
  for part in from:gmatch("[^/]+") do
    from_parts[#from_parts + 1] = part
  end
  local to_parts: mut {string} = {}
  for part in to:gmatch("[^/]+") do
    to_parts[#to_parts + 1] = part
  end
  local common = 0
  while common < #from_parts and common < #to_parts - 1 and
      from_parts[common + 1] == to_parts[common + 1] do
    common = common + 1
  end
  local out: mut {string} = {}
  for _ = common + 1, #from_parts do
    out[#out + 1] = ".."
  end
  for index, part in ipairs(to_parts) do
    if index > common then out[#out + 1] = part end
  end
  return table.concat(out, "/")
end

--- Returns true if `content` is shaped like a path: path characters only, with a `/` or an extension.
local function path_shaped(content: string): boolean
  return content:match("^[%w_%-%./]+$") ~= nil and
    (content:find("/", 1, true) ~= nil or content:match("%.%a%w*$") ~= nil)
end

--- Returns a hint for a path `target` linked from `from` that names no file:
--- `"; <path> has that name: link it as <link>"` if exactly one file in the tree has `target`'s basename
--- ([`Context.named_files`]), or `""` otherwise.
local function elsewhere(resolver: link_resolve.Resolver, from: string, target: string): string
  local listed = resolver.context.named_files
  local basename = target:match("([^/]+)$")
  if listed == nil or basename == nil or basename == "." or basename == ".." then return "" end
  hear(resolver, "n", basename)
  local named = listed(basename)
  if #named ~= 1 then return "" end
  return "; " .. named[1] .. " has that name: link it as " ..
    link_resolve.relative_path(Fs.dirname(from):sub(#resolver.context.root + 2), named[1]!)
end

--- Returns `path` relative to the project root, or `path` unchanged if it is not under the root.
local function shown(resolver: link_resolve.Resolver, path: string): string
  local root = resolver.context.root
  if String.starts_with(path, root .. "/") then
    return path:sub(#root + 2)
  end
  return path
end

--- Returns the symbols that the context names for `query`, asking once.
local function symbols_named(resolver: link_resolve.Resolver, query: string): {link_resolve.Symbol}
  hear(resolver, "s", query)
  local cached = resolver.symbols[query]
  if cached == nil then
    local found, trouble = resolver.context.symbols(query)
    if found == nil then
      resolver.trouble = trouble
      found = {}
    end
    cached = found
    resolver.symbols[query] = cached
  end
  return cached
end

--- Returns the members of `module` named `member`, asking once.
local function members_named(resolver: link_resolve.Resolver, module: string,
                             member: string): {link_resolve.Symbol}
  local key = module .. "\n" .. member
  hear(resolver, "m", key)
  local cached = resolver.members[key]
  if cached == nil then
    local found, trouble = resolver.context.member(module, member)
    if found == nil then
      resolver.trouble = trouble
      found = {}
    end
    cached = found
    resolver.members[key] = cached
  end
  return cached
end

--- Returns `symbol` spelled in full: its module and name joined by `.`, with a method's `:` replaced by `.`. For a
--- module's own row, returns the module name alone.
function link_resolve.spelled(symbol: link_resolve.Symbol): string
  if symbol.symbol == "" then
    return symbol.module
  end
  return symbol.module .. "." .. symbol.symbol:gsub(":", ".")
end

--- Returns a hint for a full name `dotted` that names nothing: `"; <symbol> has that name: link it in full"` if
--- exactly one symbol is declared under its last name (a function that moved to another module), or `""` otherwise.
--- If any file in the tree declares matching symbols, only those are counted, so a library symbol with a common name
--- does not hide the project's symbol. The link is left as written: only its writer knows whether that symbol is
--- meant.
local function moved(resolver: link_resolve.Resolver, dotted: string): string
  local last = dotted:match("%.([^.]+)$")
  if last == nil or resolver.context.checked == true then return "" end
  local every: mut {link_resolve.Symbol} = {}
  local own: mut {link_resolve.Symbol} = {}
  for _, symbol in ipairs(symbols_named(resolver, last)) do
    -- A single-name query also returns a module of that name by its module row, whose symbol name is not `last`.
    if (symbol.symbol:gsub(":", ".")):match("([^.]+)$") == last then
      every[#every + 1] = symbol
      local file = symbol.file
      if file ~= nil and file ~= "" and kind_at(resolver, resolver.context.root .. "/" .. file) == "file" then
        own[#own + 1] = symbol
      end
    end
  end
  local among = if #own > 0 then own else every end
  local only = among[1]
  if #among ~= 1 or only == nil then return "" end
  return "; " .. link_resolve.spelled(only) .. " has that name: link it in full"
end

--- Returns nil if `found` has one result, `none` if it has zero, or an error message listing the matches if it has
--- more than one.
local function one_of(found: mut {string}, none: string): string?
  if #found == 1 then
    return nil
  end
  if #found == 0 then
    return none
  end
  table.sort(found)
  return "it names " .. tostring(#found) .. ": " .. table.concat(found, ", ", 1, math.min(#found, 5)) ..
    (if #found > 5 then ", ..." else "" end) .. "; link the one meant in full"
end

--- Returns true if the dotted `name` is a value in the running tool's globals (`string.format`, `print`, `warn`),
--- read from `_G` as it is now. A project checked by one version of cosmic resolves against that version's globals,
--- not those of the version its programs run on. Each step uses `rawget`, so names refused by the core (`io`,
--- `dofile`), which only its metatable supplies, do not resolve. Steps back into `_G` (`_G._G.print`) or into
--- `package.loaded` or `package.preload` (which hold what this process happened to load, and `_G` again) also return
--- false.
local function standard_in(globals: any, package_table: any, name: string): boolean
  local value: any = globals
  local steps = 0
  for part in name:gmatch("[^.]+") do
    steps = steps + 1
    if value is {any: any} then
      if rawequal(value, package_table) and (part == "loaded" or part == "preload") then
        return false
      end
      value = rawget(value, part)
      if steps > 1 and rawequal(value, globals) then
        return false
      end
    else
      return false
    end
  end
  return value ~= nil
end

local function standard(name: string): boolean
  return standard_in(Globals.table(), package, name)
end

--- Returns a link's `path` as the file name it points to, with any query (`?plain=1`) stripped and each `%XX` escape
--- decoded.
local function unescaped(path: string): string
  path = path:gsub("%?.*$", "")
  return (path:gsub("%%(%x%x)", function(hex: string): string
    return string.char(math.tointeger(tonumber(hex, 16)) or 0)
  end))
end

--- What [`link_resolve.resolve`] makes a target from: the fields a kind of target has, the rest empty.
local record TargetFields
  name?: string
  module?: string
  symbol?: string
  path?: string
  anchor?: string
  file?: string
end

--- Returns an error message explaining why the full name `dotted` is unknown if the build made for this resolution
--- refused its module ([`Context.refused`]). That module is `dotted`'s longest prefix that is a module in the tree
--- (with file `p.tl` or `p/init.tl`) or that the build refused. A module that built covers its own members even under
--- a parent that did not, whether or not an earlier build knew it. Returns nil if the module built or if no build was
--- made.
local function refused_prefix(resolver: link_resolve.Resolver, dotted: string): string?
  local refused = resolver.context.refused
  if refused == nil then return nil end
  local root = resolver.context.root
  local module = dotted
  while true do
    hear(resolver, "f", module)
    if refused(module) then
      return module .. " did not build, so its symbols are unknown; fix it first"
    end
    local path = root .. "/" .. (module:gsub("%.", "/"))
    if kind_at(resolver, path .. ".tl") == "file" or kind_at(resolver, path .. "/init.tl") == "file" then
      return nil
    end
    local shorter = module:match("^(.+)%.[^.]+$")
    if shorter == nil then return nil end
    module = shorter
  end
end

--- Returns the path from the root to the file in the tree that holds `module` (`p.tl` or `p/init.tl`), or nil if
--- neither exists.
local function module_file(resolver: link_resolve.Resolver, module: string): string?
  local path = (module:gsub("%.", "/"))
  for _, file in ipairs({ path .. ".tl", path .. "/init.tl" }) do
    if kind_at(resolver, resolver.context.root .. "/" .. file) == "file" then return file end
  end
  return nil
end

--- Returns the longest prefix of the dotted `name` that is a module in the tree ([`module_file`]), or nil.
local function tree_module(resolver: link_resolve.Resolver, name: string): string?
  local module = name
  while true do
    if module_file(resolver, module) ~= nil then return module end
    local shorter = module:match("^(.+)%.[^.]+$")
    if shorter == nil then return nil end
    module = shorter
  end
end

--- Returns a message explaining why a name in tree module `module` is not found when the symbols are from an earlier
--- build ([`Context.stale`]) and `module` is new or changed since that build ([`Context.since`]), because `module`
--- may declare the name now. Returns nil otherwise: a missing name in an unchanged module fails for its own reason.
local function stale_for(resolver: link_resolve.Resolver, module: string?): string?
  local stale, since = resolver.context.stale, resolver.context.since
  if stale == nil or since == nil or module == nil then return nil end
  hear(resolver, "t", "")
  local why = stale()
  if why == nil then return nil end
  hear(resolver, "c", module)
  local how = since(module)
  if how == nil then return nil end
  return "not known yet: " .. module .. (if how == "new" then " is new" else " changed" end) ..
    " since the last build, which links are checked against while " .. why .. "; fix that first"
end

--- Returns an alternative link spelling that uniquely identifies `symbol`, other than [`link_resolve.spelled`], or
--- nil if the context has none. A module's own row uses its file (`./<file>`). Any other symbol uses its module and
--- its name as declared in its file, if that names `symbol` and nothing else.
local function respelled(resolver: link_resolve.Resolver, symbol: link_resolve.Symbol, spelled: string): string?
  if symbol.symbol == "" then
    local file = symbol.file
    if file ~= nil and file ~= "" then return "./" .. file end
    return nil
  end
  local source = symbol.source
  if source == nil or source == "" then return nil end
  local other = symbol.module .. "." .. source:gsub(":", ".")
  if other == spelled then return nil end
  local found = symbols_named(resolver, other)
  local only = found[1]
  if #found == 1 and only ~= nil and only.module == symbol.module and only.symbol == symbol.symbol then
    return other
  end
  return nil
end

--- Returns a message explaining why multiple `candidates` for `written` cannot be distinguished by their full
--- spellings: either two spell alike, or one is spelled as `written`. Each candidate is listed by its kind and file,
--- with a unique link spelling if one exists. Returns nil otherwise, leaving [`one_of`] to handle candidates with
--- distinct spellings.
local function alike(resolver: link_resolve.Resolver, written: string, candidates: {link_resolve.Symbol}): string?
  if #candidates < 2 then return nil end
  local count: mut {string: integer} = {}
  local clash = false
  for _, symbol in ipairs(candidates) do
    local spelled = link_resolve.spelled(symbol)
    local times = (count[spelled] or 0) + 1
    count[spelled] = times
    if times > 1 or spelled == written then clash = true end
  end
  if not clash then return nil end
  local each: mut {string} = {}
  local first = link_resolve.spelled((assert(candidates[1], "two candidates at least")))
  local same = true
  for _, symbol in ipairs(candidates) do
    local spelled = link_resolve.spelled(symbol)
    if spelled ~= first then same = false end
    local kind = if symbol.symbol == "" then "module" else symbol.kind or "symbol" end
    local file = symbol.file
    local said = "the " .. kind .. " " .. spelled .. (if file ~= nil and file ~= "" then " (" .. file .. ")" else "" end)
    local other = if count[spelled] == 1 and spelled ~= written then spelled
      else respelled(resolver, symbol, spelled) end
    each[#each + 1] = said .. (if other ~= nil then ", write " .. other else ", spelled no other way" end)
  end
  table.sort(each)
  return "it names " .. tostring(#candidates) .. (if same then " spelled alike: " else ": " end) ..
    table.concat(each, "; ", 1, math.min(#each, 5)) .. (if #each > 5 then "; ..." else "" end)
end

--- Filters `named` (the symbols matching `dotted`) for a link in `from` (a path from the root). Returns two lists:
--- the reachable symbols and the unreachable private symbols.
---
--- Reachable symbols come from the first non-empty group:
---
--- - symbols declared in `from`, and non-private symbols named in full by their module;
--- - non-private symbols named by their last names;
--- - private symbols named in full.
---
--- Because of this order, adding a `local` declaration in one file changes no link in another file, even if its
--- module name and declaration name spell what the link meant.
local function reachable(named: {link_resolve.Symbol}, dotted: string,
                         from: string): {link_resolve.Symbol}, {link_resolve.Symbol}
  local first: mut {link_resolve.Symbol} = {}
  local open: mut {link_resolve.Symbol} = {}
  local spelled: mut {link_resolve.Symbol} = {}
  local private: mut {link_resolve.Symbol} = {}
  for _, symbol in ipairs(named) do
    local full = symbol.module == dotted or dotted:sub(1, #symbol.module + 1) == symbol.module .. "."
    if (symbol.alias_file or symbol.file) == from or (full and symbol.private ~= true) then
      first[#first + 1] = symbol
    elseif full then
      spelled[#spelled + 1] = symbol
    elseif symbol.private == true then
      private[#private + 1] = symbol
    else
      open[#open + 1] = symbol
    end
  end
  return if #first > 0 then first elseif #open > 0 then open else spelled end, private
end

--- Resolves `target` as linked from the file at the absolute path `from`. Returns the resolved target, or nil and an
--- error message if `target` resolves to nothing or to more than one thing. `declared` returns what that file
--- declares where the link is ([`link_text.Declarations`]) and is called only when `target` could be a name. When
--- `path_first` is true (for an inline link or a definition), `target` is treated as a URL or a path first, as in
--- Markdown, so a file it names wins over a symbol name.
function link_resolve.resolve(resolver: link_resolve.Resolver, from: string, target: string,
                              declared: function(): link_text.Declared,
                              path_first: boolean): link_resolve.Target?, string
  local function made(kind: string, fields: TargetFields): link_resolve.Target
    return { kind = kind, name = fields.name or "", module = fields.module or "",
      symbol = fields.symbol or "", path = fields.path or "", anchor = fields.anchor or "",
      file = fields.file or "" }
  end
  if target:match("^https?://") ~= nil or target:match("^mailto:") ~= nil then
    return made("url", {}), ""
  end
  local path, anchor = target:match("^([^#]*)#(.*)$")
  if path == nil then
    path = target
  end
  if path == "" then
    if anchor == nil or anchor == "" then
      return nil, "it is empty"
    end
    local problem = anchor_problem(resolver, from, anchor)
    if problem ~= nil then
      return nil, problem
    end
    return made("anchor", { path = shown(resolver, from), anchor = anchor }), ""
  end
  local file, why = located(resolver, from, unescaped(path))
  local function in_file(at: string): link_resolve.Target?, string
    if anchor == nil or anchor == "" then
      return made("file", { path = shown(resolver, at) }), ""
    end
    if kind_at(resolver, at) ~= "file" then return nil, "a directory has no headings" end
    local problem = anchor_problem(resolver, at, anchor)
    if problem ~= nil then
      return nil, problem
    end
    return made("anchor", { path = shown(resolver, at), anchor = anchor }), ""
  end
  if file ~= nil and path_first then
    return in_file(file)
  end
  local found: mut {string} = {}
  local symbols: mut {string: link_resolve.Symbol} = {}
  local candidates: {link_resolve.Symbol} = {}
  local private: {link_resolve.Symbol} = {}
  local name = link_text.name_of(target)
  local bare = name ~= nil and name:find("[.:]") == nil
  if name ~= nil then
    local dotted = name:gsub(":", ".")
    local own = declared()
    if link_text.sees(own, dotted) then
      return made("declared", { name = dotted }), ""
    end
    -- A global comes before a symbol, so a global added by a later core shadows a symbol of the same name.
    if standard(dotted) then
      return made("standard", { name = dotted }), ""
    end
    local first, rest = dotted:match("^([%a_][%w_]*)%.(.+)$")
    local module = if first ~= nil then own.aliases[first] else nil end
    if module ~= nil and rest ~= nil then
      local members = members_named(resolver, module, rest)
      local not_built = refused_prefix(resolver, module)
      if #members == 0 and not_built ~= nil then
        return nil, not_built
      end
      -- When the project is unbuilt, a module missing from the symbol table (one of the project's own) may have
      -- members that a build would record, as with a full name below. A known module (the standard library) already
      -- has all its members recorded, so a missing member still fails.
      if #members == 0 and not path_first and unbuilt_why(resolver) ~= nil and
          #symbols_named(resolver, module) == 0 then
        resolver.unchecked = resolver.unchecked + 1
        return nil, ""
      end
      local provisional = if #members == 0 then stale_for(resolver, tree_module(resolver, module)) else nil end
      if provisional ~= nil then
        return nil, provisional
      end
      local spelled: mut {string} = {}
      for _, member in ipairs(members) do
        spelled[#spelled + 1] = link_resolve.spelled(member)
      end
      local none = module .. " has no " .. rest
      if #members == 0 then none = none .. moved(resolver, dotted) end
      local problem = alike(resolver, dotted, members) or one_of(spelled, none)
      if problem ~= nil then
        return nil, problem
      end
      -- [`one_of`] returned no error, so `spelled` (one entry per member) has exactly one element.
      local member = assert(members[1], "one member was spelled")
      return made("symbol", { module = member.module, symbol = member.symbol,
        file = member.file }), ""
    end
    -- A bare name refers only to its own file. Another module's symbol must be written in full so a link does not
    -- change meaning when another module documents the same name.
    if bare then
      local held_in = if file == nil then module_file(resolver, dotted) else nil end
      if held_in ~= nil then
        -- The module's name is already in full: only its file is left to link.
        why = "a name alone links only to a declaration of its own file, and " .. dotted ..
          " is a module: link its file `" .. held_in .. "`"
      elseif file == nil then
        why = "a name alone links only to a declaration of its own file; " ..
          "write another module's symbol in full (`module.member`)"
      end
    else
      candidates, private = reachable(symbols_named(resolver, name), dotted, shown(resolver, from))
      for _, symbol in ipairs(candidates) do
        local full = link_resolve.spelled(symbol)
        found[#found + 1] = full
        symbols[full] = symbol
      end
    end
  end
  if file ~= nil then
    found[#found + 1] = "the file " .. shown(resolver, file)
  end
  if #found == 0 and #private > 0 then
    local each: mut {string} = {}
    for i, symbol in ipairs(private) do
      each[i] = link_resolve.spelled(symbol)
    end
    table.sort(each)
    return nil, "only a declaration that its module keeps to itself has that name; write it in full: " ..
      table.concat(each, " or ", 1, math.min(#each, 5)) .. (if #each > 5 then " or ..." else "" end)
  end
  -- Report a module that the build refused even when the symbol table is incomplete.
  if #found == 0 and name ~= nil and not bare then
    local not_built = refused_prefix(resolver, (name:gsub(":", ".")))
    if not_built ~= nil then
      return nil, not_built
    end
  end
  -- A shortcut names a symbol; an inline link, a path first.
  if #found == 0 and name ~= nil and not bare and not path_first and unbuilt_why(resolver) ~= nil then
    resolver.unchecked = resolver.unchecked + 1
    return nil, ""
  end
  if #found == 0 and name ~= nil and not bare then
    local dotted = name:gsub(":", ".")
    local provisional = stale_for(resolver, tree_module(resolver, dotted))
    if provisional ~= nil then
      return nil, provisional
    end
    local held_in = module_file(resolver, dotted)
    if held_in ~= nil then
      return nil, dotted .. " is a module of the tree with no doc comment, so docs knows nothing of it: give " ..
        held_in .. " a leading `---`, or link the file `" .. held_in .. "`"
    end
  end
  if #found > 1 and file ~= nil then
    table.sort(found)
    return nil, "it names " .. tostring(#found) .. ": " .. table.concat(found, ", ") ..
      "; write ./" .. shown(resolver, file) .. " for the file, or the symbol in full"
  end
  if #found > 1 and name ~= nil then
    local problem = alike(resolver, (name:gsub(":", ".")), candidates)
    if problem ~= nil then
      return nil, problem
    end
  end
  if #found == 0 and file == nil then
    local offered = if path_shaped(unescaped(path)) then elsewhere(resolver, from, unescaped(path)) else "" end
    if offered == "" and name ~= nil and not bare then
      offered = moved(resolver, (name:gsub(":", ".")))
    end
    why = why .. offered
  end
  local problem = one_of(found, why)
  if problem ~= nil then
    return nil, problem
  end
  if file ~= nil then
    return in_file(file)
  end
  -- [`one_of`] returned no error and no file matched, so `found` holds one symbol's spelling.
  local symbol = assert(symbols[assert(found[1], "one symbol was found")], "a spelling found is one of the symbols")
  return made("symbol", { module = symbol.module, symbol = symbol.symbol, file = symbol.file }), ""
end

--- Resolves `content` (a name or path) from the file at the absolute path `from` as a link's code span would. Returns
--- a symbol or a file in the tree. Returns nil for anything else: a name declared in `from`, the standard library, a
--- directory, an anchor, or anything that resolves to zero or multiple targets.
---
--- When `in_tree` is true, a symbol is returned only if the file that declares it is in the tree, matching what a
--- Markdown code-span link definition must name ([`internal.build.links`]). An unmatched name is not counted in
--- [`Resolver.unchecked`], because it is queried rather than linked.
function link_resolve.meant(resolver: link_resolve.Resolver, from: string, content: string,
                            declared: function(): link_text.Declared,
                            in_tree: boolean): link_resolve.Target?
  local unchecked = resolver.unchecked
  local target, _ = link_resolve.resolve(resolver, from, content, declared, false)
  resolver.unchecked = unchecked
  if target == nil then
    return nil
  end
  local root = resolver.context.root
  if target.kind == "symbol" then
    if not in_tree or (target.file ~= "" and target.file:sub(1, 2) ~= "o/" and
        kind_at(resolver, root .. "/" .. target.file) == "file") then
      return target
    end
    return nil
  end
  if target.kind == "file" and kind_at(resolver, root .. "/" .. target.path) == "file" then
    return target
  end
  return nil
end

--- File extensions used in the tree. A code span ending in one of these is treated as a file name, even if it also
--- matches a symbol.
local FILE_EXTENSIONS <const>: {string: boolean} = {
  tl = true, lua = true, c = true, h = true, zig = true, md = true, sh = true, yml = true,
  yaml = true, json = true, txt = true, pin = true, tsv = true, py = true, toml = true,
}

--- Returns the target that a plain code span holding `content` in the file at the absolute path `from` should be
--- rewritten into a link for by `cosmic fix`, or nil to leave it as written. `in_tree` has the same meaning as in
--- `meant`.
---
--- A span is linked when it resolves to a single unambiguous target:
---
--- - a bare name (no `.`), only when the file declares it at the top level and nowhere else (`module_level`), because
---   a local, parameter, loop variable, or field name could otherwise be meant, and another module's symbol is
---   written in full;
--- - a full name (`module.member`, `Type.member`, `alias.member` through a `require` in the file, or a module's full
---   name) that resolves to one project symbol ([`cosmic.doc.exact`]'s rule) or one member declared in the file;
--- - a path to a file in the tree that contains `/`.
---
--- A span is left as written if it is any of the following:
---
--- - neither a name nor a path (a command, flag, assignment, pattern, or call with arguments);
--- - a single plain lowercase word (`path`, `run`), which often reads as prose or a variable rather than a file
---   declaration, unless written as a call (`run()`) to show it is a function;
--- - a bare file name (`vendor.tl`), which may mean the module it holds or a file of the same name elsewhere;
--- - a standard library value, a directory, or anything that resolves to zero or multiple targets.
function link_resolve.linkable(resolver: link_resolve.Resolver, from: string, content: string,
                               declared: function(): link_text.Declared,
                               module_level: function(): {string: boolean},
                               in_tree: boolean): link_resolve.Target?
  local name = link_text.name_of(content)
  if name == nil and not path_shaped(content) then
    return nil
  end
  if name ~= nil then
    local dotted = name:gsub(":", ".")
    local alone = dotted:find(".", 1, true) == nil
    if alone and dotted:match("^[%l%d]+$") ~= nil and content:sub(-2) ~= "()" then
      return nil
    end
    if link_text.sees(declared(), dotted) then
      if module_level()[dotted] == true then
        return { kind = "declared", name = dotted, module = "", symbol = "", path = "",
          anchor = "", file = "" }
      end
      return nil
    end
    if alone then
      return nil
    end
  end
  local target = link_resolve.meant(resolver, from, content, declared, in_tree)
  if target == nil or content:find("/", 1, true) ~= nil then
    return target
  end
  -- A name in full may name a symbol; a file's name alone links nothing.
  if target.kind == "file" or FILE_EXTENSIONS[content:match("%.(%w+)$") or ""] == true then
    return nil
  end
  return target
end

--- Returns `found` serialized as a single string containing every field of each symbol.
local function said_of(found: {link_resolve.Symbol}): string
  local parts: mut {string} = {}
  for _, symbol in ipairs(found) do
    parts[#parts + 1] = table.concat({ symbol.module, symbol.symbol, symbol.file or "", symbol.kind or "",
      symbol.source or "", if symbol.private == true then "private" else "" end, symbol.alias_file or "" }, "\1")
  end
  return table.concat(parts, "\2")
end

--- Returns the current result from `resolver` for query `ask` of `kind` as a single string, matching the questions
--- recorded in [`Resolver.heard`]:
---
--- - "k": what is at the path `ask`
--- - "h": the heading anchors of `ask`
--- - "s": the symbols named by the query `ask`
--- - "m": the members of `module\nmember`
--- - "i": whether the tree ignores the relative path
--- - "r": the path with its links followed
--- - "n": the files with that name
--- - "f": whether the build refused the module
--- - "t": why the symbols are from an earlier build
--- - "c": what the module is to that build
--- - "u": why the symbols lack the project's code
---
--- A verdict stored with the answers its links received remains valid while each answer stays the same.
function link_resolve.answer(resolver: link_resolve.Resolver, kind: string, ask: string): string
  local context = resolver.context
  if kind == "k" then
    return kind_at(resolver, ask) or ""
  elseif kind == "h" then
    local names: mut {string} = {}
    for name in pairs(headings_of(resolver, ask)) do
      names[#names + 1] = name
    end
    table.sort(names)
    return table.concat(names, "\n")
  elseif kind == "s" then
    return said_of(symbols_named(resolver, ask))
  elseif kind == "m" then
    local module, member = ask:match("^(.-)\n(.*)$")
    return said_of(members_named(resolver, module or ask, member or ""))
  elseif kind == "i" then
    local ignores = context.ignored
    return if ignores ~= nil and ignores(ask) then "1" else "0" end
  elseif kind == "r" then
    return context.real(ask) or "\0"
  elseif kind == "n" then
    local listed = context.named_files
    return if listed ~= nil then table.concat(listed(ask), "\n") else "\0" end
  elseif kind == "f" then
    local refused = context.refused
    return if refused ~= nil and refused(ask) then "1" else "0" end
  elseif kind == "t" then
    local stale = context.stale
    return if stale ~= nil then stale() or "" else "" end
  elseif kind == "c" then
    local since = context.since
    return if since ~= nil then since(ask) or "" else "" end
  elseif kind == "u" then
    return context.unbuilt() or ""
  end
  return "\0" .. kind
end

--- Returns a context for the project on disk at `root`. `symbols` and `member` supply its symbols, and `unbuilt`
--- returns why the symbols lack the project's own code, or nil.
function link_resolve.on_disk(root: string,
                              symbols: function(query: string): {link_resolve.Symbol}?, string,
                              member: function(module: string, member: string): {link_resolve.Symbol}?, string,
                              unbuilt: function(): string?): link_resolve.Context
  return {
    root = root,
    kind = function(path: string): string?
      local st, _ = Fs.stat(path)
      if st == nil then return nil end
      return if st.kind == "dir" then "dir" else "file" end
    end,
    read = function(path: string): string?
      local text, _ = Fs.read(path)
      return text
    end,
    real = function(path: string): string?
      local real, _ = Fs.absolute(path)
      return real
    end,
    unbuilt = unbuilt,
    symbols = symbols,
    member = member,
  }
end

--- Treats the file at the absolute `path` as holding `text` during link resolution, reading its headings from `text`
--- instead of from the context.
function link_resolve.holds(resolver: link_resolve.Resolver, path: string, text: string)
  resolver.headings[path] = link_resolve.anchors(text)
end

return link_resolve
