--- What `cosmic fix` keeps of laying out a Teal file it found laid out, so that a run over a tree does not format again
--- the files that have not changed.
---
--- A file's layout ([`internal.build.fix.format`]) is a function of its text, its dialect and the code that makes it: the
--- formatter and every module it loads, down to the lexer and the parser, and the core they run on. What is kept
--- is that this text, in this dialect, is laid out as it stands. It is kept in the check memo ([`internal.build.check_memo`])
--- under the SHA-256 of the bytecode of each of those modules and of the core's identity, so a change to any of them
--- misses and the formatter runs. A file the formatter changes or refuses is not kept: it is formatted again each
--- run, and a run that writes it keeps what it wrote as the next run's text.
---
--- A C file's layout ([`internal.build.c.layout`]) is kept the same way, under a kind and a salt of its own: the code
--- of [`internal.build.c`], whose `laid_out` lays a C file out, and what it loads ([`laid.begin_c`]).
---
--- A memo is an optimization and never required: where it cannot be opened, or the code that made a result cannot
--- be named, a file is formatted.
local Format = require("internal.build.fix.format")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local check_memo = require("internal.build.check_memo")
local fanout = require("internal.build.compile_fanout")
local type landed_base = require("internal.build.landed_base")

local record laid
  --- A run's use of the memo: its database, which is in a transaction until [`laid.finish`], and the salt its keys hold.
  record Kept
    memo: Sqlite.Handle
    salt: string
    --- The memo's kind: Teal's layouts or C's.
    kind: string
  end

  --- Begins a run over the memo in `db`, nil where it cannot or where the code cannot be named. A test gives the `salt`
  --- it keys by; otherwise it is the salt of the formatter: the core's identity and the bytecode of
  --- [`internal.build.fix.format`] and of everything it loads, so that a change to the layout, the equivalence, the lexer or the
  --- parser misses.
  begin: function(db: Sqlite.Handle, salt?: string): laid.Kept?
  --- [`internal.build.fix.format`]'s `format` of `source`, the contents of the file `name`, unless `kept` (nil for no memo)
  --- holds that it is laid out already: then the result is `source`. A result of the formatter itself that is `source` is kept, in
  --- the dialect of the name. `layout` is [`internal.build.fix.format`]'s seam, for a test: what a faulty layout gives is never kept.
  format: function(kept: laid.Kept?, source: string, name: string, layout?: Format.Layouter): Format.Result
  --- Whether `kept` holds that `source`, the contents of the file `name`, is laid out as it stands: a look-up, which
  --- formats nothing.
  known: function(kept: laid.Kept, source: string, name: string): boolean
  --- Begins a run over the memo of C layouts in `db`, as [`laid.begin`] does for Teal: the salt is that of
  --- [`internal.build.c`] and what it loads, the C layout among it, or the `salt` a test gives.
  begin_c: function(db: Sqlite.Handle, salt?: string): laid.Kept?
  --- `layout` of the C `source` (`internal.build.c`'s `laid_out`: the text laid out, or nil and why), unless `kept`, a
  --- run of [`laid.begin_c`] (nil for no memo), holds that it is laid out already: then the result is `source`. A result
  --- of `layout` that is `source` is kept.
  lay_out_c: function(kept: laid.Kept?, source: string, layout: function(string): (string?, string)): string?, string
  --- Ends the run: with `whole`, a run over every file, the results it did not use are dropped.
  finish: function(kept: laid.Kept, whole: boolean)
  --- Formats, in copies of this process ([`internal.build.compile_fanout`]), each of `files` whose result `kept` does not
  --- hold, and keeps those the formatter found laid out, so that the run's own [`laid.format`] of each is a look-up:
  --- the files of a tree are formatted one after another in one process otherwise, some 1400 of them in over two
  --- minutes where the formatter changed. `files` are pairs of a file's name and its text. A copy keeps the keys of
  --- the files it found laid out in a file of its own, and nothing else of a copy reaches the run: a file a copy did
  --- not settle, or settled as not laid out, the run formats itself. Returns how many files the copies settled.
  fan: function(kept: laid.Kept, files: {{string}}): integer
  --- Keeps, as laid out, each of `files` (pairs of a file's name and its text) that `kept` does not hold and that
  --- `landed` finds laid out where main's checks ran ([`internal.build.landed`]): the file holds the bytes it held there,
  --- and so does the code that lays it out. A name is the file's path from the root, and none is a file a run over the
  --- whole tree leaves unlaid. Asks nothing where fewer than [`fanout.least`] files are due: they are formatted in less
  --- time than it takes to ask. Returns how many files it settled.
  settle: function(kept: laid.Kept, files: {{string}}, landed: function(): landed_base.Base?): integer
end

local KIND <const> = "laid"
local KIND_C <const> = "laid-c"

--- The modules whose closure is the code that lays out a file: a Teal file, and a C file.
local MODULES <const>: {string} = { "internal.build.fix.format" }
local MODULES_C <const>: {string} = { "internal.build.c" }

--- Changes when what is kept would mean something else.
local VERSION <const> = "laid 4"
local VERSION_C <const> = "laid-c 1"

--- The salt of a layout: its `version`, the core's identity (the lexer and what the modules do run on it: its image on
--- CI, its declarations elsewhere, as [`check_memo.core_name`] names it) and the bytecode of `modules` ([`MODULES`] or
--- [`MODULES_C`]) and of everything they load. Nil where any of it cannot be named.
local function salt(version: string, modules: {string}): string?
  local parts: mut {string} = { version }
  local identity = check_memo.core_name(function(): string?
    return Store.meta("host_image")
  end)
  if identity == nil then
    return nil
  end
  parts[#parts + 1] = identity
  local every: mut {string} = {}
  local listed, _ = pcall(function(): string
    for _, name in ipairs(Store.closure(modules)) do
      every[#every + 1] = name
    end
    return ""
  end)
  if not listed then
    return nil
  end
  for _, name in ipairs(every) do
    local bytes, _ = Store.bytecode(name)
    if bytes == nil then
      return nil
    end
    parts[#parts + 1] = name .. "=" .. Hash.hex_sha256(bytes)
  end
  return Hash.hex_sha256(table.concat(parts, "\0"))
end

--- A run over the memo of `kind` in `db`, keyed by `keyed`; nil where there is no salt or the memo cannot be prepared.
local function begun(db: Sqlite.Handle, keyed: string?, kind: string): laid.Kept?
  if keyed == nil then
    return nil
  end
  local prepared, _ = check_memo.prepare(db, kind)
  if not prepared then
    return nil
  end
  return { memo = db, salt = keyed, kind = kind }
end

function laid.begin(db: Sqlite.Handle, given?: string): laid.Kept?
  return begun(db, given or salt(VERSION, MODULES), KIND)
end

function laid.begin_c(db: Sqlite.Handle, given?: string): laid.Kept?
  return begun(db, given or salt(VERSION_C, MODULES_C), KIND_C)
end

function laid.lay_out_c(kept: laid.Kept?, source: string, layout: function(string): (string?, string)): string?, string
  local key = if kept == nil then "" else check_memo.key(kept.salt, "c", source) end
  if kept ~= nil and check_memo.get(kept.memo, kept.kind, key) == "U" then
    return source, ""
  end
  local out, trouble = layout(source)
  if out == nil then
    return nil, trouble
  end
  if kept ~= nil and out == source then
    check_memo.put(kept.memo, kept.kind, key, "U")
  end
  return out, ""
end

function laid.known(kept: laid.Kept, source: string, name: string): boolean
  return check_memo.get(kept.memo, kept.kind, check_memo.key(kept.salt, Format.dialect_of(name), source)) == "U"
end

function laid.format(kept: laid.Kept?, source: string, name: string, layout?: Format.Layouter): Format.Result
  local dialect = Format.dialect_of(name)
  local key = if kept == nil then "" else check_memo.key(kept.salt, dialect, source) end
  if kept ~= nil and check_memo.get(kept.memo, kept.kind, key) == "U" then
    return { text = source, why = "" }
  end
  local result = Format.format(source, name, layout)
  if kept ~= nil and layout == nil and result.text == source then
    check_memo.put(kept.memo, kept.kind, key, "U")
  end
  return result
end

--- What one copy of a fan holds beyond the process it was forked from, as [`fanout.copies`] counts it: the syntax of
--- the file it formats, and what the formatter makes of it.
local copy_bytes <const> = 512 * 1024 * 1024

--- Those of `files` (pairs of a name and a text) that `kept` does not hold, each with the key it is kept by.
local function not_held(kept: laid.Kept, files: {{string}}): {{string}}
  local due: mut {{string}} = {}
  for _, pair in ipairs(files) do
    local name, source = pair[1] or "", pair[2] or ""
    local key = check_memo.key(kept.salt, Format.dialect_of(name), source)
    if check_memo.get(kept.memo, kept.kind, key) ~= "U" then
      due[#due + 1] = { name, source, key }
    end
  end
  return due
end

function laid.settle(kept: laid.Kept, files: {{string}}, landed: function(): landed_base.Base?): integer
  local due = not_held(kept, files)
  if #due < fanout.least then return 0 end
  local base = landed()
  if base == nil or not base:runs(MODULES) then return 0 end
  local names: mut {string} = {}
  for _, one in ipairs(due) do
    names[#names + 1] = one[1] or ""
  end
  local same = base:same(names)
  local settled = 0
  for _, one in ipairs(due) do
    if same[one[1] or ""] == true then
      check_memo.put(kept.memo, kept.kind, one[3] or "", "U")
      settled = settled + 1
    end
  end
  return settled
end

function laid.fan(kept: laid.Kept, files: {{string}}): integer
  local due = not_held(kept, files)
  local copies = fanout.copies(#due, Proc.cpu_count(), copy_bytes)
  if copies == 0 then return 0 end
  local dir, _ = Fs.mkdtemp("cosmic-laid-")
  if dir == nil then return 0 end
  local ran = fanout.run(copies, function(copy: integer)
    local keys: mut {string} = {}
    for index = copy, #due, copies do
      local one = assert(due[index], "an index within the list is a file")
      local source = one[2] or ""
      -- A file the formatter raises on is the run's to tell, and costs the copy none of its other files.
      local done, formatted = pcall(Format.format, source, one[1] or "")
      if done and formatted.text == source then keys[#keys + 1] = one[3] or "" end
    end
    assert(Fs.write(dir .. "/" .. tostring(copy), table.concat(keys, "\n")))
  end)
  local answered = 0
  for copy = 1, copies do
    if ran.ended[copy] == true then
      local text, _ = Fs.read(dir .. "/" .. tostring(copy))
      for key in (text or ""):gmatch("[0-9a-f]+") do
        check_memo.put(kept.memo, kept.kind, key, "U")
      end
      for index = copy, #due, copies do
        if due[index] ~= nil then answered = answered + 1 end
      end
    end
  end
  local _, _ = Fs.remove_tree(dir)
  return answered
end

function laid.finish(kept: laid.Kept, whole: boolean)
  check_memo.finish(kept.memo, kept.kind, nil, not whole)
end

return laid
