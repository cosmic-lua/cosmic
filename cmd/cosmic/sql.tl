--- `cosmic sql`: one SQL statement against a database, read-only. The
--- column names print as a first line (none for a statement without
--- columns, such as most PRAGMAs that set), then the rows, one per line,
--- cells tab-separated. This is how the build's own databases get asked
--- a question without a throwaway script: a script must be built as a
--- tree, and the tree it would build is whatever directory it was run
--- from.
---
--- The verb opens the database read-only and holds the handle to
--- queries before running the statement ([`Sqlite.Handle.reads_only`]),
--- so SQLite itself refuses anything but a query or a PRAGMA that reads
--- as it prepares it; nothing here reads the statement's text to decide
--- what it may do. What the database holds is
--- never changed, though SQLite may leave files beside it (see
--- [`sql.open`]). Nothing is built, staged or scanned: the only directory
--- looked in is the working directory's build directory, never a
--- project's above it.
---
--- A cell, and a column's name, is written as text. NULL is `\N` and a
--- blob is `X'<hex>'`. Inside text, a backslash is `\\`, a tab, newline
--- or carriage return is `\t`, `\n` or `\r`, and any other control byte
--- is `\xHH`. So one row is always one line, no stored escape sequence
--- reaches the terminal, and undoing those escapes gives the stored
--- bytes back. Stdout holds the header line and the rows alone, so a
--- pipe that wants only the rows drops the first line. Complaints and the
--- summary go to stderr.
---
--- Files after the statement are asked instead of the build's database. A
--- SQLite database is read as itself, alone. Any other file is loaded as a
--- table of an in-memory database ([`internal.build.dataset`] says how: the
--- columns, how a value is stored, a JSON row's `_json` column), and the
--- statement runs on that, under the same read-only guard, with the same
--- rows and summary. `--as <format>`, `--at '<path>'` and `--raw` belong to
--- the file they follow, or to the only one. Files with no statement are
--- described: each table's name, row count, columns with the SQLite types
--- seen, and a sample row. `no such column` and `no such table` list the
--- names that exist. No build directory is read for a file.

local build_paths = require("internal.build.paths")
local Verb = require("cmd.cosmic.help.sql")
local Clock = require("cosmic.clock")
local Csv = require("cosmic.csv")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local bare = require("internal.build.bare")
local clock = require("internal.build.clock")
local dataset = require("internal.build.dataset")
local logger = require("internal.build.logger")
local verb_spec = require("cmd.cosmic.verb_spec")
local work = require("internal.build.work")
local TerminalText = require("internal.build.terminal_text")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): all.
local _ = require("internal.build.reads.all")

local log = logger.log

--- The `cosmic sql` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls;
--- `source`, `open` and `query` are its steps, each testable on its
--- own.
local record sql
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where a statement runs.
  record Source
    --- What the summary and a complaint call it.
    name: string
    --- The database file.
    path: string
    --- Said after "no such database" when the file is missing.
    hint?: string
  end

  --- Where `run` writes: a row line, a complaint, and the summary.
  --- `out` and `err` take a line without its newline. `out` returns
  --- false and why when it could not write the line (a closed pipe),
  --- and the statement is stepped no further.
  record Output
    out: function(line: string): boolean, string
    err: function(line: string)
    --- How a run that passed went: the rows it wrote and where from. A
    --- failure's complaint says why, and it gets no summary.
    summary: function(detail: string)
  end

  --- One file the line names, to load as a table.
  record Input
    --- The file; nil for standard input.
    mut path?: string
    --- What standard input held, once read.
    mut text?: string
    --- Whether the line named the table: `<name>=<file>`.
    named: boolean
    --- What a complaint calls it: the path, or "standard input".
    mut label: string
    --- The table's name.
    mut table: string
    --- The format's name, as [`dataset.read`] takes it; "" until it is
    --- known, and for a file that cannot be read.
    mut format: string
    --- Where in the document the rows are; nil for all of it.
    mut at?: Json.Steps
    --- Keep every cell of a CSV or TSV as text.
    mut raw?: boolean
  end

end

--- The options `cosmic sql` takes.
local spec = Verb.spec or {}

--- The database under `root`, the working directory, that a line with no
--- file asks: its build directory's build.db where `build` is true, and
--- else its cosmic.db. Nil and why where there is no cosmic.db; a
--- build.db is named whether it is there or not.
function sql.source(root: string, build: boolean): sql.Source?, string
  if build then
    local directory, trouble = build_paths.directory(root)
    if directory == nil then return nil, trouble end
    local working = build_paths.under(directory).working
    return { name = working, path = working, hint = working .. "; the build directory is the working directory's, " ..
        "never a project's above it" }, ""
  end
  local directory, directory_trouble = build_paths.optional(root)
  if directory_trouble ~= "" then return nil, directory_trouble end
  if directory ~= nil then
    local project = build_paths.under(directory).projection
    local status, trouble = Fs.status(project)
    if status == nil then
      return nil, tostring(trouble)
    end
    if status.exists then
      return { name = project, path = project }, ""
    end
  end
  return nil, "name a file to ask, `cosmic sql '<statement>' <file>`: this directory has no build to ask instead"
end

--- A handle on the source's database that SQLite will not let write: the
--- file is opened read-only and held to queries
--- ([`Sqlite.Handle.reads_only`]). Nil and why when the file is missing, is
--- not a regular file (after following symbolic links: SQLite would wait
--- forever on a FIFO), or will not open.
function sql.open(source: sql.Source, between?: function()): Sqlite.Handle?, string
  local path = source.path
  local present_status, trouble = Fs.status(path)
  if present_status == nil then
    return nil, tostring(trouble)
  end
  local present = present_status.exists
  if not present then
    return nil, "no such database: " .. (source.hint or path)
  end
  local st, stat_trouble = Fs.stat(path)
  if st == nil then
    return nil, tostring(stat_trouble)
  end
  if st.kind ~= "file" then
    return nil, "not a regular file (its kind is " .. st.kind .. "), so not a database"
  end
  -- Immutable where nothing lives outside the file: no lock is taken,
  -- and no -wal or -shm is made beside a WAL-mode database whose -wal
  -- file is missing. SQLite never reads the -wal of an immutable
  -- database, so one that holds frames (commits not yet checkpointed, as
  -- a build's database has while it runs) is opened the ordinary
  -- read-only way instead. That open reads the frames and takes the
  -- shared lock while a statement runs. The -wal is looked at again once
  -- the immutable open is made, and a frame that has come since sends
  -- the open the ordinary way after all; what is committed after that
  -- look is concurrent with the query.
  -- Decided limit: a database with no -wal that a build checkpoints or
  -- rewrites during the query may be read torn, which a one-shot query
  -- accepts. Only holding its lock would prevent that, and avoiding that
  -- lock is what an immutable open is for.
  local wal = path .. "-wal"
  local function has_frames(): boolean?, string
    local there_status, exists_trouble = Fs.status(wal)
    if there_status == nil then
      return nil, tostring(exists_trouble)
    end
    local there = there_status.exists
    if not there then
      return false, ""
    end
    local wal_stat, wal_stat_trouble = Fs.stat(wal)
    if wal_stat == nil then
      return nil, tostring(wal_stat_trouble)
    end
    return wal_stat.size > 0, ""
  end
  local frames, wal_trouble = has_frames()
  if frames == nil then
    return nil, wal_trouble
  end
  if between ~= nil then
    between()
  end
  local db, open_trouble = Sqlite.open(path, { immutable = not frames })
  if db == nil then
    return nil, open_trouble.message
  end
  if not frames then
    local later, later_trouble = has_frames()
    if later == nil then
      local _, _ = db:close()
      return nil, later_trouble
    end
    if later then
      local _, _ = db:close()
      local again, again_trouble = Sqlite.open(path)
      if again == nil then
        return nil, again_trouble.message
      end
      db = again
    end
  end
  -- No write, no ATTACH, and so no VACUUM INTO, which attaches the file it names.
  local ok, pragma_trouble = db:reads_only()
  if not ok then
    local _, _ = db:close()
    return nil, tostring(pragma_trouble)
  end
  return db, ""
end

--- Said after a refused ATTACH ([`Sqlite.Handle.reads_only`] names one it
--- refuses), or SQLite's "too many attached databases", which is what the
--- attach limit of 0 makes of a VACUUM INTO.
local attach_hint <const> = "\n`cosmic sql` runs one read-only statement on one database, so it cannot " ..
  "attach. Work across files with a short program: open the destination with " ..
  "`Sqlite.open(path, { writable = true })` and run `db:exec(\"ATTACH ...\")`."

--- `reason`, SQLite's, with how to work across files appended where it is the refusal of an ATTACH.
local function attach_hinted(reason: string): string
  if reason:find("too many attached databases", 1, true) ~= nil or reason:find("refuses an ATTACH", 1, true) ~= nil then
    return reason .. attach_hint
  end
  return reason
end

--- The shortest `%g` form that reads back as `x`, marked as a real
--- number with ".0" when it would otherwise read as an integer, as
--- SQLite writes one.
local function real(x: number): string
  local text = string.format("%.17g", x)
  for digits = 15, 16 do
    local shorter = string.format("%." .. tostring(digits) .. "g", x)
    if tonumber(shorter) == x then
      text = shorter
      break
    end
  end
  if text:match("^%-?%d+$") then
    text = text .. ".0"
  end
  return text
end

--- A backslash or control byte inside a cell or a column name, as
--- [`bare.escape`] writes it with `named`.
local function escape(text: string): string
  return bare.escape(text, { named = true })
end

--- Column `index` of `row`, from 1, as the text a row line carries.
local function cell_text(row: Sqlite.Row, index: integer): string
  local kind = row:kind(index)
  if kind == "integer" then
    return string.format("%d", row:integer(index))
  elseif kind == "number" then
    return real(row:number(index))
  elseif kind == "text" then
    return escape(row:text(index))
  elseif kind == "blob" then
    return "X'" .. (row:blob(index):gsub(".", function(byte: string): string
      return string.format("%02X", (assert(byte:byte(), "gsub hands over one byte")))
    end)) .. "'"
  end
  return "\\N"
end

--- How a statement's rows are written: its column names' line, if any,
--- and a row's line, or nil and why when the row has no line in it.
local record Writer
  header: function(names: {string}): string?
  row: function(row: Sqlite.Row, width: integer): string?, string
end

--- The default: a tab-separated line of names, then of each row's cells
--- as [`cell_text`] writes them.
local row_lines: Writer = {
  header = function(names: {string}): string?
    local cells: mut {string} = {}
    for index, name in ipairs(names) do
      cells[index] = escape(name)
    end
    return table.concat(cells, "\t")
  end,
  row = function(row: Sqlite.Row, width: integer): string?, string
    local cells: mut {string} = {}
    for index = 1, width do
      local text = cell_text(row, index)
      cells[#cells + 1] = text
    end
    return table.concat(cells, "\t"), ""
  end,
}

--- A field written `""` when empty, so '' is told from NULL's empty field.
local QUOTE_EMPTY <const>: Csv.FieldOptions = { quote_empty = true }

--- `--to csv`: RFC 4180, a header of the column names, then a record per
--- row: NULL an empty field, '' a quoted empty one (so it is told from
--- NULL), a number as a row line writes it, and text and a blob's bytes as
--- [`Csv.encode_field`] writes them.
local csv_writer: Writer = {
  header = function(names: {string}): string?
    local fields: mut {string} = {}
    for index, name in ipairs(names) do
      fields[index] = Csv.encode_field(name, QUOTE_EMPTY)
    end
    return table.concat(fields, ",")
  end,
  row = function(row: Sqlite.Row, width: integer): string?, string
    local fields: mut {string} = {}
    for index = 1, width do
      local kind = row:kind(index)
      if kind == "null" then
        fields[#fields + 1] = ""
      elseif kind == "integer" or kind == "number" then
        local text = cell_text(row, index)
        fields[#fields + 1] = text
      else
        local text = Csv.encode_field(row:bytes(index), QUOTE_EMPTY)
        fields[#fields + 1] = text
      end
    end
    return table.concat(fields, ","), ""
  end,
}

--- Names made unique as JSON keys, which tell case apart: a name an
--- earlier one already is gets `_2` after it, then `_3` and on.
local function unique(names: {string}): {string}
  local taken: mut {string:boolean} = {}
  local out: mut {string} = {}
  for index, name in ipairs(names) do
    local candidate, number = name, 1
    while taken[candidate] == true do
      number = number + 1
      candidate = name .. "_" .. tostring(number)
    end
    taken[candidate] = true
    out[index] = candidate
  end
  return out
end

--- `row`'s columns as a JSON object, its members under `keys`, each already
--- JSON text, in order: an integer or a real a number, text a string, NULL
--- null. Nil and why for a blob, an infinity, or text that is not UTF-8.
local function object_of(row: Sqlite.Row, keys: {string}): string?, string
  local members: mut {string} = {}
  for index, key in ipairs(keys) do
    local kind = row:kind(index)
    local value: Json.Value = Json.null
    if kind == "integer" then
      value = row:integer(index)
    elseif kind == "number" then
      value = row:number(index)
    elseif kind == "text" then
      value = row:text(index)
    elseif kind == "blob" then
      return nil, "column " .. tostring(index) .. " is a blob, which JSON has no value for; " ..
        "select its hex() or base64()"
    end
    local encoded, trouble = Json.encode(value)
    if encoded == nil then
      return nil, "column " .. tostring(index) .. ": " .. tostring(trouble)
    end
    members[#members + 1] = key .. ":" .. encoded
  end
  return "{" .. table.concat(members, ",") .. "}", ""
end

--- `--to ndjson`: a JSON object per row, its members the columns in
--- order, names made unique; an integer or a real a number, text a
--- string, NULL null. A result of one column named `_json`, as a JSON
--- file's rows have, writes that column's text, a JSON object, as it is,
--- unless `whole` is false: a CSV's own `_json` column is a cell like any other.
--- Nil and why for a blob, an infinity, text or a column name that is not
--- UTF-8, and a `_json` that is not a JSON object's text on one line.
local function ndjson_writer(whole: boolean): Writer
  local keys: {string} = {}
  local unnamable_key: string = ""
  local whole_json: boolean = false
  return {
    header = function(names: {string}): string?
      whole_json = whole and #names == 1 and names[1] == "_json"
      local made: mut {string} = {}
      for index, name in ipairs(unique(names)) do
        local encoded, _ = Json.encode(name)
        if encoded == nil then
          unnamable_key = "column " .. tostring(index) .. "'s name is not UTF-8, which a JSON key must be"
        end
        made[#made + 1] = encoded or ""
      end
      keys = made
      return nil
    end,
    row = function(row: Sqlite.Row, _width: integer): string?, string
      if unnamable_key ~= "" then
        return nil, unnamable_key
      end
      if whole_json then
        local text = if row:kind(1) == "text" then row:text(1) else nil end
        local object, _ = Json.decode_object(text or "")
        if text == nil or text:find("[\r\n]") ~= nil or object == nil then
          return nil, "_json is not a JSON object's text on one line"
        end
        return text, ""
      end
      return object_of(row, keys)
    end,
  }
end

--- The writers `--to` names, each made with whether a result of `_json`
--- alone is whole rows ([`ndjson_writer`]).
local writers: {string: function(whole: boolean): Writer} = {
  csv = function(_whole: boolean): Writer return csv_writer end,
  ndjson = ndjson_writer,
}

--- Runs one statement on `db`, giving `emit` its column names as one
--- line (none for a statement without columns), then each row it yields
--- as one line, the moment it is stepped, each as `writer` writes it
--- (row lines by default). Returns how many rows it
--- yielded, or nil and why when the statement takes a parameter, or
--- SQLite's own reason when it will not prepare or run (a write among
--- them), or `writer`'s reason, after the row's number, when it could not
--- write a row. The lines before a failure have been
--- given by then. `emit` returns false and why when it could not write the line; the
--- statement is stepped no further, and that is the failure returned.
local function stream(db: Sqlite.Handle, statement: string,
                      emit: function(string): boolean, string, writer?: Writer): integer?, string
  local write = writer or row_lines
  local prepared, prepare_trouble = db:prepare(statement)
  if prepared == nil then
    return nil, attach_hinted(tostring(prepare_trouble))
  end
  -- Nothing is bound: a parameter left unbound would read as NULL.
  local wanted = prepared:parameters()
  if wanted > 0 then
    prepared:close()
    return nil, "the statement takes " .. tostring(wanted) ..
      (if wanted == 1 then " parameter" else " parameters" end) .. "; cosmic sql binds none"
  end
  local names = prepared:names()
  local width = #names
  if width > 0 then
    local header = write.header(names)
    if header ~= nil then
      local written, write_trouble = emit(header)
      if not written then
        prepared:close()
        return nil, write_trouble
      end
    end
  end
  local query, query_trouble = prepared:query()
  if query == nil then
    prepared:close()
    return nil, attach_hinted(tostring(query_trouble))
  end
  local rows = 0
  for row in query:each() do
    rows = rows + 1
    local line, refused = write.row(row, width)
    if line == nil then
      local _, _ = query:close()
      prepared:close()
      return nil, "row " .. tostring(rows) .. ": " .. refused
    end
    local written, write_trouble = emit(line)
    if not written then
      local _, _ = query:close()
      prepared:close()
      return nil, write_trouble
    end
  end
  prepared:close()
  local failure = query:failure()
  if failure ~= nil then
    return nil, attach_hinted(tostring(failure))
  end
  return rows, ""
end

--- `stream`'s lines held: the column names' line, if any, then a line
--- per row; nil and why when it failed.
function sql.query(db: Sqlite.Handle, statement: string): {string}?, string
  local lines: mut {string} = {}
  local rows, trouble = stream(db, statement, function(line: string): boolean, string
    lines[#lines + 1] = line
    return true, ""
  end)
  if rows == nil then
    return nil, trouble
  end
  return lines, ""
end

--- Said after a statement that opens with `.`, which SQLite refuses as a
--- syntax error: it is the sqlite3 shell's command (`.tables`, `.schema`), which
--- is no SQL, whatever space or SQL comments come before it (a statement
--- that opens with `--` is read as an option unless `--` ends the options before it); a query of
--- `sqlite_schema` lists what it would, and, where `build_directory` says the
--- database is one of the build directory's, `cosmic cache` the databases.
local function dot_hint(statement: string, build_directory: boolean): string
  local rest = statement
  while true do
    local after = rest:match("^%s+(.*)$") or rest:match("^%-%-[^\n]*\n?(.*)$") or rest:match("^/%*.-%*/(.*)$")
    if after == nil then break end
    rest = after
  end
  if rest:sub(1, 1) ~= "." then return "" end
  return "; a statement opening with `.` is the sqlite3 shell's, not SQL: " ..
    "`SELECT name FROM sqlite_schema WHERE type='table'` names the tables" ..
    (if build_directory then ", and `cosmic cache` lists the databases" else "" end)
end

--- Whether `path`, a database `cosmic sql` reads, is one of the build
--- directory of `root`'s, which `cosmic cache` lists, however it was named:
--- by default, by `--build`, or as a file.
local function in_build_directory(root: string, path: string): boolean
  local directory, _ = build_paths.optional(root)
  local absolute, _ = Fs.absolute(path)
  return directory ~= nil and absolute ~= nil and Fs.within(absolute, directory)
end

--- Rows to stdout; complaints and the summary to stderr.
local standard: sql.Output = {
  out = function(line: string): boolean, string
    local why = log:say(line)
    if why ~= nil then return false, tostring(why) end
    return true, ""
  end,
  err = function(line: string)
    local _, _ = Fs.put(Fs.stderr, line .. "\n")
  end,
  summary = function(detail: string)
    local _, _ = logger.summary("sql", detail)
  end,
}

--- A table name from a file name: its stem (without the last
--- extension), each run of anything but a letter, digit or underscore
--- an underscore, and a leading underscore when it would begin with a
--- digit. `data` when nothing is left.
local function stem_of(path: string): string
  local base = assert(path:match("[^/]*$"), "the pattern matches an empty tail at worst")
  local stem = base:match("^(.+)%.[^.]*$") or base
  stem = stem:gsub("[^%w_]+", "_")
  if stem == "" or stem == "_" then
    return "data"
  end
  if stem:match("^%d") then
    stem = "_" .. stem
  end
  return stem
end

--- The extensions a SQLite database is commonly given, lower-cased.
local DATABASE_EXTENSIONS <const>: {string:boolean} = { db = true, db3 = true, sqlite = true, sqlite3 = true }

--- What a complaint and the summary call a file `-`.
local STDIN <const> = "standard input"

--- A file word's table name, "" for none, and its path: `<name>=<file>`
--- where letters, digits and underscores come before the first `=`, so a
--- file with an `=` in its name is written `./x=y.json`.
local function named_file(word: string): string, string
  local name, path = word:match("^([%w_]+)=(.*)$")
  if name ~= nil and path ~= nil then
    return name, path
  end
  return "", word
end

--- The words a SQLite statement opens with, lower-cased.
local OPENERS <const>: {string:boolean} = {
  alter = true, analyze = true, attach = true, begin = true, commit = true, create = true, delete = true,
  detach = true, drop = true, ["end"] = true, explain = true, insert = true, pragma = true, reindex = true,
  release = true, replace = true, rollback = true, savepoint = true, select = true, update = true,
  vacuum = true, values = true, with = true,
}

--- Whether `word` opens as a statement and goes on: "select" alone is the
--- first word of an unquoted one.
local function opens_a_statement(word: string): boolean
  local opener = word:match("^%s*(%a+)[%s;(]")
  return opener ~= nil and OPENERS[opener:lower()] == true
end

--- Whether a file of the name is there. A statement can be too long to be
--- a path, which is no file either.
local function is_there(path: string): boolean
  local status, _ = Fs.status(path)
  return status ~= nil and status.exists
end

--- Whether `path`'s extension is a data file's or a database's.
local function has_known_extension(path: string): boolean
  local extension = path:match("%.([^./]+)$")
  local format, _ = dataset.format_of(path)
  return format ~= nil or (extension ~= nil and DATABASE_EXTENSIONS[extension:lower()] == true)
end

--- Whether `word`, a line's first, is its statement rather than a file. It
--- is a file when it names one that is there; and a statement when it
--- opens as SQL, an SQL comment or a sqlite3 shell command (`.tables`)
--- does, or holds what SQL has and few file names do, a space, `;` or `(`,
--- and no extension of a file's at its end.
local function is_statement(word: string): boolean
  local _, path = named_file(word)
  if path == "-" then return false end
  if word:sub(1, 1) == "-" then return true end
  if is_there(path) then return false end
  return opens_a_statement(word) or word:match("^%.%a+$") ~= nil or
    (word:find("[%s;(]") ~= nil and not has_known_extension(word))
end

--- The statement a line's words hold, "" for none, and the files after
--- it, which are all of the words where the first is a file. Nil and why
--- when a word after the first is a statement, or a line without one names
--- first a file that is not there, as an unquoted statement does.
local function split_words(words: {string}): string?, {string}, string
  local first = words[1]
  if first == nil then return "", {}, "" end
  local statement = if is_statement(first) then first else "" end
  local files: mut {string} = {}
  for index, word in ipairs(words) do
    if index > 1 or statement == "" then
      if index > 1 and opens_a_statement(word) and not is_there(word) then
        return nil, {}, "give one statement, quoted as one argument, before its files"
      end
      files[#files + 1] = word
    end
  end
  if statement == "" then
    local _, path = named_file(first)
    if path ~= "-" and path ~= "" and not is_there(path) then
      return nil, {}, "no such file: " .. bare.escape(path) .. "; a statement is quoted as one argument"
    end
  end
  return statement, files, ""
end

--- The files a line names, each with the `--as`, `--at` and `--raw` that
--- follow it and come before the next: `a.json --at '$.rows' b.jsonl` reads
--- a's rows from `$.rows` and b whole. A line's only file has those
--- anywhere on the line. `lead` is how many words come before the files.
--- Nil and why for an option before the first of several files or given
--- twice for one, an unknown format, a bad path, or standard input twice.
local function read_inputs(files: {string}, parsed: Flags.Parsed, lead: integer): {sql.Input}?, string
  local inputs: mut {sql.Input} = {}
  local stdin_seen = false
  for _, word in ipairs(files) do
    local name, path = named_file(word)
    if name ~= "" and not name:match("^[%a_]") then
      return nil, "a table name begins with a letter or underscore, not " .. name
    end
    if path == "" then
      return nil, "a file's name is empty"
    end
    local input: sql.Input = { label = path, table = "", format = "", path = path, named = name ~= "" }
    if path == "-" then
      if stdin_seen then
        return nil, "standard input can be read once; a second - would find it empty"
      end
      stdin_seen = true
      input.path, input.label = nil, STDIN
    end
    local stem = if path == "-" then "stdin" else stem_of(path) end
    input.table = if name ~= "" then name else stem end
    inputs[#inputs + 1] = input
  end
  local counts: mut {string:integer} = {}
  for index, name in ipairs(parsed.given) do
    local count = (counts[name] or 0) + 1
    counts[name] = count
    if name == "--as" or name == "--at" or name == "--raw" then
      local before = (parsed.after[index] or 0) - lead
      local input = inputs[if #inputs == 1 then 1 else before end]
      if input == nil then
        return nil, name .. " follows the file it is for: `<file> " .. name .. " ...`"
      end
      local listed = parsed.all[name]
      local value = if listed ~= nil then listed[count] or "" else "" end
      if (name == "--as" and input.format ~= "") or (name == "--at" and input.at ~= nil) or
          (name == "--raw" and input.raw == true) then
        return nil, name .. " is given twice for " .. input.label
      end
      if name == "--raw" then
        input.raw = true
      elseif name == "--as" then
        if dataset.about(value) == nil then
          return nil, "dataset: no format " .. bare.shown(value) .. " (known: " .. table.concat(dataset.names(), ", ") .. ")"
        end
        input.format = value
      else
        local steps, refused = Json.from_path(value)
        if steps == nil then
          local query, _ = Json.query(value)
          local why = if query ~= nil then "--at names one value, and `*` and `..` can match many"
            else tostring(refused) end
          return nil, "--at " .. bare.shown(value) .. ": " .. (why:gsub("^json: ", ""))
        end
        input.at = steps
      end
    end
  end
  return inputs, ""
end

--- Why two of `inputs` would load as tables of the same name, case aside;
--- "" when none would.
local function clash_of(inputs: {sql.Input}): string
  local seen: mut {string:string} = {}
  for _, input in ipairs(inputs) do
    local other = seen[input.table:lower()]
    if other ~= nil then
      return "two tables are named " .. input.table .. " (" .. other .. " and " .. input.label ..
        "); name one: <name>=<file>"
    end
    seen[input.table:lower()] = input.label
  end
  return ""
end

--- Gives each input with no `--as` the format its file's extension names;
--- "" or why when standard input has none, or a file no format reads.
local function find_formats(inputs: {sql.Input}): string
  for _, input in ipairs(inputs) do
    if input.format == "" then
      local input_path = input.path
      if input_path == nil then
        return "standard input has no extension to read a format from; " ..
          "give --as (" .. table.concat(dataset.names(), ", ") .. ") after its -"
      end
      local format, why = dataset.format_of(input_path)
      if format ~= nil then
        input.format = format
      else
        -- A file that cannot be read (missing, not readable, or a
        -- directory) keeps no format: its read fails first and names why, as a missing
        -- `.json`'s does, rather than its extension.
        local st, _ = Fs.stat(input_path)
        local readable = if st ~= nil and st.kind ~= "dir" then Fs.open_read(input_path) else nil end
        if readable ~= nil then
          local _, _ = readable:close()
          -- A name that says database, on a file that is not one.
          local extension = (input_path:match("%.([^./]+)$") or ""):lower()
          local not_one = if DATABASE_EXTENSIONS[extension] == true then
            "; a SQLite database is read as itself, but this file does not open with its header" else "" end
          return input.label .. ": " .. why .. "; or give --as after it" .. not_one
        end
      end
    end
  end
  return ""
end

--- `text` with a control byte as `\xHH`, so a name or a sample never
--- moves the terminal.
local function plain(text: string): string
  return bare.escape(text)
end

--- Loaded tables' names of columns, for a hint: one table's columns as
--- "a, b, c", several as "t: a, b; u: c".
local function column_lists(tables: {dataset.Table}): string
  if #tables == 1 then
    return plain(table.concat(tables[1].columns, ", "))
  end
  local parts: mut {string} = {}
  for _, each in ipairs(tables) do
    parts[#parts + 1] = plain(each.name .. ": " .. table.concat(each.columns, ", "))
  end
  return table.concat(parts, "; ")
end

--- SQLite's `trouble` with what would have helped appended: the columns
--- there are after `no such column`, the tables after `no such table`.
--- Anything else as it was.
local function hinted(trouble: string, tables: {dataset.Table}): string
  if trouble:find("^no such column") then
    return trouble .. "; columns: " .. column_lists(tables)
  elseif trouble:find("^no such table") then
    local names: mut {string} = {}
    for _, each in ipairs(tables) do
      names[#names + 1] = each.name
    end
    return trouble .. "; tables: " .. table.concat(names, ", ")
  end
  return trouble
end

--- The lines that describe the loaded tables, for data files with no
--- statement: per table its name and row count, each column with the
--- SQLite types stored in it (`integer`, `real`, `text`, `null`, joined
--- by `|`; none for a table without rows), and the first row as JSON,
--- cut at 200 bytes. Nil and why when SQLite fails.
local function describe(db: Sqlite.Handle, tables: {dataset.Table}): {string}?, string
  local lines: mut {string} = {}
  for _, each in ipairs(tables) do
    lines[#lines + 1] = each.name .. ": " .. tostring(each.count) .. (if each.count == 1 then " row" else " rows" end)
    local width = 0
    for _, column in ipairs(each.columns) do
      width = math.max(width, #plain(column))
    end
    local from = " FROM " .. Sqlite.identifier(each.name)
    for _, column in ipairs(each.columns) do
      local rows, trouble = db:rows("SELECT DISTINCT typeof(" .. Sqlite.identifier(column) .. ")" .. from ..
          " ORDER BY 1")
      if rows == nil then
        return nil, tostring(trouble)
      end
      local types: mut {string} = {}
      for _, row in ipairs(rows) do
        types[#types + 1] = row:text(1)
      end
      local name = plain(column)
      local line = "  " .. name .. string.rep(" ", width - #name) .. "  " .. (if #types > 0 then table.concat(types, "|") else "-" end)
      local original = each.renamed[column]
      if original ~= nil then
        line = line .. "  (the key " .. plain(Json.quote(original)) .. ")"
      end
      lines[#lines + 1] = line
    end
    local sample, trouble = db:rows("SELECT " .. (if each.whole_rows then '"_json"' else "*" end) .. from .. " LIMIT 1")
    if sample == nil then
      return nil, tostring(trouble)
    end
    local first_sample = sample[1]
    if first_sample ~= nil then
      local object = first_sample:as_text(1)
      if not each.whole_rows then
        local keys: mut {string} = {}
        for index, column in ipairs(each.columns) do
          keys[index] = Json.quote(column)
        end
        local made, why = object_of(first_sample, keys)
        if made == nil then
          return nil, why
        end
        object = made
      end
      local text = plain(object or "")
      if #text > 200 then
        text = text:sub(1, 200) .. "..."
      end
      lines[#lines + 1] = "  sample: " .. text
    end
  end
  return lines, ""
end

--- The bytes every SQLite database file opens with.
local SQLITE_HEADER <const> = "SQLite format 3\0"

--- Whether `path` is a regular file that opens with the SQLite header:
--- a database, whatever its extension (`.db`, `.sqlite`, none). A FIFO is
--- never read, so the look cannot wait.
local function is_database(path: string): boolean
  local st, _ = Fs.stat(path)
  if st == nil or st.kind ~= "file" or st.size < #SQLITE_HEADER then return false end
  local opened, _ = Fs.open_read(path)
  if opened == nil then return false end
  local file <close> = opened
  local head, _ = Fs.take(file.fd, #SQLITE_HEADER)
  return head == SQLITE_HEADER
end

--- The one of `inputs` that is a SQLite database, read as itself rather than
--- loaded as data; nil and "" when none is, and nil and why when it is given
--- with another file or with what only a data file takes.
local function database_of(inputs: {sql.Input}): sql.Input?, string
  local found: sql.Input? = nil
  for _, input in ipairs(inputs) do
    local path, text = input.path, input.text
    if (path ~= nil and is_database(path)) or (text ~= nil and text:sub(1, #SQLITE_HEADER) == SQLITE_HEADER) then
      found = input
      break
    end
  end
  if found == nil then return nil, "" end
  local extra: string? = nil
  if #inputs > 1 then
    extra = "joins no other file: data files load into a database of their own"
  elseif found.named then
    extra = "keeps its own table names, so takes no name="
  elseif found.format ~= "" or found.at ~= nil or found.raw == true then
    extra = "takes no --as, --at or --raw, which read a data file"
  end
  if extra ~= nil then
    return nil, found.label .. " is a SQLite database, which " .. extra .. "; give it alone"
  end
  return found, ""
end

--- What [`describe_database`] found.
local record Described
  --- The lines to print.
  lines: {string}
  tables: integer
  views: integer
end

--- The lines that describe a database's tables and views, for a
--- line with no statement, as [`describe`] does for data files: per table its name and row count, then each column
--- with its declared type (`-` for none); one that cannot be read says
--- why in its line. Nil and why when the schema cannot be read.
local function describe_database(db: Sqlite.Handle): Described?, string
  local names, trouble = db:rows("SELECT name, type FROM sqlite_schema " ..
      "WHERE type IN ('table', 'view') AND substr(name, 1, 7) <> 'sqlite_' ORDER BY name")
  if names == nil then return nil, tostring(trouble) end
  local lines: mut {string} = {}
  local tables, views = 0, 0
  for _, row in ipairs(names) do
    local name = row:text(1)
    if row:text(2) == "view" then views = views + 1 else tables = tables + 1 end
    -- One that cannot be read (a view over a dropped table, a virtual
    -- table of a module not built in) says why, and the rest still list.
    local counted, count_trouble = db:rows("SELECT count(*) FROM " .. Sqlite.identifier(name))
    local first = if counted ~= nil then counted[1] else nil end
    if first == nil then
      lines[#lines + 1] = plain(name) .. ": unreadable: " .. plain(tostring(count_trouble))
    else
      local count = first:integer(1)
      lines[#lines + 1] = plain(name) .. ": " .. tostring(count) .. (if count == 1 then " row" else " rows" end)
      local columns, _ = db:rows("SELECT name, type FROM pragma_table_info(" .. Sqlite.literal(name) .. ")")
      local width = 0
      for _, column in ipairs(columns or {}) do
        width = math.max(width, #plain(column:text(1)))
      end
      for _, column in ipairs(columns or {}) do
        local column_name, declared = plain(column:text(1)), column:text(2)
        lines[#lines + 1] = "  " .. column_name .. string.rep(" ", width - #column_name) .. "  " ..
          (if declared ~= "" then plain(declared) else "-" end)
      end
    end
  end
  return { lines = lines, tables = tables, views = views }, ""
end

--- Loads each data file into an in-memory database, then runs `statement`,
--- or prints the schema when it is "". 5 for a file it cannot read or load,
--- or a statement that fails.
local function run_files(inputs: {sql.Input}, statement: string, to: sql.Output,
                         summarize: function(detail: string),
                         complain: function(line: string),
                         make: (function(whole: boolean): Writer)?): integer
  local labels: mut {string} = {}
  for index, input in ipairs(inputs) do
    labels[index] = input.label
  end
  local source = table.concat(labels, ", ")
  local opened, memory_trouble = Sqlite.memory()
  if opened == nil then
    complain(tostring(memory_trouble))
    return 5
  end
  local db: Sqlite.Handle = opened
  local function fail(why: string): integer
    local _, _ = db:close()
    complain(why)
    return 5
  end
  local tables: mut {dataset.Table} = {}
  for _, input in ipairs(inputs) do
    local text, path = input.text, input.path
    if text == nil and path ~= nil then
      local read, read_trouble = Fs.read(path)
      -- A failure names its file.
      if read == nil then return fail(tostring(read_trouble)) end
      text = read
    end
    text = assert(text, "standard input is read before its input is loaded")
    local loaded, load_trouble = dataset.load_text(db, input.table, input.format, text,
      { at = input.at, raw = input.raw }, input.path)
    if loaded == nil then
      return fail(input.label .. ": " .. load_trouble)
    end
    tables[#tables + 1] = loaded
  end
  -- The tables are the data's own, and the statement may not change them,
  -- nor attach a file (which VACUUM INTO does too, creating it).
  local guarded, guard_trouble = db:reads_only()
  if not guarded then
    return fail(tostring(guard_trouble))
  end
  local counted: string
  if statement == "" then
    local lines, describe_trouble = describe(db, tables)
    if lines == nil then
      return fail(source .. ": " .. hinted(describe_trouble, tables))
    end
    for _, line in ipairs(lines) do
      local written, write_trouble = to.out(line)
      if not written then
        return fail(source .. ": " .. write_trouble)
      end
    end
    counted = tostring(#tables) .. (if #tables == 1 then " table" else " tables" end)
  else
    local whole = true
    for _, each in ipairs(tables) do
      if not each.whole_rows then
        for _, column in ipairs(each.columns) do
          if column:lower() == "_json" then whole = false end
        end
      end
    end
    local writer = if make ~= nil then make(whole) else nil end
    local rows, statement_trouble = stream(db, statement, to.out, writer)
    if rows == nil then
      return fail(source .. ": " .. hinted(statement_trouble, tables) .. dot_hint(statement, false))
    end
    counted = tostring(rows) .. (if rows == 1 then " row" else " rows" end)
  end
  local _, _ = db:close()
  summarize(counted .. " from " .. source)
  return 0
end

--- Said after SQLite's `reason` where it is a table that is not there: the
--- line that lists the database's, `named` as the line names it.
local function table_hint(reason: string, named: string): string
  if reason:find("^no such table") == nil then return "" end
  return "; `cosmic sql " .. named .. "` lists the tables"
end

--- Runs `statement` on the database `source` names, or describes its tables
--- when it is "", as [`sql.run`] says. `build` is whether that is the build's
--- working database, `root` the directory whose build directory it may be in.
local function run_database(source: sql.Source, statement: string, root: string, build: boolean, to: sql.Output,
                            summarize: function(detail: string),
                            complain: function(line: string),
                            make: (function(whole: boolean): Writer)?): integer
  local opened, open_trouble = sql.open(source)
  if opened == nil then
    complain(source.name .. ": " .. open_trouble)
    return 5
  end
  local db: Sqlite.Handle = opened
  -- A debugging read: another tool's working database is read as it
  -- is, unlike every other verb ([`work.tell_other_schema`]), but said.
  if build then
    local other, _ = work.other_schema(db)
    if other ~= nil then
      complain(source.name .. " is of schema " .. other ..
          ", not this tool's; reading it as it is, as another tool wrote it")
    end
  end
  if statement == "" then
    local described, describe_trouble = describe_database(db)
    local _, _ = db:close()
    if described == nil then
      complain(source.name .. ": " .. describe_trouble)
      return 5
    end
    for _, line in ipairs(described.lines) do
      local written, write_trouble = to.out(line)
      if not written then
        complain(source.name .. ": " .. write_trouble)
        return 5
      end
    end
    local counted = tostring(described.tables) .. (if described.tables == 1 then " table" else " tables" end)
    if described.views > 0 then
      counted = counted .. " and " .. tostring(described.views) .. (if described.views == 1 then " view" else " views" end)
    end
    summarize(counted .. " from " .. source.name)
    return 0
  end
  local writer = if make ~= nil then make(true) else nil end
  local rows, trouble = stream(db, statement, to.out, writer)
  local _, _ = db:close()
  if rows == nil then
    local named = if build then "--build" elseif source.name == STDIN then "-" else bare.escape(source.name) end
    complain(source.name .. ": " .. trouble .. table_hint(trouble, named) .. dot_hint(statement, in_build_directory(root, source.path)))
    return 5
  end
  summarize(tostring(rows) .. (if rows == 1 then " row" else " rows" end) .. " from " .. source.name)
  return 0
end

--- `cosmic sql ['<statement>'] [<file>...]`, or with `--build`: runs the
--- statement read-only against the files, or the database [`sql.source`]
--- names where there is none, prints its rows, and returns the exit code: 0
--- when it ran (no rows is not a failure), 5 when a file, the database or
--- the statement failed, 2 for a command line it cannot read.
--- @param argv the command line, `sql` at slot 1
--- @param root the directory whose build directory holds the databases; the working
---   directory when nil
--- @param output where rows, complaints and the summary go; stdout and
---   stderr when nil
--- @param stdin standard input for a file `-`; the process's own ([`bare.stdin`]) when nil
function sql.run(argv: {string}, root?: string, output?: sql.Output, stdin?: bare.Stdin): integer
  local started = Clock.monotonic_ns()
  local to = output or standard
  local function complain(line: string)
    to.err("cosmic: sql: " .. TerminalText.lines(line))
  end
  local function summarize(detail: string)
    to.summary(detail .. ", " .. clock.took(started))
  end
  local refuse = Flags.refuser(Verb, "cosmic sql", complain)
  local parsed, parse_trouble = Flags.parse(argv, 2, spec)
  if parsed == nil then
    return refuse(tostring(parse_trouble))
  end
  local statement, files, words_trouble = split_words(parsed.words)
  if statement == nil then
    return refuse(words_trouble)
  end
  local make: (function(whole: boolean): Writer)? = nil
  local as_json = parsed.set["--json"] == true
  local format = if as_json then "ndjson" else parsed.values["--to"] end
  if format ~= nil then
    local given = #(parsed.all["--to"] or {})
    if given > 1 or as_json and given > 0 then
      return refuse(if as_json then "give --json or --to, not both" else "give --to once" end)
    end
    if statement == "" then
      return refuse((if as_json then "--json" else "--to" end) .. " writes a statement's rows: give one")
    end
    -- Flags.parse held --to to its choices, the writers' names.
    make = assert(writers[format])
  end
  local build = parsed.set["--build"] == true
  if build and #files > 0 then
    return refuse("--build asks the build's own database, so takes no file")
  end
  if statement == "" and #files == 0 and not build then
    return refuse("give a statement, quoted as one argument, or a file to describe")
  end
  if #files == 0 then
    for _, option in ipairs({ "--as", "--at", "--raw" }) do
      if parsed.all[option] ~= nil or parsed.set[option] == true then
        return refuse(option .. " is for a file: name one after the statement")
      end
    end
  end
  if root == nil then
    local here, trouble = Fs.absolute(".")
    if here == nil then
      complain(tostring(trouble))
      return 5
    end
    root = here
  end
  if #files == 0 then
    local source, source_trouble = sql.source(root, build)
    if source == nil then
      return refuse(source_trouble)
    end
    return run_database(source, statement, root, build, to, summarize, complain, make)
  end
  local inputs, inputs_trouble = read_inputs(files, parsed, if statement == "" then 0 else 1 end)
  if inputs == nil then
    return refuse(inputs_trouble)
  end
  for _, input in ipairs(inputs) do
    if input.path == nil then
      local text, read_trouble = bare.read_all(stdin or bare.stdin)
      if text == nil then
        complain(read_trouble)
        return 5
      end
      input.text = text
    end
  end
  local database, database_trouble = database_of(inputs)
  if database_trouble ~= "" then
    return refuse(database_trouble)
  end
  if database == nil then
    local clash = clash_of(inputs)
    if clash ~= "" then
      return refuse(clash)
    end
    local format_trouble = find_formats(inputs)
    if format_trouble ~= "" then
      return refuse(format_trouble)
    end
    return run_files(inputs, statement, to, summarize, complain, make)
  end
  local path = database.path
  if path ~= nil then
    return run_database({ name = database.label, path = path }, statement, root, false, to, summarize, complain, make)
  end
  -- SQLite opens a database by its path.
  local kept, spool_trouble = Flags.spool(database.text or "", "stdin.db")
  if kept == nil then
    complain(tostring(spool_trouble))
    return 5
  end
  local spool <close> = kept
  return run_database({ name = database.label, path = spool.path }, statement, root, false, to, summarize, complain, make)
end

--- The `sql` verb as [`cmd/cosmic/verb_list.tl`] lists it. Never stale-checked,
--- not even after a refused command line: a staleness check
--- stages the tree, and this verb reads the build directory's databases
--- and nothing of the tree (cmd/cosmic/verbs_store_test.tl's
--- test_sql_never_stages_the_tree).
sql.spec = {
  name = "sql",
  guide = "questions about a data file",
  tests = { "cmd.cosmic.sql_test", "cmd.cosmic.sql_tool_test" },
  run = function(argv: {string}): integer return sql.run(argv) end,
  bare = false,
  reads = true,
  recheck_on_refusal = false,
  takes = "one statement and any number of files",
}

return sql
