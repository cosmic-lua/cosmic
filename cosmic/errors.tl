--- Saying where a failure happened: stack traces, and guidance beneath an uncaught error.
---
--- A failure travels as a value. Most calls return `(T) | (nil, Failure)`
--- for a value and `(true) | (nil, Failure)` for an effect
--- ([`cosmic.failure`]); some still return `T?, string`. This
--- is for the place that reports one to a person, where the message
--- alone is not enough.

local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local errno = require("cosmic.errno")
local LibraryNames = require("internal.cosmic.library_names")
local errors = require("internal.cosmic.errors")
local source_run = require("internal.cosmic.source_run")

local record Errors
end

--- Words too common to mean anything on their own: sharing one proves
--- nothing about two messages being related ("Not a directory" shares
--- "not" with anything that says "is not available"). Deliberately
--- short: the English function words cosmic's own messages use, not a
--- general-purpose list.
local stopwords: mut {string:boolean} = {}
for _, word in ipairs({
    "a", "an", "the", "is", "are", "was", "were", "be",
    "to", "of", "in", "on", "at", "for", "and", "or",
    "not", "no", "this", "that", "it", "its", "as", "by",
    "with", "from", "own",
}) do
  stopwords[word] = true
end

--- The words any comparison, limit or demand for a type is reported with. They
--- say nothing of which failure a row is: `x: want 1, got 2`, `more than 5` and
--- `name must be a string` are anyone's.
local comparison: {string:boolean} = {
  want = true, wants = true, wanted = true, expected = true, got = true, gave = true,
  more = true, than = true, most = true, must = true,
  string = true, number = true, integer = true, boolean = true, table = true,
}

--- Returns the significant words of `text` in order: its runs of ASCII letters and digits, lowercased, without
--- `stopwords`.
local function significant(text: string): {string}
  local found: mut {string} = {}
  for word in text:gmatch("[%w]+") do
    local lower = word:lower()
    if stopwords[lower] ~= true then
      found[#found + 1] = lower
    end
  end
  return found
end

--- Returns an FTS5 query on the `message` column from `message`'s significant words, or nil when it has none. Each
--- word is quoted so it reads as a string, not syntax, and the query matches any catalog row that shares one of them.
--- The column matters because `catalog_fts` also indexes guidance prose, where an ordinary word would match unrelated
--- rows. A catalog row's message holds pieces of a real one, so the query looks for `message`'s words in the row's,
--- and `bm25` ranks rows sharing more or rarer words first. Takes at most sixteen words and stays under 1024 bytes,
--- taking words from paths (runs without a space that hold a `/`) last. When `every` is true, matches only rows that
--- hold all of the words.
local function catalog_query(message: string, every?: boolean): string?
  local terms: mut {string} = {}
  local used = #"message: ()"
  local sought: mut {string} = {}
  for _, text in ipairs({ (message:gsub("%S*/%S*", " ")), message }) do
    for _, word in ipairs(significant(text)) do
      sought[#sought + 1] = word
    end
  end
  local taken: mut {string:boolean} = {}
  for _, word in ipairs(sought) do
    if #terms == 16 then
      break
    end
    local term = '"' .. word .. '"'
    local needed = #term + (if #terms > 0 then 5 else 0 end)
    if used + needed >= 1024 then
      break
    end
    if taken[word] ~= true then
      taken[word] = true
      terms[#terms + 1] = term
      used = used + needed
    end
  end
  if #terms == 0 then
    return nil
  end
  return "message: (" .. table.concat(terms, if every == true then " AND " else " OR " end) .. ")"
end

--- The fields of [`cosmic.errno`], each with the message it stands for.
local errnos: {{ name: string, message: string }} = {
  { name = "ENOENT", message = errno.ENOENT },
  { name = "EACCES", message = errno.EACCES },
  { name = "EEXIST", message = errno.EEXIST },
  { name = "ENOTDIR", message = errno.ENOTDIR },
  { name = "EISDIR", message = errno.EISDIR },
  { name = "ENOSPC", message = errno.ENOSPC },
  { name = "EMFILE", message = errno.EMFILE },
}

--- Returns the [`cosmic.errno`] field whose message ends the first line of `message`, and the text before it. The
--- errno message matches whole or after `: ` (`x.toml: No such file or directory`). Returns nil if none matches.
local function errno_of(message: string): { symbol: string, before: string }?
  local line = message:match("^[^\n]*") or ""
  for _, one in ipairs(errnos) do
    if line == one.message or String.ends_with(line, ": " .. one.message) then
      return { symbol = "Errno." .. one.name, before = line:sub(1, #line - #one.message) }
    end
  end
  return nil
end

--- Returns how many letters of `message` match the static text of catalog row message `candidate`, or nil if
--- `message` does not contain it. A row's message holds the literal text of a failure, with each dynamic part encoded
--- as byte 1 (internal.build.syntax_analyzer). `message` matches when it contains every literal piece, whole and in
--- order. The matched text must also contain at least two significant words, and at least one must not be a word of
--- `comparison`. Numbers, single letters, and words from the trailing errno do not count: `x: Permission denied` can
--- come from any function.
local function carried_letters(message: string, candidate: string): integer?
  -- Where the trailing errno starts on the first line.
  local ends = errno_of(message)
  local line = message:match("^[^\n]*") or ""
  local before = if ends ~= nil then #ends.before else #line end
  local at, letters = 1, 0
  local said: mut {string} = {}
  for piece in candidate:gmatch("[^\1]+") do
    local from, upto = message:find(piece, at, true)
    if from == nil or upto == nil then
      return nil
    end
    at = upto + 1
    local _, found = piece:gsub("%a", "")
    letters = letters + found
    said[#said + 1] = if from <= #line and upto > before then message:sub(from, before) else piece end
  end
  local counted: mut {string:boolean} = {}
  local words, telling = 0, 0
  for _, word in ipairs(significant(table.concat(said, " "))) do
    if #word > 1 and word:find("^%d+$") == nil and counted[word] ~= true then
      counted[word] = true
      words = words + 1
      if comparison[word] ~= true then
        telling = telling + 1
      end
    end
  end
  return if words >= 2 and telling >= 1 then letters else nil end
end

--- Formats a catalog row's guidance `text` for printing. Prefixes the first line with `head` to show its source, and
--- omits `@param`/`@return` lines because they describe the signature, not the failure.
local function guidance_lines(head: string, text: string): string
  local lines: mut {string} = {}
  local at = 1
  while at <= #text do
    local newline = text:find("\n", at, true)
    local line = text:sub(at, (newline or (#text + 1)) - 1)
    if line:sub(1, 1) ~= "@" then
      if #lines == 0 then
        lines[1] = "cosmic: " .. head .. ": " .. line
      else
        lines[#lines + 1] = "cosmic:   " .. line
      end
    end
    if newline == nil then
      break
    end
    at = newline + 1
  end
  if #lines == 0 then
    return ""
  end
  return table.concat(lines, "\n") .. "\n"
end

--- Formats a catalog row's function for guidance as `symbol (file:line)`, omitting `line` when it is 0.
local function place(symbol: string, file: string, line: integer): string
  if line > 0 then
    return symbol .. " (" .. file .. ":" .. tostring(line) .. ")"
  end
  return symbol .. " (" .. file .. ")"
end

--- Returns the words of a row message in order, lowercased, so two rows with the same wording match regardless of
--- punctuation.
local function wording(message: string): string
  local words: mut {string} = {}
  for word in message:gmatch("[%w]+") do
    words[#words + 1] = word:lower()
  end
  return table.concat(words, " ")
end

--- Lists the functions of catalog rows without their own guidance that match the wording of `message`. Each function
--- appears once, formatted by `place`, in catalog order. `within` appends to the query's WHERE clause and reads
--- `values` from slot 2 on.
local function alike(handle: Sqlite.Handle, message: string, within: string, values: {Sqlite.Value}): {string}
  local named: mut {string} = {}
  local query = catalog_query(message, true)
  if query == nil then
    return named
  end
  local asked: mut {Sqlite.Value} = { { text = query } }
  for slot = 2, #values do
    local value = assert(values[slot])
    asked[#asked + 1] = value
  end
  local rows, _ = handle:rows(
    "SELECT ifnull(catalog.message, ''), ifnull(catalog.symbol, ''), catalog.file, catalog.line " ..
      "FROM main.catalog_fts JOIN main.catalog ON catalog.id = catalog_fts.rowid " ..
      "WHERE catalog_fts MATCH ?1 AND catalog.text IS NULL" .. within .. " ORDER BY catalog.id",
    asked)
  local wanted = wording(message)
  local seen: mut {string:boolean} = {}
  for _, row in ipairs(rows or {}) do
    local key = row:text(3) .. "\0" .. row:text(2)
    if seen[key] ~= true and wording(row:text(1)) == wanted then
      seen[key] = true
      named[#named + 1] = place(row:text(2), row:text(3), row:integer(4))
    end
  end
  return named
end

--- Returns whether the first line of `message`, after stripping a `chunk:line: ` location, is a runtime message from
--- the Lua VM or its argument checks. These include `attempt to ...`, `module '...' not found`, and
--- `bad argument #n to ...` (along with `X expected, got Y`), which cosmic's own bindings also raise. The catalog
--- only covers messages from cosmic's own code, so these are skipped. The location prefix is `file:N: `, or
--- `[string "..."]:N: ` for a chunk created by `load`; file names with spaces are not matched.
local function lua_wrote(message: string): boolean
  local newline = message:find("\n", 1, true)
  local line = if newline == nil then message else message:sub(1, newline - 1) end
  line = line:gsub("^%S+:%d+: ", "", 1)
  line = line:gsub('^%[string ".-"%]:%d+: ', "", 1)
  return line:find("^attempt to ") ~= nil or
    line:find("^module '.-' not found") ~= nil or
    line:find("^bad argument #%d+ to ") ~= nil or
    line == "the value before `!` is nil"
end

--- Returns the [`cosmic.errno`] guidance for the trailing errno of `message` ([`errno_of`]), formatted as lines for
--- [`Errors.guidance`]. A program built with `cosmic build` does not carry the library's docs, so in that case it
--- returns a line naming the page.
local function errno_guidance(handles: {Sqlite.Handle}, message: string): string?
  local ends = errno_of(message)
  if ends == nil then
    return nil
  end
  local symbol = ends.symbol
  for _, handle in ipairs(handles) do
    local rows, _ = handle:rows("SELECT text FROM main.docs WHERE module = 'cosmic.errno' AND symbol = ?1",
      { { text = symbol } })
    local row = if rows ~= nil then rows[1] else nil end
    if row ~= nil then
      return guidance_lines(symbol, row:text(1))
    end
  end
  return "cosmic: the message is " .. symbol .. "; cosmic docs " .. symbol .. "\n"
end

--- Returns the guidance from the catalog in database `handle` for an uncaught error's `message`, formatted as lines
--- for [`Errors.guidance`]. Returns nil if there is no catalog, no row whose static text appears in `message` (see
--- [`carried_letters`]), or the best row has empty guidance. Among matching rows, the one with the most letters of
--- static text wins, with bm25 rank breaking ties. A row without its own guidance gets one line naming its function
--- and `cosmic docs`; showing the function's full doc comment would describe its use rather than this failure and
--- bury the message. When multiple functions share the same failure wording, that line lists at most the first three
--- and counts the rest, without `cosmic docs`. Messages written by Lua (`attempt to ...`, `module '...' not found`,
--- `bad argument #n to ...`) or by the core's `must` (`e!` of a nil `e`) return nil, because the catalog only covers
--- messages cosmic's own code raises. [`Errors.guidance`] queries each database in the store in turn. A program run
--- from source (`cosmic cmd/spam`) uses only the rows of the modules it would carry if built alone, matching
--- the built program and excluding other programs.
function Errors.guidance_in(handle: Sqlite.Handle, message: string): string?
  if lua_wrote(message) then
    return nil
  end
  local query = catalog_query(message)
  if query == nil then
    return nil
  end
  -- Scope to the program's modules when running a program's main from source (internal.cosmic.source_run) and
  -- `handle` holds that main. This includes modules that main requires (directly or transitively), modules under its
  -- `cmd/<name>/`, and the module it names as its pages, as internal.build.embed carries them. internal.build.embed
  -- and cosmic.doc's scope_to_program share this rule, so update all three together. A build that does not hold the
  -- main is read whole.
  local carried = ""
  local main = source_run.main
  local name = if main ~= nil then main:match("^cmd%.([^%.]+)%.main$") else nil end
  local values: mut {Sqlite.Value} = { { text = query } }
  if main ~= nil and name ~= nil then
    local held, _ = handle:rows("SELECT 1 FROM main.modules WHERE path = ?1", { { text = main } })
    if held ~= nil and #held > 0 then
      carried = " AND catalog.module IN (WITH RECURSIVE carried(path) AS (SELECT ?2 UNION SELECT path FROM " ..
        "main.modules WHERE kind = 'module' AND substr(path, 1, length(?3)) = ?3 UNION SELECT path FROM " ..
        "main.modules WHERE path = ?4 AND kind = 'module' AND instr('/' || file, '/internal/') = 0 AND " ..
        "(path NOT GLOB 'cmd.*' OR substr(path, 1, length(?3)) = ?3) UNION SELECT i.requires FROM " ..
        "main.imports i JOIN carried c ON i.path = c.path) SELECT path FROM carried)"
      values[#values + 1] = { text = main }
      values[#values + 1] = { text = "cmd." .. name .. "." }
      values[#values + 1] = { text = source_run.pages or "" }
    end
  end
  local rows, _ = handle:rows(
    "SELECT ifnull(catalog.text, ''), ifnull(catalog.message, ''), ifnull(catalog.symbol, ''), catalog.file, " ..
      "catalog.line, catalog.text IS NULL " ..
      "FROM main.catalog_fts JOIN main.catalog " ..
      "ON catalog.id = catalog_fts.rowid " ..
      "WHERE catalog_fts MATCH ?1" .. carried .. " ORDER BY bm25(catalog_fts)",
    values)
  if rows == nil then
    -- A test's pure store omits the catalog ([`internal.build.closure_store`]). Unlike a database without guidance
    -- (which returns nil), this means the test lacks access to store text, so the lookup raises an error.
    local pure, _ = handle:rows("SELECT 1 FROM meta WHERE key = 'pure_store'")
    if pure ~= nil and #pure > 0 then
      error("the catalog of the store is withheld, so guidance on an error cannot be read from it: a test that reads " ..
          "the guidance of an error declares `Test.policy { store_text = true }`", 0)
    end
    return nil
  end
  local row: Sqlite.Row? = nil
  local most = -1
  for _, ranked in ipairs(rows) do
    local letters = carried_letters(message, ranked:text(2))
    if letters ~= nil and letters > most then
      row, most = ranked, letters
    end
  end
  if row == nil then
    return nil
  end
  local text, symbol, file = row:text(1), row:text(3), row:text(4)
  local has_text = row:integer(6) == 0
  if has_text and text == "" then
    return nil
  end
  local head = place(symbol, file, row:integer(5))
  if not has_text then
    local named = alike(handle, row:text(2), carried, values)
    if #named < 2 then
      return "cosmic: from " .. head .. "; cosmic docs " .. symbol .. "\n"
    end
    local more = if #named > 3 then " or " .. tostring(#named - 3) .. " more" else "" end
    return "cosmic: from " .. table.concat(named, " or ", 1, math.min(#named, 3)) .. more .. "\n"
  end
  return guidance_lines(head, text)
end

--- Returns the guidance cosmic prints beneath an uncaught error's `message`, with each line prefixed by `cosmic: `.
--- Searches databases in order (the project's before the binary's) and returns the first match: either the row's own
--- text or a line naming the function the message came from. If no row matches and `message` ends with a
--- [`cosmic.errno`] message, returns what [`cosmic.errno`] says to check. Returns nil otherwise. The core prints this
--- for an uncaught error.
function Errors.guidance(message: string): string?
  local handles = Store.databases()
  for _, handle in ipairs(handles) do
    local found = Errors.guidance_in(handle, message)
    if found ~= nil then
      return found
    end
  end
  return errno_guidance(handles, message)
end

--- Returns line `line` of `text` without leading indentation, or "" if that line does not exist.
local function line_of(text: string, line: integer): string
  local at = 1
  for _ = 2, line do
    local newline = text:find("\n", at, true)
    if newline == nil then
      return ""
    end
    at = newline + 1
  end
  local found = text:match("^[ \t]*([^\r\n]*)", at)
  return found or ""
end

--- Returns the module of chunk `name` in a run with no build of its tree, or nil for any other name.
local function unbuilt(name: string): source_run.Chunk.Module?
  local running = source_run.chunk
  local module = if running == nil then nil elseif name == source_run.main then running.main else running.modules[name] end
  return if module ~= nil and module.absent == true then nil else module end
end

--- Returns `cosmic: at <file>:<line>: <that line>` for line `line` of chunk `name`, or nil if the line cannot be
--- read. Looks up `name` in the loaded databases first. Otherwise uses the file loaded without a tree: either the
--- file given to `cosmic <file.tl>` (whose chunk is named after its module) or the `.tl` path used by `--standalone`.
local function shown(name: string, line: integer): string?
  local held = Store.module_source(name)
  local beside = unbuilt(name)
  local file = name
  local text: string? = nil
  if beside ~= nil then
    file, text = beside.file, beside.text
  elseif held ~= nil then
    file, text = held.file, held.text
  else
    if name == source_run.main then
      file = source_run.script or name
    end
    if file:sub(-3) == ".tl" then
      local read, _ = Fs.read(file)
      text = read
    end
  end
  local said = if text ~= nil then line_of(text, line) else "" end
  if said == "" then
    return nil
  end
  return "cosmic: at " .. file .. ":" .. tostring(line) .. ": " .. said .. "\n"
end

--- Length of a chunk name truncated by Lua to fit a message (prefixed with `...`): `LUA_IDSIZE` minus the NUL byte.
local CUT_NAME <const> = 59

--- Returns the leading line number in `message` when Lua truncated the chunk name before it, or nil. Plain message
--- text can also start with three dots.
local function cut_line(message: string): string?
  return if message:sub(1, 3) == "..." then message:match("^:(%d+):", CUT_NAME + 1) else nil end
end

--- Returns the leading line number in `message` if it starts with `chunk:line: ` for `chunk`, or nil.
local function line_said(message: string, chunk: string): string?
  if message:sub(1, #chunk + 1) == chunk .. ":" then
    return message:match("^(%d+):", #chunk + 2)
  end
  local line = cut_line(message)
  local tail = message:sub(4, CUT_NAME)
  return if line ~= nil and chunk:sub(-#tail) == tail then line else nil end
end

--- Returns the `cosmic: at <file>:<line>: <that line>` line for where an uncaught error with text `message` was
--- raised, or nil. Uses the `chunk:line: ` prefix of `message` when it names a module or matches the chunk of
--- `raised`. Otherwise uses `raised`, the "chunk:line" where the error was raised, because values raised by `!`,
--- `assert`, or `error(e, 0)` include no location. Also uses `raised` when `message` names a standard library module,
--- so the program's own line is shown. If the source cannot be read, returns the location as-is unless `message`
--- already starts with it.
function Errors.position(message: string, raised?: string): string?
  local chunk, number = (raised or ""):match("^(.*):(%d+)$")
  local name, line = message:match("^([%w%._%-]+):(%d+):")
  local own = if chunk ~= nil then line_said(message, chunk) else nil end
  if own ~= nil then
    name, line = chunk, own
  elseif cut_line(message) ~= nil then
    -- Another chunk's truncated name: its line is already in the message, and `raised` would point to a different
    -- one.
    return nil
  elseif name ~= nil and ((unbuilt(name) == nil and Store.module_source(name) == nil) or
      (chunk ~= nil and LibraryNames.has(name) and not LibraryNames.has(chunk))) then
    name = nil
  end
  if name == nil or line == nil then
    name, line = chunk, number
  end
  local at = if line ~= nil then math.tointeger(tonumber(line)) else nil end
  if name == nil or at == nil or at < 1 then
    return nil
  end
  local said = shown(name, at)
  if said ~= nil then
    return said
  end
  local at_line = name .. ":" .. tostring(at)
  if message:sub(1, #at_line + 1) == at_line .. ":" then
    return nil
  end
  return "cosmic: at " .. at_line .. "\n"
end

--- Returns the call stack as text, with `message` at the top when given. `level` sets how many frames to skip; 1 (the
--- default) starts at the caller, and a level past the stack returns only `stack traceback:`. Raises if `level` is
--- below 1, because that would include this wrapper or the binding's own frame.
function Errors.trace(message?: string, level?: integer): string
  local skip = level or 1
  if skip < 1 then
    error("trace: level must be at least 1, got " .. tostring(skip), 2)
  end
  -- The binding counts this frame as level 1.
  return errors.trace(message, skip + 1)
end

--- Returns the call stack of coroutine `co` as text, from its top, with `message` at the top when given. For a
--- coroutine that raised, this shows where it raised, which `coroutine.resume` omits (it returns only the error) and
--- which remains available until the coroutine is closed. A coroutine that returned or was closed has no frames and
--- returns only `stack traceback:`. For the running coroutine, the first frame is the caller's, as in [`trace`].
function Errors.trace_of(co: Coroutine, message?: string): string
  -- The binding counts this frame as level 1.
  return errors.trace_of(co, message, 2)
end

return Errors
