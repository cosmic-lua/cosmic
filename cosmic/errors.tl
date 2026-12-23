--- Saying where a failure happened: stack traces, and guidance beneath an uncaught error.
---
--- A failure travels as a value. Most calls return `(T) | (nil, Failure)`
--- for a value and `(true) | (nil, Failure)` for an effect
--- ([`cosmic.failure`]); some still return `T?, string`. This
--- is for the place that reports one to a person, where the message
--- alone is not enough.

local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local errno = require("cosmic.errno")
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

--- The significant words of `text`, in order: its runs of ASCII letters
--- and digits, lowercased, less `stopwords`.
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

--- `message`'s significant words as an FTS5 query on the `message` column
--- matching a catalog row that shares any of them, each word quoted so
--- it reads as a string, not syntax; nil when it has none. The column
--- matters: `catalog_fts` also indexes the guidance prose, where an
--- ordinary word would match rows about something else. A catalog row's
--- message is a literal prefix of a real one, so it is the message's
--- words that are sought in the row's, and `bm25` ranks a row sharing
--- more, or rarer, words first. At most sixteen words, and under 1024 bytes.
local function catalog_query(message: string): string?
  local terms: mut {string} = {}
  local used = #"message: ()"
  for _, word in ipairs(significant(message)) do
    if #terms == 16 then
      break
    end
    local term = '"' .. word .. '"'
    local needed = #term + (if #terms > 0 then 4 else 0 end)
    if used + needed >= 1024 then
      break
    end
    terms[#terms + 1] = term
    used = used + needed
  end
  if #terms == 0 then
    return nil
  end
  return "message: (" .. table.concat(terms, " OR ") .. ")"
end

--- Whether the catalog row message `candidate` fits the error's
--- `message`: the check on each row the query ranks, since bm25 alone
--- does not tell a real match from one sharing an ordinary word such as
--- "files" or "column". A row's message is the literal text of a real
--- one, its dynamic parts left out, so nearly every one of its
--- significant words is a word of the message it came from: at least two
--- of them, and all but one or at least three in four (a row that shares only
--- "json" and "column" with an invalid JSON message is no match). Not all, since a literal glued
--- to a dynamic part (`n .. "s found"`) makes a word the message does not
--- hold. A number or a single letter is no evidence ("listeners is not
--- 1 or 2" is no match for a message at "line 1, column 2"), so neither
--- is counted. Distinct and whole, because a word said three times is one word, and
--- "os" is not in "cosmic".
local function fits(message: string, candidate: string): boolean
  local present: mut {string:boolean} = {}
  for word in message:gmatch("[%w]+") do
    present[word:lower()] = true
  end
  local counted: mut {string:boolean} = {}
  local words, shared = 0, 0
  for _, word in ipairs(significant(candidate)) do
    if #word > 1 and word:find("^%d+$") == nil and counted[word] ~= true then
      counted[word] = true
      words = words + 1
      if present[word] == true then
        shared = shared + 1
      end
    end
  end
  return shared >= 2 and (words - shared <= 1 or shared * 4 >= words * 3)
end

--- The lines printed for a catalog row's guidance `text`: the first
--- opening with `head`, which says where the words come from, and every
--- `@param`/`@return` line left out, since those describe the signature,
--- not the failure.
local function guidance_lines(head: string, text: string): string
  local lines: mut {string} = {}
  local at = 1
  while at <= #text do
    local newline = text:find("\n", at, true)
    local line = text:sub(at, (newline or #text + 1) - 1)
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

--- Whether the first line of `message`, less a `chunk:line: ` location,
--- is one of the runtime messages the Lua VM and its argument checks write:
--- `attempt to ...`, `module '...' not found` or `bad argument #n to ...`
--- (whose `X expected, got Y` is theirs too), which cosmic's own bindings
--- raise as well. They share ordinary words with doc comments the catalog
--- holds, and no row matches them (none matched the `bad argument`
--- messages cosmic's bindings raise); [`Errors.hint`] handles what it can. The location is `file:N: `, or `[string "..."]:N: ` for a
--- chunk `load` made; a file name with a space in it is not seen.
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

--- The field of [`cosmic.errno`] whose message the first line of `message`
--- ends with, whole or after a `: ` (`x.toml: No such file or directory`),
--- and what comes before it; nil where it ends with none of them.
local function errno_of(message: string): { symbol: string, before: string }?
  local line = message:match("^[^\n]*") or ""
  for _, one in ipairs(errnos) do
    if line == one.message or String.ends_with(line, ": " .. one.message) then
      return { symbol = "Errno." .. one.name, before = line:sub(1, #line - #one.message) }
    end
  end
  return nil
end

--- What [`cosmic.errno`] says of the message `message` ends with
--- ([`errno_of`]), in the lines [`Errors.guidance`] prints. A program built
--- with `cosmic build` does not carry the library's docs, so there it is a
--- line naming the page.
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

--- Whether a row message `candidate` shares two words with `message` beside
--- those of the errno it ends with, where it ends with one: `project/a.txt:
--- No such file or directory` is no match for a row about a project's
--- directory.
local function beyond_errno(message: string, candidate: string): boolean
  local ends = errno_of(message)
  if ends == nil then
    return true
  end
  local present: mut {string:boolean} = {}
  for _, word in ipairs(significant(ends.before)) do
    present[word] = #word > 1
  end
  local shared = 0
  for _, word in ipairs(significant(candidate)) do
    if present[word] == true then
      present[word] = false
      shared = shared + 1
    end
  end
  return shared >= 2
end

--- What the catalog of the one database `handle` says beneath an
--- uncaught error's `message`, in the lines [`Errors.guidance`] prints: the
--- best row's guidance, or nil when it has none -- no catalog, no row
--- among the eight best ranked whose words fit the message (see `fits`),
--- or an empty guidance on the row that fits. A row with no guidance of
--- its own gets one line, naming its function and `cosmic docs`: the
--- function's whole doc comment describes its use, not this failure, and
--- would bury the message. A message Lua itself wrote
--- (`attempt to ...`, `module '...' not found`, `bad argument #n to ...`),
--- or the core's `must` (`e!` of a nil `e`), has none: the catalog is for the messages cosmic's own code raises.
--- [`Errors.guidance`] asks each database the store holds in turn. A program run from its source
--- (`cosmic cmd/spam/main.tl`) is guided by the rows of the modules it would carry built alone, as the built program
--- is, and by none of another program's.
function Errors.guidance_in(handle: Sqlite.Handle, message: string): string?
  if lua_wrote(message) then
    return nil
  end
  local query = catalog_query(message)
  if query == nil then
    return nil
  end
  -- The program's modules, where the run is a program's main run from source (internal.cosmic.source_run) and
  -- `handle` holds that main: those its main requires, directly or not, those under its own `cmd/<name>/`, and the
  -- module it names as its pages, as internal.build.embed carries them; internal.build.embed and cosmic.doc's scope_to_program hold
  -- the same rule, which a change to one changes in all. A build that does not hold the main is read whole.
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
      "WHERE catalog_fts MATCH ?1" .. carried .. " ORDER BY bm25(catalog_fts) LIMIT 8",
    values)
  if rows == nil then
    -- A test's pure store leaves the catalog out ([`internal.build.closure_store`]): that is no database without guidance, which
    -- yields none, but a store a test was not given the text of, and the lookup says so.
    local pure, _ = handle:rows("SELECT 1 FROM meta WHERE key = 'pure_store'")
    if pure ~= nil and #pure > 0 then
      error("the catalog of the store is withheld, so guidance on an error cannot be read from it: a test that reads " ..
          "the guidance of an error declares `Test.policy { store_text = true }`", 0)
    end
    return nil
  end
  local row: Sqlite.Row? = nil
  for _, ranked in ipairs(rows) do
    if fits(message, ranked:text(2)) and beyond_errno(message, ranked:text(2)) then
      row = ranked
      break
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
  local line = row:integer(5)
  local head: string
  if line > 0 then
    head = symbol .. " (" .. file .. ":" .. tostring(line) .. ")"
  else
    head = symbol .. " (" .. file .. ")"
  end
  if not has_text then
    return "cosmic: from " .. head .. "; cosmic docs " .. symbol .. "\n"
  end
  return guidance_lines(head, text)
end

--- What to do about a runtime error whose `message` Lua itself wrote,
--- read from the message alone, as one line: nil for any other. The
--- message's first line must end with Lua's words, so one that only
--- quotes them (`wrapped: x.tl:3: attempt ...: more`) earns nothing.
---
--- `attempt to call a nil value (method 'set')`, in a Teal program the
--- checker passed, calls a method the value's type declares and the
--- value lacks. Either the value was made as a table literal, which
--- reaches the record's own table, where `function R:set` puts the
--- method, only as its metatable's `__index`; or R declares `set`
--- (an interface's method, a function-typed field) and nothing defines
--- it. The message tells the two apart by nothing, so both are named.
function Errors.hint(message: string): string?
  local method = message:match("^[^\n]*attempt to call a nil value %(method '([%a_][%w_]*)'%)\n") or
    message:match("^[^\n]*attempt to call a nil value %(method '([%a_][%w_]*)'%)$")
  if method == nil then
    return nil
  end
  return "'" .. method .. "' is nil on that value: either it was made as a table literal, " ..
    "which gets none of R's methods (make it with `setmetatable({ ... }, { __index = R })`), " ..
    "or R declares '" .. method .. "' and nothing defines `function R:" .. method .. "`"
end

--- What cosmic says beneath an uncaught error's `message`, one
--- `cosmic: ` line per line: the [`hint`] a message Lua wrote earns,
--- ahead of the catalog, whose rows share only common words ("call",
--- "value") with such a message; else the guidance the first database
--- in search order (a project's own ahead of the binary's) holds for
--- the error it matches, a row's own text or a line naming the function
--- the message came from; else what [`cosmic.errno`] says to check, where
--- the message ends with one of its own; or nil. The core prints
--- it for an error nothing caught.
function Errors.guidance(message: string): string?
  local hint = Errors.hint(message)
  if hint ~= nil then
    return "cosmic: hint: " .. hint .. "\n"
  end
  local handles = Store.databases()
  for _, handle in ipairs(handles) do
    local found = Errors.guidance_in(handle, message)
    if found ~= nil then
      return found
    end
  end
  return errno_guidance(handles, message)
end

--- The call stack as text, with `message` at the top when one is given.
--- `level` says how many frames to skip; 1, the default, is the caller,
--- and a level past the stack gives just `stack traceback:`. A `level`
--- below 1 raises: it would name this wrapper or the binding's own frame.
function Errors.trace(message?: string, level?: integer): string
  local skip = level or 1
  if skip < 1 then
    error("trace: level must be at least 1, got " .. tostring(skip), 2)
  end
  -- The binding counts this frame as level 1.
  return errors.trace(message, skip + 1)
end

--- The call stack of coroutine `co` as text, from its top, with
--- `message` at the top when one is given. For a coroutine that raised,
--- it is where it raised, which `coroutine.resume` does not say (it
--- returns only the error) and which stays until the coroutine is
--- closed. One that returned, or was closed, has no frames: the text is
--- just `stack traceback:`. For the running coroutine the first frame is
--- the caller's, as [`trace`]'s is.
function Errors.trace_of(co: thread, message?: string): string -- declared: thread_type
  -- The binding counts this frame as level 1.
  return errors.trace_of(co, message, 2)
end

return Errors
