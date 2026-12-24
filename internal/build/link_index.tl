--- The links of a projection's modules, each resolved to what it names
--- and written to its `links` table ([the schema](schema.tl)) as the
--- projection is written ([`internal.build.writer`]).
---
--- A parse records each link as written (`link_text.found`), keyed by
--- its source's hash like every other row a parse keeps; so does the
--- stage for each Markdown, C and Zig file `cosmic fix` checks the links
--- of ([`internal.build.work`]'s `linked`), whose rows name no module. What a
--- link names cannot be known then: a symbol of another module is known
--- only once every module is parsed, and a parse sees one source. So
--- the link is resolved here, as the projection is written, by the rule
--- `cosmic fix` checks it by ([`link_resolve.resolve`]), against the
--- projection being written rather than a database the last build left:
--- its `docs` rows, which the plan's keys already sign, and the files
--- of the tree on disk, which nothing else in the projection reads.
---
--- So what the files said is part of the projection's signature
--- ([`Pending.digest`]): each link is resolved first with no symbols at
--- all, which asks after every file and heading any resolution of it
--- can, and each result is kept. A link that also names a symbol fails
--- or stops before it reads more, so the resolution that writes the
--- rows reads only results already kept. A file that appears, goes or
--- changes its headings moves the digest, and the next build writes the
--- projection again, rather than keeping a row about a file that is not
--- there.
---
--- A project's links are resolved against its own projection and the
--- standard library the running binary carries ([`Library`]), as
--- `cosmic fix` resolves them there, so one to [`cosmic.fs.read`] is
--- kept beside one to the project's own symbols. The binary's docs are
--- no part of the working database, so what determines them is signed
--- too, and a binary carrying other docs writes the projection again.
--- cosmic's own tree documents its standard library itself, and
--- resolves against its own projection alone.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local AnalysisSchema = require("internal.build.analysis_schema")
local bind = require("internal.build.bind")
local link_resolve = require("internal.build.link_resolve")
local link_text = require("internal.cosmic.link_text")
local Stamp = require("internal.build.stamp")
local symbol_index = require("internal.build.symbol_index")
local symbols = require("internal.cosmic.symbols")
local String = require("cosmic.string")
local type work_schema = require("internal.build.work_schema")
local type Database = work_schema.Database
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): all.
local _ = require("internal.build.reads.all")

local record link_index
  --- One link as a parse or the stage recorded it, with the module
  --- and file it is in: `from_module` is "" for a file that is no
  --- module.
  record Raw
    from_module: string
    from_file: string
    line: integer
    column: integer
    form: string
    --- What the link is in, as a row of `links` says it.
    source: string
    text: string
    target: string
    own: boolean
    alias: string
  end

  --- What the disk said, by absolute path: a kind as
  --- [`Context.kind`] returns it (`""` for nothing there), and a text or
  --- a real path, each in a table of its own so that none is kept as an
  --- result too.
  record Memo
    kinds: mut {string: string}
    reads: mut {string: {string}}
    reals: mut {string: {string}}
  end

  --- One row of the projection's `links` ([`internal.build.schema`]).
  record Row
    module: string
    symbol: string
    path: string
    anchor: string
    from_file: string
    line: integer
    column: integer
    from_module: string
    kind: string
    form: string
    source: string
    text: string
  end

  --- The standard library a project's links may name besides its own
  --- symbols: the docs of `databases`, each covering the modules
  --- no earlier one holds, as `cosmic docs` shows them to a project.
  record Library
    --- What determines those docs, signed into the projection
    --- ([`Pending.digest`]) in their place.
    identity: string
    --- The databases, opened only once a link asks for a symbol: nil and why where they cannot be. A library that
    --- carries none has no such function.
    databases?: function(): {Sqlite.Handle}?, string
  end

  --- A projection's links, read and their files looked up, waiting for
  --- its symbols.
  record Pending
    root: string
    rows: {Raw}
    memo: Memo
    --- What the links may name besides the projection's own symbols:
    --- nil for cosmic's own tree, and where no link asks for a symbol.
    library: Library?
    --- A hash of every result in `memo`, from the root down -- of a
    --- file read, the anchors it gives, which is all a link reads of it
    --- -- and of every link of a file that is no module, as the stage
    --- read it, and the library's identity once a link asks for a
    --- symbol: what the rows are a function of beside the projection's
    --- own. So an edit to a file that moves none of its links and none
    --- of the headings a link names leaves it as it was.
    digest: string
    --- Whether `memo` is one an earlier call kept, which every result of
    --- it was asked of the disk again and found the same.
    remembered: boolean
    --- What the links of `rows` are resolved from, beside the disk's
    --- results and the projection's symbols: their rows, the root and
    --- the code that resolves them. Nil where the caller named no code.
    fingerprint: string?
    --- The code that resolves the links and the root, without the rows: what
    --- an answer [`link_index.fill`] kept of one link is a function of beside
    --- the link, the disk's results and the symbols. Nil where the caller
    --- named no code.
    resolved_by: string?
  end

  --- The row of `meta` a tool's database names its library by ([`link_index.library_digest`]).
  library_key: string

  --- A library of nothing: links name the projection's own symbols alone.
  mut none: Library
end

link_index.none = {
  identity = "",
}

link_index.library_key = "library_docs"

--- The digest of what a project's links may read of the library in `db` ([`add_library`]): the modules it covers, which
--- are public, each row of its docs but the text and the line, which no link reads, and the names its modules bind. It
--- holds the names every module binds, since a name may be followed through a module with no docs, so a new `require`
--- in one moves it too. The builder of a tool's database records it there ([`internal.build.writer`]'s `carried`) under
--- [`link_index.library_key`]. Nil and why where `db` cannot be read.
function link_index.library_digest(db: Sqlite.Handle): string?, string
  local row, trouble = db:one("SELECT lower(hex(sha256(" ..
      "coalesce((SELECT group_concat(quote(path), char(10)) FROM (" .. symbols.owned_modules("") .. ")), '') " ..
      "|| char(10, 10) || " ..
      Stamp.joined("quote(path)", "public_modules", "path") .. " || char(10, 10) || " ..
      Stamp.joined("quote(id) || ' ' || quote(module) || ' ' || quote(symbol) || ' ' || quote(source_symbol) || ' ' || " ..
          "quote(file) || ' ' || quote(kind) || ' ' || quote(signature) || ' ' || quote(exported)", "docs", "id") ..
      " || char(10, 10) || " ..
      Stamp.joined("quote(path) || ' ' || quote(name) || ' ' || quote(requires)", "bound", "path, name") .. ")))")
  if row == nil then return nil, tostring(trouble) end
  return row:text(1), ""
end

--- The standard library of the binary running this build: its own
--- database, named by the digest of the docs a link reads there
--- ([`link_index.library_digest`]), so a tool rebuilt with the same docs
--- resolves a project's links to the same rows; or by its `boot_hash`,
--- which is over every file of the tree it was built from
--- ([`internal.build.identity.record_fingerprint`]), where it records none.
--- A binary with neither carries no database, and no docs. What
--- the store refuses (a test that does not declare `store`) is said as
--- the library's.
function link_index.running(): link_index.Library
  local docs = Store.meta("library_docs")
  return {
    identity = if docs ~= nil then "library " .. docs else "binary " .. (Store.meta("boot_hash") or "") end,
    databases = function(): {Sqlite.Handle}?, string
      -- The binary's own is last, after any a process attached.
      local ok, all = pcall(Store.databases)
      if not ok then
        return nil, "the standard library a project's links name: " .. tostring(all)
      end
      local last = all[#all]
      if last == nil then
        return {}, ""
      end
      return { last }, ""
    end,
  }
end

local text = bind.text

--- Every link the parse recorded in a planned module or a declaration,
--- each under the module its docs name, in file and line order. The compiler a boot puts in, which [`internal.build.derivation`] names
--- `lang/`, is the tree's by no link: it is that tree's Lua.
--- Then every link the stage read of a file that is no module (`linked`).
local raw_links =
  "SELECT m.path, i.file, l.line, l.column, l.form, " ..
  "CASE l.doc WHEN 1 THEN 'doc' ELSE 'comment' END, l.text, l.target, l.own, l.alias " ..
  "FROM (SELECT path FROM plan UNION SELECT path FROM inputs WHERE " .. AnalysisSchema.declaration("kind") .. ") m " ..
  "JOIN inputs i ON i.path = m.path AND i.origin <> 'vendor' " ..
  "JOIN links l ON l.source_hash = i.source_hash " ..
  "UNION ALL SELECT '', f.path, l.line, l.column, l.form, " ..
  "CASE f.kind WHEN 'markdown' THEN 'text' ELSE 'comment' END, l.text, l.target, l.own, '' " ..
  "FROM linked f JOIN linked_found l ON l.sha256 = f.sha256 AND l.kind = f.kind " ..
  "ORDER BY 2, 3, 4"

--- One digest of what the rows of [`raw_links`] are a function of, without reading a link: the links of a source are
--- what `meta`'s `analyzer` parsed of the text its hash names, and those of a file that is no module what its
--- `links_by` found in the bytes `linked` names, so the two, the sources and files with their hashes, which of them
--- are parsed, and the plan say every row. A change to either code forgets the rows it made
--- ([`internal.build.importer`], [`internal.build.work`]). It covers a little more than the rows, such as an edit
--- that touches no link: then the call that reads them says they are the same, and its key is kept in turn.
local rows_key_sql <const> = "SELECT (SELECT value FROM meta WHERE key = 'analyzer'), lower(hex(sha256(" ..
  Stamp.joined("key || ' ' || value", "meta", "key", "key IN ('analyzer', 'links_by')") .. " || char(10, 10) || " ..
  Stamp.joined("path || ' ' || sha256", "files", "path", "path GLOB '*.tl'") .. " || char(10, 10) || " ..
  Stamp.joined("file || ' ' || path || ' ' || kind || ' ' || origin || ' ' || source_hash", "derived",
    "file, path, origin") .. " || char(10, 10) || " ..
  Stamp.joined("path", "plan", "path") .. " || char(10, 10) || " ..
  Stamp.joined("source_hash", "parsed", "source_hash") .. " || char(10, 10) || " ..
  Stamp.joined("path || ' ' || kind || ' ' || sha256", "linked", "path") .. ")))"

--- The digest of [`rows_key_sql`] in `db`, or nil where it cannot be read or `db` names no analyzer.
local function rows_key(db: Database): string?
  local row, _ = db:one(rows_key_sql)
  if row == nil then return nil end
  local analyzer = row:as_text(1)
  if analyzer == nil or analyzer == "" then return nil end
  return row:text(2)
end

--- A context over the tree at `root` on disk that keeps each result in
--- `memo`, and gives one already kept without asking again; its
--- symbols are `symbols` and `member`'s.
local function remembering(root: string, memo: link_index.Memo,
                           symbols_of: function(string): {link_resolve.Symbol}?, string,
                           member_of: function(string, string): {link_resolve.Symbol}?, string):
    link_resolve.Context
  local disk = link_resolve.on_disk(root, symbols_of, member_of,
    function(): string? return nil end)
  local context: link_resolve.Context = {
    root = root,
    kind = function(path: string): string?
      if memo.kinds[path] == nil then
        memo.kinds[path] = disk.kind(path) or ""
      end
      local kind = memo.kinds[path]
      return if kind ~= "" then kind else nil end
    end,
    read = function(path: string): string?
      local kept = memo.reads[path]
      if kept ~= nil then return kept[1] end
      local contents = disk.read(path)
      memo.reads[path] = if contents ~= nil then { contents } else {} end
      return contents
    end,
    real = function(path: string): string?
      local kept = memo.reals[path]
      if kept ~= nil then return kept[1] end
      local resolved = disk.real(path)
      memo.reals[path] = if resolved ~= nil then { resolved } else {} end
      return resolved
    end,
    unbuilt = disk.unbuilt,
    symbols = symbols_of,
    member = member_of,
    -- A link that names nothing gives no row, and what its hint asked would keep no answer of a whole fill.
    unexplained = true,
  }
  return context
end

--- Nothing, for a name whose declaration in its file the parse did not
--- record: a reference's label.
local function nothing_declared(): link_text.Declared
  return { names = {}, aliases = {} }
end

--- What the file a link is in declares, as far as its target goes: the
--- name, when the file declares it, and the alias its first part is.
local function declared_for(raw: link_index.Raw): function(): link_text.Declared
  return function(): link_text.Declared
    local out: link_text.Declared = { names = {}, aliases = {} }
    local name = link_text.name_of(raw.target)
    if name ~= nil then
      local dotted = name:gsub(":", ".")
      if raw.own then
        out.names[dotted] = true
      end
      local first = dotted:match("^([%a_][%w_]*)%.")
      if first ~= nil and raw.alias ~= "" then
        out.aliases[first] = raw.alias
      end
    end
    return out
  end
end

--- The name a reference's code-span label gives (`` [`x`] `` with a
--- definition of `` `x` ``), which decides what it names as a
--- shortcut's would; nil for any other link.
local function label_of(raw: link_index.Raw): string?
  if raw.form ~= "reference" or raw.target:match("^%a[%w+.-]*:") ~= nil then
    return nil
  end
  return link_text.shortcut_target(raw.text)
end

--- `memo`'s results and the links of `rows` in no module as one hash,
--- each path from `root`, so the same tree gives the same digest
--- wherever it is checked out.
local function digest_of(root: string, memo: link_index.Memo, rows: {link_index.Raw},
                         library: string?): string
  local function from_root(path: string): string
    if path == root then return "." end
    if String.starts_with(path, root .. "/") then return path:sub(#root + 2) end
    return path
  end
  local real_root = root
  local kept_root = memo.reals[root]
  if kept_root ~= nil then real_root = kept_root[1] or root end
  local lines: mut {string} = {}
  for _, raw in ipairs(rows) do
    if raw.from_module == "" then
      lines[#lines + 1] = table.concat({ "link", raw.from_file, tostring(raw.line),
        tostring(raw.column), raw.form, raw.source, raw.text, raw.target,
        if raw.own then "own" else "-" end }, " ")
    end
  end
  for path, kind in pairs(memo.kinds) do
    lines[#lines + 1] = "kind " .. from_root(path) .. " " .. kind
  end
  for path, answer in pairs(memo.reals) do
    local real = answer[1]
    -- Only whether a path stays inside the root decides a link.
    local inside = real ~= nil and (real == real_root or String.starts_with(real, real_root .. "/"))
    lines[#lines + 1] = "real " .. from_root(path) .. " " .. (if inside then "in" else "out" end)
  end
  for path, answer in pairs(memo.reads) do
    local read = answer[1]
    local said = "-"
    if read ~= nil then
      local anchors: mut {string} = {}
      for anchor in pairs(link_resolve.anchors(read)) do
        anchors[#anchors + 1] = anchor
      end
      table.sort(anchors)
      said = Hash.hex_sha256(table.concat(anchors, "\n"))
    end
    lines[#lines + 1] = "read " .. from_root(path) .. " " .. said
  end
  if library ~= nil then
    lines[#lines + 1] = "library " .. library
  end
  table.sort(lines)
  return Hash.hex_sha256(table.concat(lines, "\n"))
end

--- What a resolution of `rows` under the code `code` is a function of beside
--- the disk's results: the rows themselves, the root they are resolved
--- from, and the code that resolves them. Where in its file a module's
--- link is resolves nothing, so its line and column are left out, and an
--- edit that only moves lines keeps the results; a link of a file that is
--- no module keeps them, since [`digest_of`] signs them.
local function memo_fingerprint(code: string, root: string, rows: {link_index.Raw}): string
  local parts: mut {string} = {}
  for _, raw in ipairs(rows) do
    local at = if raw.from_module == "" then tostring(raw.line) .. "\0" .. tostring(raw.column) else "" end
    parts[#parts + 1] = table.concat({ raw.from_module, raw.from_file, at, raw.form, raw.source, raw.text, raw.target,
      if raw.own then "1" else "0" end, raw.alias }, "\0")
  end
  table.sort(parts)
  table.insert(parts, 1, root)
  table.insert(parts, 1, code)
  table.insert(parts, 1, "link-memo-3")
  return Hash.hex_sha256(table.concat(parts, "\n"))
end

--- What a row of `link_answers` says the disk gave: `value` where it
--- gave one, nil where it did not.
local function kept_answer(found: boolean, value: string): string?
  if found then return value end
  return nil
end

--- What a directory holds, read once to answer for every path in it that an earlier call found nothing at.
local record Listing
  --- Whether it is no directory now, so nothing is under it.
  gone: boolean
  --- The names in it, each in lower case, since a disk may find a file by another case of its name. Nil where it
  --- cannot be listed, or holds a name that is not ASCII, which a disk may find by yet other spellings.
  names?: {string:boolean}
  --- The digest of the names as listed, where there are `names`.
  digest?: string
  --- Whether it lists what the digest it was asked with was of; it has neither of the above then.
  same: boolean
end

local function listing_of(directory: string, last?: string): Listing
  local status, _ = Fs.status(directory)
  if status == nil then return { gone = false, same = false } end
  if not status.is_dir then return { gone = true, same = false } end
  local entries, _ = Fs.list(directory)
  if entries == nil then return { gone = false, same = false } end
  -- No name holds a slash.
  local digest = Hash.hex_sha256(table.concat(entries, "/"))
  if digest == last then return { gone = false, same = true } end
  local names: mut {string:boolean} = {}
  for _, name in ipairs(entries) do
    if name:find("[\128-\255]") ~= nil then return { gone = false, same = false } end
    names[name:lower()] = true
  end
  return { gone = false, names = names, digest = digest, same = false }
end

--- The directory and the name of `path` where the listing of the one can say that nothing is at the other: false for a
--- name that is not one entry's, or is not ASCII.
local function listable(path: string): string | false, string
  local directory, name = path:match("^(/.*)/([^/]+)$")
  if directory == nil or name == nil or name == "." or name == ".." or name:find("[\128-\255%z\n]") ~= nil then
    return false, ""
  end
  return directory, name
end

--- Whether nothing is, now, at any of `names` (a line each) in `directory`, where an earlier call found nothing. Most
--- of what a tree's links ask of the disk is a name that is no file's, a shortcut's looked for in the directory of the
--- file that holds it and in the root, so a listing of each directory answers for thousands of stats. It says so only
--- of a name no entry has in any case; any other is looked at. `last` is the digest of the last listing that held none
--- of `names` in any case ([`none_listed`]): where the directory lists the same, no name is compared.
local function still_absent(directory: string, names: string, last?: string): boolean
  local listing = listing_of(directory, last)
  if listing.gone or listing.same then return true end
  local entries = listing.names
  for name in names:gmatch("[^\n]+") do
    if entries == nil or entries[name:lower()] ~= nil then
      local st, _ = Fs.stat(directory .. "/" .. name)
      if st ~= nil then return false end
    end
  end
  return true
end

--- The digest of what `directory` lists now where that holds none of `names` in any case, for [`still_absent`]; nil
--- otherwise. It compares the names with the listing it digests, since a file may have come since each was looked for.
local function none_listed(directory: string, names: {string}): string?
  local listing = listing_of(directory)
  local entries = listing.names
  if entries == nil then return nil end
  for _, name in ipairs(names) do
    if entries[name:lower()] ~= nil then return nil end
  end
  return listing.digest
end

--- The memo an earlier [`link_index.pending`] kept under `fingerprint`, and
--- whether a link asked for a symbol, when the disk still says of each
--- question it holds what it did: a path's kind, a path's real path, a
--- file's text, each asked again. The resolution is a function of the rows
--- and these results alone, so one that is given the same results for the
--- same questions asks the same ones in turn and makes the same memo:
--- nothing a file's mtime or size could miss is trusted. Nil where none
--- is kept, it is another's, or the disk says otherwise of any question.
--- With them, the digest of those results and the links ([`digest_of`])
--- the call that kept them made, and what it signed in ([`link_index.Pending`]'s
--- `digest`): it is a function of the rows, the results and that, which is
--- all `recalled` has found the same. Where `unread`, the caller wants the digest alone, and the memo lacks the
--- paths nothing was at.
local function recalled(db: Database, fingerprint: string, unread?: boolean): link_index.Memo?, boolean, string?, string
  local kept, _ = db:rows(
    "SELECT kind, path, value, found FROM link_answers ORDER BY kind, path")
  if kept == nil then return nil, false, nil, "" end
  local memo: link_index.Memo = { kinds = {}, reads = {}, reals = {} }
  local matched, asked = false, false
  local kept_digest: string? = nil
  local kept_signed = ""
  -- The digest of each directory's listing, whose rows ("a listing") come before the names ("absent").
  local listed: mut {string:string} = {}
  for _, row in ipairs(kept) do
    local what, path, value, found = row:text(1), row:text(2), row:text(3), row:integer(4) == 1
    if what == "fingerprint" then
      if value ~= fingerprint then return nil, false, nil, "" end
      matched = true
    elseif what == "asked" then
      asked = value == "1"
    elseif what == "digest" then
      kept_signed, kept_digest = path, value
    elseif what == "code" or what == "root" or what == "rows" then
      -- What the fingerprint is of, which [`recorded_digest`] reads to ask again.
    elseif what == "kind" then
      local st, _ = Fs.stat(path)
      if (if st == nil then "" else (if st.kind == "dir" then "dir" else "file" end) end) ~= value then
        return nil, false, nil, ""
      end
      memo.kinds[path] = value
    elseif what == "a listing" then
      listed[path] = value
    elseif what == "absent" then
      if not still_absent(path, value, listed[path]) then return nil, false, nil, "" end
      if unread ~= true then
        for name in value:gmatch("[^\n]+") do
          memo.kinds[path .. "/" .. name] = ""
        end
      end
    elseif what == "real" then
      local now, _ = Fs.absolute(path)
      if now ~= kept_answer(found, value) then return nil, false, nil, "" end
      memo.reals[path] = if found then { value } else {} end
    elseif what == "read" then
      local now, _ = Fs.read(path)
      if now ~= kept_answer(found, value) then return nil, false, nil, "" end
      memo.reads[path] = if found then { value } else {} end
    else
      return nil, false, nil, ""
    end
  end
  if not matched then return nil, false, nil, "" end
  return memo, asked, kept_digest, kept_signed
end

--- Keeps `memo` under `fingerprint` for [`recalled`], in the working
--- transaction, replacing any other. A failure to keep it costs a later
--- call its resolution and nothing else.
local function remember(db: Database, fingerprint: string, code: string, root: string, memo: link_index.Memo,
                        asked: boolean, signed: string, digest: string, rows_key_now: string)
  local prepared, _ = db:prepare(
    "INSERT INTO link_answers (kind, path, value, found) VALUES (?1, ?2, ?3, ?4)")
  if prepared == nil then return end
  local put: Sqlite.Statement = prepared
  local function add(what: string, path: string, value: string?)
    local _, _ = put:run({ what, path, value or "", value ~= nil })
  end
  local cleared, _ = db:exec("DELETE FROM link_answers")
  if cleared then
    add("fingerprint", "", fingerprint)
    add("asked", "", if asked then "1" else "0" end)
    add("digest", signed, digest)
    add("code", "", code)
    add("root", "", root)
    add("rows", "", rows_key_now)
    -- The paths nothing was at, by their directory, for [`still_absent`].
    local absent: mut {string: mut {string}} = {}
    for path, kind in pairs(memo.kinds) do
      local directory: string | false = false
      local name = ""
      if kind == "" then directory, name = listable(path) end
      if directory == false then
        add("kind", path, kind)
      else
        local names = absent[directory] or {}
        names[#names + 1] = name
        absent[directory] = names
      end
    end
    for directory, names in pairs(absent) do
      table.sort(names)
      add("absent", directory, table.concat(names, "\n"))
      local listed = none_listed(directory, names)
      if listed ~= nil then add("a listing", directory, listed) end
    end
    for path, answer in pairs(memo.reals) do
      add("real", path, answer[1])
    end
    for path, answer in pairs(memo.reads) do
      add("read", path, answer[1])
    end
  end
  put:close()
end

--- The rows of [`raw_links`] in `db`, or nil and why.
local function raw_rows(db: Database): {link_index.Raw}?, string
  local found, trouble = db:rows(raw_links)
  if found == nil then
    return nil, tostring(trouble)
  end
  local rows: mut {link_index.Raw} = {}
  for _, row in ipairs(found) do
    rows[#rows + 1] = {
      from_module = row:text(1), from_file = row:text(2),
      line = row:integer(3), column = row:integer(4),
      form = row:text(5), source = row:text(6), text = row:text(7), target = row:text(8),
      own = row:integer(9) == 1, alias = row:text(10),
    }
  end
  return rows, ""
end

--- The links the parse recorded in `db`'s planned modules and the stage
--- in its files that are none, resolved as far as the tree at `root`
--- goes, with a digest of what it said; `library` is what they may name
--- beside `db`'s own symbols, nil for none. `code` names the code that
--- resolves them, the writer's identity ([`internal.build.identity`]): given, the
--- disk's results are kept in `link_answers` and, where the disk still gives
--- every one, not worked out again ([`recalled`]).
function link_index.pending(db: Database, root: string,
                            library: link_index.Library?, code?: string): link_index.Pending?, string
  local absolute, _ = Fs.absolute(root)
  root = absolute or root
  local rows, trouble = raw_rows(db)
  if rows == nil then
    return nil, trouble
  end
  local fingerprint: string? = nil
  if code ~= nil then fingerprint = memo_fingerprint(code, root, rows) end
  local recalled_memo: link_index.Memo? = nil
  local recalled_asked = false
  local kept_digest: string? = nil
  local kept_signed = ""
  if fingerprint ~= nil then
    recalled_memo, recalled_asked, kept_digest, kept_signed = recalled(db, fingerprint)
  end
  local memo: link_index.Memo = recalled_memo or { kinds = {}, reads = {}, reals = {} }
  -- No symbol is known yet: every name reads as naming none.
  local unknown = "no symbols until the projection's docs are in"
  -- A link that asks for none reads nothing of the library.
  local library_asked: boolean = recalled_asked
  local function none(_: string): {link_resolve.Symbol}?, string
    library_asked = true
    return nil, unknown
  end
  local function no_member(_: string, _: string): {link_resolve.Symbol}?, string
    library_asked = true
    return nil, unknown
  end
  if recalled_memo == nil then
    local resolver = link_resolve.resolver(remembering(root, memo, none, no_member))
    for _, raw in ipairs(rows) do
      local from = root .. "/" .. raw.from_file
      local _, _ = link_resolve.resolve(resolver, from, raw.target, declared_for(raw), raw.form ~= "shortcut")
      local label = label_of(raw)
      if label ~= nil then
        local _, _ = link_resolve.resolve(resolver, from, label, nothing_declared, false)
      end
    end
  end
  local signed = if library ~= nil and library_asked then library.identity else nil end
  local digest: string
  if recalled_memo ~= nil and kept_digest ~= nil and kept_signed == (signed or "") then
    digest = kept_digest
  else
    digest = digest_of(root, memo, rows, signed)
    if fingerprint ~= nil then
      if recalled_memo == nil then
        remember(db, fingerprint, assert(code), root, memo, library_asked, signed or "", digest,
          rows_key(db) or "")
      else
        -- Results kept before the digest was, or by a call that signed another library in.
        local _, _ = db:run("DELETE FROM link_answers WHERE kind = 'digest'")
        local _, _ = db:run("INSERT INTO link_answers (kind, path, value, found) VALUES ('digest', ?1, ?2, 1)",
          { text(signed or ""), text(digest) })
      end
    end
  end
  if recalled_memo ~= nil then
    -- The fingerprint leaves a module link's line out, and holds nothing of an edit that touches no link, so rows
    -- under another key recall the memo; the key it records moves with them, or [`recorded_digest`] would miss and
    -- each later call read every link again.
    local _, _ = db:run("UPDATE link_answers SET value = ?1 WHERE kind = 'rows' AND value <> ?1", { text(rows_key(db) or "") })
  end
  return { root = root, rows = rows, memo = memo, library = if library_asked then library else nil end,
    digest = digest, remembered = recalled_memo ~= nil, fingerprint = fingerprint,
    resolved_by = if code ~= nil then Hash.hex_sha256("link-code-1\n" .. code .. "\n" .. root) else nil end }, ""
end

--- The digest the last [`link_index.pending`] that named code kept in `db` ([`remember`]), where it holds for the rows
--- `db` has now under that code, every result of the disk is still the same ([`recalled`]), and it signed in what
--- `library` would: what that call would find again, asked nothing more. Nil where any is not so. It writes nothing.
local function recorded_digest(db: Database, root: string, library: link_index.Library?): string?
  local kept_rows, _ = db:rows("SELECT kind, value FROM link_answers WHERE kind IN ('fingerprint', 'root', 'rows')")
  if kept_rows == nil then return nil end
  local kept: mut {string: string} = {}
  for _, row in ipairs(kept_rows) do
    kept[row:text(1)] = row:text(2)
  end
  -- The rows and the root the fingerprint was made of, the same now: the fingerprint is what it would be.
  local fingerprint = kept["fingerprint"]
  local kept_key = kept["rows"]
  if fingerprint == nil or kept["root"] ~= root or kept_key == nil or kept_key == "" or kept_key ~= rows_key(db) then
    return nil
  end
  local memo, asked, kept_digest, kept_signed = recalled(db, fingerprint, true)
  if memo == nil or kept_digest == nil then return nil end
  local signed = if library ~= nil and asked then library.identity else "" end
  if kept_signed ~= signed then return nil end
  return kept_digest
end

--- The digest [`link_index.pending`] finds of the links of `db` in the tree at `root`, naming `library` beside its
--- own symbols: the one the last call that named code kept ([`recorded_digest`]) where it holds, so a run of a tree
--- a build just wrote asks the disk only what that build's links read. Nil and why where `db` cannot say.
function link_index.digest(db: Database, root: string, library: link_index.Library?): string?, string
  local absolute, _ = Fs.absolute(root)
  local recorded = recorded_digest(db, absolute or root, library)
  if recorded ~= nil then
    return recorded, ""
  end
  local pending, trouble = link_index.pending(db, root, library)
  if pending == nil then
    return nil, trouble
  end
  return pending.digest, ""
end

--- Adds to `out` the `docs` of the database under `qualifier`, with
--- each module it covers ([`symbols.owned_modules`]) set in `held`.
--- `database` tells its rows from another's.
local function add_docs(out: symbol_index.Index, db: Database, qualifier: string, database: integer,
                        held: mut {string: boolean}): boolean, string
  local modules, modules_trouble = db:rows(symbols.owned_modules(qualifier))
  if modules == nil then
    return false, tostring(modules_trouble)
  end
  for _, row in ipairs(modules) do
    symbol_index.module(out, row:text(1))
    held[row:text(1)] = true
  end
  local rows, trouble = db:rows(
    "SELECT module, symbol, source_symbol, file, kind, signature, exported, id FROM " ..
      qualifier .. "docs ORDER BY module, exported DESC, id")
  if rows == nil then
    return false, tostring(trouble)
  end
  for _, row in ipairs(rows) do
    symbol_index.add(out, { module = row:text(1), symbol = row:text(2), source_symbol = row:text(3),
      file = row:text(4), kind = row:text(5), signature = row:text(6), exported = row:integer(7) == 1,
      shown = true, database = database, id = row:integer(8) })
  end
  local bound, bound_trouble = symbol_index.add_bound(out, db, qualifier)
  if not bound then return false, tostring(bound_trouble) end
  return true, ""
end

--- Adds to `index` the rows of `library`'s databases that `cosmic docs`
--- shows a project, each module taken from the first that holds it
--- and none the projection holds (`held`), as [`docs.view`] owns them
--- ([`symbols.owned_modules`]) and [`internal.build.links`] reads them for
--- `cosmic fix`.
local function add_library(index: symbol_index.Index, held: {string: boolean},
                           library: link_index.Library): boolean, string
  local open = library.databases
  local databases: {Sqlite.Handle}? = {}
  local trouble = ""
  if open ~= nil then databases, trouble = open() end
  if databases == nil then
    return false, trouble
  end
  local owners: mut {string: integer} = {}
  for at, db in ipairs(databases) do
    local database = at + 1
    local modules, modules_trouble = db:rows(symbols.owned_modules(""))
    if modules == nil then
      return false, tostring(modules_trouble)
    end
    for _, row in ipairs(modules) do
      if held[row:text(1)] ~= true and owners[row:text(1)] == nil then
        owners[row:text(1)] = database
        symbol_index.module(index, row:text(1))
      end
    end
    local rows, rows_trouble = db:rows(
      "SELECT d.module, d.symbol, d.source_symbol, d.file, d.kind, d.signature, d.exported, " ..
        "d.id, " .. symbols.shown_docs("d", true) .. " FROM docs d ORDER BY d.module, d.id")
    if rows == nil then
      return false, tostring(rows_trouble)
    end
    for _, row in ipairs(rows) do
      symbol_index.add(index, { module = row:text(1), symbol = row:text(2), source_symbol = row:text(3),
        file = row:text(4), kind = row:text(5), signature = row:text(6), exported = row:integer(7) == 1,
        shown = row:as_text(9) == "1" and owners[row:text(1)] == database, database = database,
        id = row:integer(8) })
    end
    local bound, bound_trouble = symbol_index.add_bound(index, db, "")
    if not bound then
      return false, tostring(bound_trouble)
    end
  end
  return true, ""
end

--- What one link names, where it names one thing a `links` row can say:
--- a symbol, a file or an anchor.
local record Answer
  kind: string
  module: string
  symbol: string
  path: string
  anchor: string
end

--- A function that resolves one of `pending`'s links against the `docs` of
--- the projection under `qualifier`, and of the database under `beside`
--- where that is given: its [`Answer`], false where it names
--- no one thing, or nil and why. The symbols are read the first time a
--- link is resolved, so a fill that resolves none reads none.
local function resolving(db: Database, pending: link_index.Pending,
                         qualifier: string, beside?: string): function(link_index.Raw): (Answer | boolean) | (nil, string)
  local held: mut {string: boolean} = {}
  local index: symbol_index.Index = symbol_index.new()
  local resolver: link_resolve.Resolver? = nil
  -- The library is read the first time a link the projection's own
  -- symbols do not settle asks for one.
  local waiting: mut {link_index.Library} = {}
  local library = pending.library
  if library ~= nil then waiting[1] = library end
  local function ready(): boolean, string
    local adding = table.remove(waiting)
    if adding == nil then
      return true, ""
    end
    return add_library(index, held, adding)
  end
  -- A member of a module the projection holds is one of its own rows
  -- ([`symbol_index.member`] reads only the owner's), unless it is found
  -- through a type an alias stands for, which may be the library's: so
  -- only a member the projection alone does not find reads it.
  local function member_of(module: string, name: string): {link_resolve.Symbol}?, string
    if held[module] == true then
      local own = symbol_index.member(index, module, name)
      if #own > 0 then
        return own, ""
      end
    end
    local ok, trouble = ready()
    if not ok then
      return nil, trouble
    end
    return symbol_index.member(index, module, name), ""
  end
  -- A name in full that starts with a module the projection holds,
  -- and which names a symbol of the projection's, is taken as that:
  -- the library's modules are cosmic's, which no project holds, and a
  -- name in full is meant before a symbol spelled with the same last
  -- names (`X.other.fn` beside the project's `other.fn`).
  local function symbols_of(query: string): {link_resolve.Symbol}?, string
    local ours = false
    for at in query:gmatch("()[.:]") do
      ours = ours or held[query:sub(1, at - 1)] == true
    end
    if ours then
      local own = symbol_index.named(index, query)
      if #own > 0 then
        return own, ""
      end
    end
    local ok, trouble = ready()
    if not ok then
      return nil, trouble
    end
    return symbol_index.named(index, query), ""
  end
  local root = pending.root
  return function(raw: link_index.Raw): (Answer | boolean) | (nil, string)
    if resolver == nil then
      local indexed, index_trouble = add_docs(index, db, qualifier, 1, held)
      -- The library's databases are numbered from 2.
      if indexed and beside ~= nil then
        indexed, index_trouble = add_docs(index, db, beside, 0, held)
      end
      if not indexed then
        return nil, index_trouble
      end
      resolver = link_resolve.resolver(remembering(root, pending.memo, symbols_of, member_of))
    end
    local using = assert(resolver)
    local from = root .. "/" .. raw.from_file
    local target, _ = link_resolve.resolve(using, from, raw.target, declared_for(raw),
      raw.form ~= "shortcut")
    -- A code-span label names its symbol when the definition names the
    -- file that declares it, as [`internal.build.links`] checks.
    local label = label_of(raw)
    if label ~= nil and target ~= nil and target.kind == "file" then
      local named, _ = link_resolve.resolve(using, from, label, nothing_declared, false)
      if named ~= nil and named.kind == "symbol" and named.file == target.path then
        target = named
      end
    end
    local trouble = using.trouble
    if trouble ~= nil then
      return nil, trouble
    end
    if target == nil then
      return false
    end
    local kind, module, symbol = target.kind, target.module, target.symbol
    if kind == "declared" and raw.from_module ~= "" then
      -- A name the file declares is a symbol of its own module when
      -- that module documents it (a parameter or a block's local is not).
      local own, own_trouble = member_of(raw.from_module, target.name)
      if own == nil then
        return nil, own_trouble
      end
      if #own == 1 then
        kind, module, symbol = "symbol", own[1].module, own[1].symbol
      end
    end
    if kind == "symbol" or kind == "file" or kind == "anchor" then
      return { kind = kind, module = module, symbol = symbol, path = target.path, anchor = target.anchor }
    end
    return false
  end
end

--- The row of `links` for `raw`, which names `answer`.
local function row_of(raw: link_index.Raw, answer: Answer): link_index.Row
  return { module = answer.module, symbol = answer.symbol, path = answer.path, anchor = answer.anchor,
    from_file = raw.from_file, line = raw.line, column = raw.column, from_module = raw.from_module,
    kind = answer.kind, form = raw.form, source = raw.source, text = raw.text }
end

--- Writes `rows` to the projection's `links` under `qualifier`, in key order.
local function write_rows(db: Database, rows: mut {link_index.Row}, qualifier: string): boolean, string
  table.sort(rows, function(a: link_index.Row, b: link_index.Row): boolean
    if a.module ~= b.module then return a.module < b.module end
    if a.symbol ~= b.symbol then return a.symbol < b.symbol end
    if a.path ~= b.path then return a.path < b.path end
    if a.anchor ~= b.anchor then return a.anchor < b.anchor end
    if a.from_file ~= b.from_file then return a.from_file < b.from_file end
    if a.line ~= b.line then return a.line < b.line end
    return a.column < b.column
  end)
  local prepared, prepare_trouble = db:prepare(
    "INSERT INTO " .. qualifier .. "links (module, symbol, path, anchor, from_file, line, " ..
      "column, from_module, kind, form, source, text) " ..
      "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)")
  if prepared == nil then
    return false, tostring(prepare_trouble)
  end
  local put: Sqlite.Statement = prepared
  for _, row in ipairs(rows) do
    local ok, trouble = put:run({ text(row.module), text(row.symbol), text(row.path), text(row.anchor),
      text(row.from_file), { integer = row.line }, { integer = row.column },
      text(row.from_module), text(row.kind), text(row.form), text(row.source),
      text(row.text) })
    if not ok then
      put:close()
      return false, tostring(trouble)
    end
  end
  put:close()
  return true, ""
end

--- Everything about a link that decides what it names, as one key: not
--- where in its file it is.
local function link_key(raw: link_index.Raw): string
  return Hash.hex_sha256(table.concat({ raw.from_module, raw.from_file, raw.form, raw.source, raw.text,
    raw.target, if raw.own then "1" else "0" end, raw.alias }, "\0"))
end

--- One digest of everything [`resolving`] reads of the projection
--- under `qualifier` to know which symbols there are: the modules and
--- declarations that stand for a name, each doc row's names, kind and
--- signature (not its text or line, which no link reads), and the names
--- each module binds. Quoted by type as [`internal.build.closure_store`] quotes a row, so
--- no two rows spell one line.
local function symbols_digest(db: Database, qualifier: string): string?
  local function quoted(columns: {string}): string
    local out: mut {string} = {}
    for i, column in ipairs(columns) do
      out[i] = "typeof(" .. column .. ") || ':' || quote(CASE WHEN typeof(" .. column ..
        ") = 'text' THEN CAST(" .. column .. " AS BLOB) ELSE " .. column .. " END)"
    end
    return table.concat(out, " || ',' || ")
  end
  local function digest(columns: {string}, from: string, order: string): string
    return "coalesce((SELECT lower(hex(sha256(group_concat(" .. quoted(columns) ..
      ", char(10) ORDER BY " .. order .. ")))) FROM " .. qualifier .. from .. "), '')"
  end
  local rows, _ = db:rows("SELECT " .. table.concat({
    digest({ "path" }, "modules", "path"),
    digest({ "path" }, "decls", "path"),
    digest({ "module", "symbol", "source_symbol", "file", "kind", "signature", "exported", "id" },
      "docs", "id"),
    digest({ "path", "name", "requires" }, "bound", "path, name"),
  }, ", "))
  local row: Sqlite.Row? = nil
  if rows ~= nil then row = rows[1] end
  if row == nil then return nil end
  return Hash.hex_sha256(table.concat({ "link-fill-1", row:text(1), row:text(2),
    row:text(3), row:text(4) }, "\n"))
end

--- How many results `memo` holds, which only grows.
local function answers(memo: link_index.Memo): integer
  local n = 0
  for _ in pairs(memo.kinds) do
    n = n + 1
  end
  for _ in pairs(memo.reads) do
    n = n + 1
  end
  for _ in pairs(memo.reals) do
    n = n + 1
  end
  return n
end

--- Resolves `pending`'s links against the `docs` of the projection
--- under `qualifier` (`"out."`) and writes those that name one thing to
--- its `links`, in key order.
---
--- What one link names is a function of the link (not of where in its
--- file it is: [`link_key`]), the code and the disk's results `pending`
--- holds, the library's docs, and the symbols the projection documents
--- ([`symbols_digest`]) alone, so the answers of the last fill are kept in
--- the working database under a fingerprint of all but the links and
--- taken where it is the same: an edit that adds, drops or renames no
--- symbol resolves only the links it added, and one that moves lines
--- resolves none. Answers are kept only of a fill that asked the disk
--- nothing `pending` had not.
function link_index.fill(db: Database, pending: link_index.Pending,
                         qualifier: string): boolean, string
  local fingerprint: string? = nil
  local resolved_by = pending.resolved_by
  if resolved_by ~= nil then
    local symbols_key = symbols_digest(db, qualifier)
    local library = pending.library
    local library_named = "-"
    if library ~= nil then library_named = library.identity end
    if symbols_key ~= nil then
      fingerprint = Hash.hex_sha256(table.concat({ "link-fill-key-2", resolved_by,
        pending.digest, symbols_key, library_named }, "\n"))
    end
  end
  local kept: mut {string: Answer | boolean} = {}
  if fingerprint ~= nil then
    local held, _ = db:rows("SELECT 1 FROM link_fill WHERE fingerprint = ?1", { text(fingerprint) })
    if held ~= nil and held[1] ~= nil then
      local answers_kept, _ = db:rows("SELECT link, kind, module, symbol, path, anchor FROM link_fill_answers")
      for _, row in ipairs(answers_kept or {}) do
        local kind = row:text(2)
        if kind == "" then
          kept[row:text(1)] = false
        else
          kept[row:text(1)] = { kind = kind, module = row:text(3), symbol = row:text(4), path = row:text(5),
            anchor = row:text(6) }
        end
      end
    end
  end
  local before = answers(pending.memo)
  local resolve = resolving(db, pending, qualifier)
  local now: mut {string: Answer | boolean} = {}
  local fresh = 0
  local rows: mut {link_index.Row} = {}
  for _, raw in ipairs(pending.rows) do
    local key = link_key(raw)
    local answer = now[key]
    if answer == nil then
      answer = kept[key]
      if answer == nil then
        local got, trouble = resolve(raw)
        if got == nil then return false, trouble end
        answer = got
        fresh = fresh + 1
      end
      now[key] = answer
    end
    if answer is Answer then
      rows[#rows + 1] = row_of(raw, answer)
    end
  end
  local written, write_trouble = write_rows(db, rows, qualifier)
  if not written then return false, write_trouble end
  local stale = false
  for key in pairs(kept) do
    if now[key] == nil then
      stale = true
      break
    end
  end
  if fingerprint ~= nil and (fresh > 0 or stale or next(kept) == nil) and answers(pending.memo) == before then
    local _, _ = db:exec("DELETE FROM link_fill")
    local _, _ = db:exec("DELETE FROM link_fill_answers")
    local prepared, _ = db:prepare("INSERT INTO link_fill_answers (link, kind, module, symbol, path, anchor) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6)")
    if prepared ~= nil then
      local put: Sqlite.Statement = prepared
      for key, answer in pairs(now) do
        if answer is Answer then
          local _, _ = put:run({ key, answer.kind, answer.module, answer.symbol, answer.path, answer.anchor })
        else
          local _, _ = put:run({ key, "", "", "", "", "" })
        end
      end
      put:close()
      local _, _ = db:run("INSERT INTO link_fill (fingerprint) VALUES (?1)", { text(fingerprint) })
    end
  end
  return true, ""
end

--- Writes to the `links` of the database under `kept` each of `pending`'s links that names a symbol of a module whose
--- rows that database holds, and the projection under `qualifier` lacks ([`internal.build.left_rows`]). Only a link
--- that the projection takes for no symbol can: one it does not resolve, and one to the file of such a module, whose
--- label may name a symbol of it. One that names a symbol of each stays the projection's. A link that such a
--- module makes is among its own rows.
function link_index.fill_kept(db: Database, pending: link_index.Pending, qualifier: string,
                              kept: string): boolean, string
  local modules, modules_trouble = db:rows("SELECT path, file FROM " .. kept .. "modules")
  if modules == nil then return false, tostring(modules_trouble) end
  if #modules == 0 then return true, "" end
  local lacking: mut {string: boolean} = {}
  local files: mut {string: boolean} = {}
  for _, row in ipairs(modules) do
    lacking[row:text(1)] = true
    files[row:text(2)] = true
  end
  local found, trouble = db:rows("SELECT from_file, line, column, kind, path FROM " .. qualifier .. "links")
  if found == nil then return false, tostring(trouble) end
  local function place(file: string, line: integer, column: integer): string
    return file .. "\0" .. tostring(line) .. "\0" .. tostring(column)
  end
  local settled: mut {string: boolean} = {}
  for _, row in ipairs(found) do
    if row:text(4) ~= "file" or files[row:text(5)] ~= true then
      settled[place(row:text(1), row:integer(2), row:integer(3))] = true
    end
  end
  local resolve = resolving(db, pending, qualifier, kept)
  local rows: mut {link_index.Row} = {}
  for _, raw in ipairs(pending.rows) do
    if lacking[raw.from_module] ~= true and settled[place(raw.from_file, raw.line, raw.column)] ~= true then
      local answer, why = resolve(raw)
      if answer == nil then return false, why end
      if answer is Answer and answer.kind == "symbol" and lacking[answer.module] == true then
        rows[#rows + 1] = row_of(raw, answer)
      end
    end
  end
  return write_rows(db, rows, kept)
end

return link_index
