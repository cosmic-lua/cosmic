--- Memoizes Teal files that `cosmic fix` finds already formatted, so a tree run does not reformat unchanged files.
---
--- A file's layout ([`internal.build.fix.format`]) depends on its text, its dialect, and the code that produces it:
--- the formatter, every module it loads down to the lexer and parser, and the core they run on. The memo
--- ([`internal.build.check_memo`]) records that a given text in a given dialect is already formatted. Each entry is
--- keyed by the SHA-256 of the core's identity and the bytecode of each of those modules, so any change causes a miss
--- and runs the formatter. A file that the formatter changes or rejects is not memoized; it is formatted again on
--- each run, and a run that writes the file memoizes the written text for the next run.
---
--- A C file's layout ([`internal.build.c.layout`]) is memoized the same way under its own kind and salt: the code of
--- [`internal.build.c`] (whose `laid_out` formats C files) and everything it loads ([`laid.begin_c`]).
---
--- The memo is an optimization and never required. If the memo cannot be opened, or the code that produced a result
--- cannot be identified, the file is formatted.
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
  --- State for a run's memo session: the database handle (in a transaction until [`laid.finish`]) and the salt for
  --- its keys.
  record Kept
    memo: Sqlite.Handle
    salt: string
    --- The memo's kind: Teal's layouts or C's.
    kind: string
  end

  --- Begins a memo run in `db`. Returns nil if the memo cannot be prepared or the formatter code cannot be
  --- identified. Tests may pass a custom `salt`; otherwise the salt combines the core's identity and the bytecode of
  --- [`internal.build.fix.format`] and everything it loads, so any change to the layout, equivalence, lexer, or
  --- parser causes a miss.
  begin: function(db: Sqlite.Handle, salt?: string): laid.Kept?
  --- Formats `source`, the contents of the file `name`, using `format` from [`internal.build.fix.format`], and
  --- returns the result. If `kept` records that `source` is already laid out, returns `source`. Pass nil for `kept`
  --- to use no memo. When the formatter itself returns `source`, `source` is kept in the dialect of `name`. `layout`
  --- is the test seam of [`internal.build.fix.format`]. What a faulty layout returns is never kept.
  format: function(kept: laid.Kept?, source: string, name: string, layout?: Format.Layouter): Format.Result
  --- Returns true if `kept` records that `source` (the contents of file `name`) is already formatted. Performs only a
  --- lookup and formats nothing.
  known: function(kept: laid.Kept, source: string, name: string): boolean
  --- Begins a C layout memo run in `db`, like [`laid.begin`] does for Teal. Uses `salt` if provided by a test;
  --- otherwise computes the salt from [`internal.build.c`] and everything it loads, including the C layout.
  begin_c: function(db: Sqlite.Handle, salt?: string): laid.Kept?
  --- Formats C `source` with `layout` (`internal.build.c`'s `laid_out`, which returns the formatted text or nil and
  --- an error message) and returns its result. If `kept` (from [`laid.begin_c`], or nil to skip the memo) already
  --- records `source` as formatted, returns `source` without calling `layout`. When `layout` returns `source`
  --- unchanged, records it in `kept`.
  lay_out_c: function(kept: laid.Kept?, source: string, layout: function(string): (string?, string)): string?, string
  --- Ends the memo run. When `whole` is true (a run over every file), drops unused entries from the memo.
  finish: function(kept: laid.Kept, whole: boolean)
  --- Formats uncached entries in `files` across forked worker processes ([`internal.build.compile_fanout`]) and
  --- records those already formatted in `kept`, so later [`laid.format`] calls hit the memo. Without fanout, a full
  --- tree (about 1400 files) formats sequentially in over two minutes when the formatter changes. Each element of
  --- `files` is a pair of a file's name and its text. Each worker writes only the keys of already-formatted files to
  --- its own file, and passes nothing else back. The main run formats any file a worker did not settle or found
  --- unformatted. Returns the number of files settled by the workers.
  fan: function(kept: laid.Kept, files: {{string}}): integer
  --- Records in `kept` each uncached entry in `files` (pairs of a file's name and its text) that `landed` reports as
  --- already formatted in main's checks ([`internal.build.landed`]), meaning both the file bytes and the formatter
  --- code match what main checked. Each name is a path relative to the root, and no entry is a file that a whole-tree
  --- run leaves unformatted. Skips calling `landed` if fewer than [`fanout.least`] files need checking, because
  --- formatting them directly is faster. Returns the number of files settled.
  settle: function(kept: laid.Kept, files: {{string}}, landed: function(): landed_base.Base?): integer
end

local KIND <const> = "laid"
local KIND_C <const> = "laid-c"

--- Root modules whose dependency closure implements Teal formatting and C formatting.
local MODULES <const>: {string} = { "internal.build.fix.format" }
local MODULES_C <const>: {string} = { "internal.build.c" }

--- Bump when the meaning of memoized entries changes.
local VERSION <const> = "laid 4"
local VERSION_C <const> = "laid-c 1"

--- Returns the layout salt from `version`, the core's identity (the runtime for the lexer and modules: its image on
--- CI or its declarations elsewhere, as returned by [`check_memo.core_name`]), and the bytecode of `modules`
--- ([`MODULES`] or [`MODULES_C`]) and everything they load. Returns nil if any part cannot be identified.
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

--- Starts a memo run of `kind` in `db` keyed by `keyed`. Returns nil if `keyed` is nil or the memo cannot be
--- prepared.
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

--- Extra memory each forked worker uses beyond its parent process, for [`fanout.copies`]: the parsed syntax of the
--- file being formatted and the formatter's working data.
local copy_bytes <const> = 512 * 1024 * 1024

--- Returns the entries in `files` (pairs of a file's name and its text) not recorded in `kept`, each with its memo
--- key appended.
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
      -- Let the main run report any file the formatter raises on, so one error does not abort the worker's other
      -- files.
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
  check_memo.finish(kept.memo, kept.kind, not whole)
end

return laid
