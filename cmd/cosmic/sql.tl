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
--- `--from <file|->` asks the same of a data file instead of a database.
--- Each `--from` is loaded as a table of an in-memory database
--- ([`internal.build.dataset`] says how: the columns, how a value is stored, a
--- JSON row's `_json` column), and the statement runs on that, under the same
--- read-only guard, with the same rows and summary. `--as <format>`,
--- `--at '<path>'` and `--raw` belong to the `--from` they follow. With
--- no statement the verb prints each table's name, row count, columns
--- with the SQLite types seen, and a sample row. `no such column` and
--- `no such table` list the names that exist. The database
--- is built from the data alone, so no build directory is read.

local build_paths = require("internal.build.paths")
local Verb = require("cmd.cosmic.help.sql")
local Clock = require("cosmic.clock")
local Csv = require("cosmic.csv")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local bare = require("internal.build.bare")
local clock = require("internal.build.clock")
local dataset = require("internal.build.dataset")
local logger = require("internal.build.logger")
local verb_spec = require("cmd.cosmic.verb_spec")
local work = require("internal.build.work")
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
    --- The database file; nil for the binary's own database.
    path?: string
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

  --- One `--from`: a data file to load as a table.
  record Input
    --- The file; nil for standard input.
    mut path: string?
    --- What a complaint calls it: the path, or "standard input".
    mut label: string
    --- The table's name.
    mut table: string
    --- The format's name, as [`dataset.read`] takes it.
    mut format: string
    --- Where in the document the rows are; nil for all of it.
    mut at?: Json.Steps
    --- Keep every cell of a CSV or TSV as text.
    mut raw?: boolean
  end

  --- A database `open` made read-only.
  record Opened
    db: Sqlite.Handle
    --- Whether the caller closes it: the binary's own database is the
    --- store's, borrowed, and is left open.
    owned: boolean
  end
end

--- The options `cosmic sql` takes: each names a database, and at most
--- one may be given.
local spec = Verb.spec or {}

--- The database a command line names under `root`, the working
--- directory: `--db <path>`, `--build` (its build directory's
--- build.db), `--store` (the binary's own database), or, with none of
--- them, the project's own cosmic.db when there is one and the binary's
--- own otherwise, each named by its path. Nil
--- and why when the line gives more than one of them, or one of them
--- twice, or `--db` names the empty path.
function sql.source(root: string, parsed: Flags.Parsed): sql.Source?, string
  local named: mut {string} = {}
  for _, option in ipairs(parsed.given) do
    if option == "--db" or option == "--build" or option == "--store" then
      named[#named + 1] = option
    end
  end
  if #named > 1 then
    return nil, "name one database, not " .. table.concat(named, " and ")
  end
  local chosen = parsed.values["--db"]
  if chosen ~= nil then
    if chosen == "" then
      return nil, "--db needs a path, not an empty one"
    end
    if chosen == "-" then
      -- Kept in a file by [`sql.run`] before it opens it, since SQLite opens a database by its path.
      return { name = "standard input", path = "-" }, ""
    end
    return { name = chosen, path = chosen }, ""
  end
  local within = "; the build directory is the working directory's, " ..
    "never a project's above it"
  if parsed.set["--build"] == true then
    local directory, trouble = build_paths.directory(root)
    if directory == nil then return nil, trouble end
    local working = build_paths.under(directory).working
    return { name = working, path = working, hint = working .. within }, ""
  end
  if parsed.set["--store"] == true then
    return { name = "the binary's own database" }, ""
  end
  local directory, directory_trouble = build_paths.optional(root)
  if directory == nil then
    if directory_trouble ~= "" then return nil, directory_trouble end
    return { name = "the binary's own database" }, ""
  end
  local project = build_paths.under(directory).projection
  local present_status, trouble = Fs.status(project)
  if present_status == nil then
    return nil, tostring(trouble)
  end
  local present = present_status.exists
  if present then
    return { name = project, path = project }, ""
  end
  return { name = "the binary's own database" }, ""
end

--- A handle on the source's database that SQLite will not let write.
--- A file is opened read-only and held to queries
--- ([`Sqlite.Handle.reads_only`]); the binary's own database is the
--- store's connection, which the store holds to queries already.
--- Nil and why when the file is missing, is not a regular file (after
--- following symbolic links: SQLite would wait forever on a FIFO), or
--- will not open.
function sql.open(source: sql.Source, between?: function()): sql.Opened?, string
  local named = source.path
  if named == nil then
    local all = Store.databases()
    local db = all[#all]
    if db == nil then
      return nil, "this binary carries no database"
    end
    return { db = db, owned = false }, ""
  end
  local path: string = named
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
    return nil, tostring(open_trouble)
  end
  if not frames then
    local later, later_trouble = has_frames()
    if later == nil then
      local _, _ = db:close()
      return nil, later_trouble
    end
    if later then
      local _, _ = db:close()
      db, open_trouble = Sqlite.open(path)
      if db == nil then
        return nil, tostring(open_trouble)
      end
    end
  end
  -- No write, no ATTACH, and so no VACUUM INTO, which attaches the file it names.
  local ok, pragma_trouble = db:reads_only()
  if not ok then
    local _, _ = db:close()
    return nil, tostring(pragma_trouble)
  end
  return { db = db, owned = true }, ""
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
--- string, NULL null. A result of one column named `_json`, as `--from`
--- gives each row of JSON, writes that column's text, a JSON object, as it is,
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
--- write a row. `refusal_hint` follows SQLite's reason where the
--- authorizer refused the statement. The lines before a failure have been
--- given by then. `emit` returns false and why when it could not write the line; the
--- statement is stepped no further, and that is the failure returned.
local function stream(db: Sqlite.Handle, statement: string,
                      emit: function(string): boolean, string, writer?: Writer,
                      refusal_hint?: string): integer?, string
  local write = writer or row_lines
  local prepared, prepare_trouble = db:prepare(statement)
  if prepared == nil then
    if prepare_trouble.code == Sqlite.AUTH and refusal_hint ~= nil then
      return nil, tostring(prepare_trouble) .. refusal_hint
    end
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

--- Said after a failure from the binary's own database, whose
--- authorizer lets a query and a PRAGMA that reads through (its refusal
--- is SQLite's bare "not authorized").
local store_hint = "; the binary's own database answers a query and a PRAGMA that reads " ..
  "(`PRAGMA table_info(<table>)`, `PRAGMA index_list(<table>)`), and refuses every write"

--- Said after a statement that opens with `.`, which SQLite refuses as a
--- syntax error: it is the sqlite3 shell's command (`.tables`, `.schema`), which
--- is no SQL, whatever space or SQL comments come before it (a statement
--- that opens with `--` is read as an option unless `--` ends the options before it); a query of
--- `sqlite_schema` lists what it would, and, where `build_directory` says the
--- database is one of the build directory's, `cosmic db` what each table holds.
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
    (if build_directory then ", and `cosmic db` says what each holds" else "" end)
end

--- Whether `path`, a database `cosmic sql` reads, is one of the build
--- directory of `root`'s, which `cosmic db` reports on, however it was named:
--- by default, by `--build`, or by `--db`.
local function in_build_directory(root: string, path?: string): boolean
  if path == nil then return false end
  local directory, _ = build_paths.optional(root)
  local absolute, _ = Fs.absolute(path)
  return directory ~= nil and absolute ~= nil and Fs.within(absolute, directory)
end

--- Rows to stdout; complaints and the summary to stderr.
local standard: sql.Output = {
  out = function(line: string): boolean, string
    return log:say(line)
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

--- The `--from`s a command line names, each with the `--as`, `--at` and
--- `--raw` that follow it and before the next `--from`: `--from a.json --at
--- '$.rows' --from b.jsonl` reads a's rows from `$.rows` and b whole. A
--- `--from` is `<file>`, `<name>=<file>` (a name of letters, digits and
--- underscores before the first `=`, so a file with an `=` in its name
--- is written `./x=y.json`), or `-` for standard input, which has no
--- extension and so needs `--as`. The format is `--as`, else the file's
--- extension. Nil and why when a line names none of them, gives `--as`
--- or `--at` before any `--from`, names an unknown format or a bad
--- path, two tables the same name (case aside), or a file no format
--- reads.
local function read_inputs(parsed: Flags.Parsed): {sql.Input}?, string
  local inputs: mut {sql.Input} = {}
  local given_as: {integer:boolean} = {}
  local given_at: {integer:boolean} = {}
  local given_raw: mut {integer:boolean} = {}
  local stdin_seen = false
  local seen: mut {string:integer} = {}
  local counts: mut {string:integer} = {}
  for _, name in ipairs(parsed.given) do
    local index = (counts[name] or 0) + 1
    counts[name] = index
    local listed = parsed.all[name]
    local value = if listed ~= nil then listed[index] else nil end
    if name == "--from" then
      assert(value ~= nil, "Flags.parse gives each --from its value")
      local label = value
      local table_name: string?
      local given_name, rest = value:match("^([%w_]+)=(.*)$")
      if given_name ~= nil and rest ~= nil then
        if not given_name:match("^[%a_]") then
          return nil, "a table name begins with a letter or underscore, not " .. given_name
        end
        table_name, label = given_name, rest
      end
      if label == "" then
        return nil, "--from needs a file, not an empty one"
      end
      local input: sql.Input = { label = label, table = "", format = "", path = label }
      if label == "-" then
        if stdin_seen then
          return nil, "standard input can be read once; a second --from - would find it empty"
        end
        stdin_seen = true
        input.path, input.label = nil, "standard input"
      end
      local from = input.path
      input.table = table_name or (from and stem_of(from) or "stdin")
      local clash = seen[input.table:lower()]
      if clash ~= nil then
        return nil, "two tables are named " .. input.table .. " (" ..
          assert(inputs[clash], "a table seen has its input").label .. " and " .. input.label .. "); name one: --from <name>=<file>"
      end
      inputs[#inputs + 1] = input
      seen[input.table:lower()] = #inputs
    elseif name == "--raw" then
      local input = inputs[#inputs]
      if input == nil then
        return nil, "--raw belongs to the --from before it; give --from first"
      end
      if given_raw[#inputs] == true then
        return nil, "--raw is given twice for " .. input.label
      end
      given_raw[#inputs] = true
      input.raw = true
    elseif name == "--as" or name == "--at" then
      local input = inputs[#inputs]
      if input == nil then
        return nil, name .. " belongs to the --from before it; give --from first"
      end
      assert(value ~= nil, "Flags.parse gives each --as and --at its value")
      local given = name == "--as" and given_as or given_at -- checked: and_ternary
      if given[#inputs] == true then
        return nil, name .. " is given twice for " .. input.label
      end
      given[#inputs] = true
      if name == "--as" then
        if dataset.about(value) == nil then
          return nil, "dataset: no format " .. value .. " (known: " .. table.concat(dataset.names(), ", ") .. ")"
        end
        input.format = value
      else
        local steps, refused = Json.from_path(value)
        if steps == nil then
          local query, _ = Json.query(value)
          local why = if query ~= nil then "--at names one value, and `*` and `..` can match many"
            else tostring(refused) end
          return nil, "--at " .. value .. ": " .. (why:gsub("^json: ", ""))
        end
        input.at = steps
      end
    end
  end
  for _, input in ipairs(inputs) do
    if input.format == "" then
      local input_path = input.path
      if input_path == nil then
        return nil, "standard input has no extension to read a format from; " ..
          "give --as (" .. table.concat(dataset.names(), ", ") .. ") after its --from -"
      end
      local format, why = dataset.format_of(input_path)
      if format ~= nil then
        input.format = format
      else
        -- A file that cannot be read (missing, or not readable) keeps no
        -- format: its read fails first and names why, as a missing
        -- `.json`'s does, rather than its extension.
        local readable, _ = Fs.open_read(input_path)
        if readable ~= nil then
          local _, _ = readable:close()
          -- A name that says database, on a file that is not one.
          local extension = (input_path:match("%.([^./]+)$") or ""):lower()
          local not_one = if DATABASE_EXTENSIONS[extension] == true then
            "; a SQLite database is read as itself, but this file does not open with its header" else "" end
          return nil, input.label .. ": " .. why .. "; or give --as after its --from" .. not_one
        end
      end
    end
  end
  return inputs, ""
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

--- The lines that describe the loaded tables, for a statement-less
--- `--from`: per table its name and row count, each column with the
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

--- The database `--db -` reads from standard input, kept in a file of its own, since SQLite opens a
--- database by its path. Nil and "" when `source` is no "-"; nil and why when the bytes are not a SQLite
--- database or cannot be kept.
local function spool_of(source: sql.Source, stdin: bare.Stdin): Flags.Spool?, string
  if source.path ~= "-" then return nil, "" end
  local bytes, why = bare.read_all(stdin)
  if bytes == nil then return nil, why end
  if bytes:sub(1, #SQLITE_HEADER) ~= SQLITE_HEADER then
    return nil, "standard input is no SQLite database (it does not begin with \"SQLite format 3\"); " ..
      "--from - loads data from it"
  end
  local spool, trouble = Flags.spool(bytes, "stdin.db")
  if spool == nil then return nil, trouble end
  return spool, ""
end

--- The database a line's `--from` names, when it names one: a SQLite file
--- is read as itself, as `--db` reads it, rather than loaded as data. Nil
--- and "" when no `--from` names a database, or the line names another
--- database too, which [`run_from`] refuses; nil and why when the
--- database is given with what only a data file takes.
local function from_database(parsed: Flags.Parsed): string?, string
  local froms = parsed.all["--from"]
  if froms == nil then return nil, "" end
  for _, other in ipairs({ "--db", "--build", "--store" }) do
    if parsed.set[other] == true or parsed.all[other] ~= nil then return nil, "" end
  end
  local found: string? = nil
  local named = false
  for _, value in ipairs(froms) do
    local given_name, rest = value:match("^([%w_]+)=(.*)$")
    local path = rest or value
    if path ~= "-" and path ~= "" and is_database(path) then
      found, named = path, given_name ~= nil
      break
    end
  end
  if found == nil then return nil, "" end
  local extra: string? = nil
  if #froms > 1 then
    extra = "joins no data file: data files load into a database of their own"
  elseif named then
    extra = "keeps its own table names, so takes no name="
  elseif parsed.all["--as"] ~= nil or parsed.all["--at"] ~= nil or parsed.set["--raw"] == true then
    extra = "takes no --as, --at or --raw, which read a data file"
  end
  if extra ~= nil then
    return nil, found .. " is a SQLite database, which " .. extra .. "; give it alone: --from " .. found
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
--- statement-less `--from`, `--db` or `--build`, as [`describe`] does
--- for data files: per table its name and row count, then each column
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

--- `cosmic sql --from ...`, after `run` has parsed the line: loads each
--- file into an in-memory database, then runs the statement, or prints
--- the schema when there is none. 2 for a line it cannot read -- and any
--- other option beside `--from`, which names the database instead --
--- and 1 for a file it cannot read, load or a statement that fails.
local function run_from(parsed: Flags.Parsed, to: sql.Output,
                        summarize: function(detail: string),
                        complain: function(line: string),
                        stdin: bare.Stdin, make: (function(whole: boolean): Writer)?): integer
  local refuse = Flags.refuser(Verb, "cosmic sql", complain)
  for _, other in ipairs({ "--db", "--build", "--store" }) do
    if parsed.set[other] == true or parsed.all[other] ~= nil then
      return refuse("--from is a database of its own, not to be given with " .. other)
    end
  end
  if #parsed.words > 1 then
    return refuse("give one statement, quoted as one argument, or none")
  end
  local found, trouble = read_inputs(parsed)
  if found == nil then
    return refuse(trouble)
  end
  local inputs: {sql.Input} = found
  local labels: mut {string} = {}
  for index, input in ipairs(inputs) do
    labels[index] = input.label
  end
  local source = table.concat(labels, ", ")
  local opened, memory_trouble = Sqlite.memory()
  if opened == nil then
    complain(tostring(memory_trouble))
    return 1
  end
  local db: Sqlite.Handle = opened
  local function fail(why: string): integer
    local _, _ = db:close()
    complain(why)
    return 1
  end
  local tables: mut {dataset.Table} = {}
  for _, input in ipairs(inputs) do
    local text, read_trouble = bare.input(input.path, stdin)
    -- A failure names its file, or standard input (bare.Stdin's).
    if text == nil then return fail(read_trouble) end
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
  local statement_word = parsed.words[1]
  if statement_word == nil then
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
    local rows, statement_trouble = stream(db, statement_word, to.out, writer)
    if rows == nil then
      return fail(source .. ": " .. hinted(statement_trouble, tables) .. dot_hint(statement_word, false))
    end
    counted = tostring(rows) .. (if rows == 1 then " row" else " rows" end)
  end
  local _, _ = db:close()
  summarize(counted .. " from " .. source)
  return 0
end

--- `cosmic sql [--db <path> | --build | --store] <statement>`: runs the
--- statement read-only against the database [`sql.source`] names, prints
--- its rows, and returns the exit code: 0 when it ran (no rows is not a
--- failure), 1 when the database or the statement failed, 2 for a
--- command line it cannot read.
--- @param argv the command line, `sql` at slot 1
--- @param root the directory whose build directory holds the databases; the working
---   directory when nil
--- @param output where rows, complaints and the summary go; stdout and
---   stderr when nil
--- @param stdin standard input for `--from -` or `--db -`; the process's own ([`bare.stdin`]) when nil
function sql.run(argv: {string}, root?: string, output?: sql.Output, stdin?: bare.Stdin): integer
  local started = Clock.monotonic_ns()
  local to = output or standard
  local function complain(line: string)
    to.err("cosmic: sql: " .. line)
  end
  local function summarize(detail: string)
    to.summary(detail .. ", " .. clock.took(started))
  end
  local refuse = Flags.refuser(Verb, "cosmic sql", complain)
  local parsed, parse_trouble = Flags.parse(argv, 2, spec)
  if parsed == nil then
    return refuse(parse_trouble)
  end
  local make: (function(whole: boolean): Writer)? = nil
  local format = parsed.values["--to"]
  if format ~= nil then
    local times = 0
    for _, option in ipairs(parsed.given) do
      if option == "--to" then times = times + 1 end
    end
    if times > 1 then
      return refuse("give --to once")
    end
    -- Flags.parse held --to to its choices, the writers' names.
    make = assert(writers[format])
    if #parsed.words == 0 then
      return refuse("--to writes a statement's rows: give one")
    end
  end
  local database, database_trouble = from_database(parsed)
  if database_trouble ~= "" then
    return refuse(database_trouble)
  end
  if database == nil and (parsed.all["--from"] ~= nil or parsed.all["--as"] ~= nil or
      parsed.all["--at"] ~= nil or parsed.set["--raw"] == true) then
    return run_from(parsed, to, summarize, complain, stdin or bare.stdin, make)
  end
  -- A database named by --from, --db or --build is described when no
  -- statement is given, as a data file is.
  local describes = #parsed.words == 0 and make == nil and
    (database ~= nil or parsed.values["--db"] ~= nil or parsed.set["--build"] == true)
  local statement_text = parsed.words[1]
  if not describes and (#parsed.words ~= 1 or statement_text == nil) then
    return refuse("give one statement, quoted as one argument")
  end
  if root == nil then
    local here, trouble = Fs.absolute(".")
    if here == nil then
      complain(tostring(trouble))
      return 1
    end
    root = here
  end
  local source: sql.Source
  if database ~= nil then
    source = { name = database, path = database }
  else
    local chosen, source_trouble = sql.source(root, parsed)
    if chosen == nil then
      return refuse(source_trouble)
    end
    source = chosen
  end
  local spool <close>, spool_trouble = spool_of(source, stdin or bare.stdin)
  if spool_trouble ~= "" then
    complain(spool_trouble)
    return 1
  end
  if spool ~= nil then source = { name = source.name, path = spool.path } end
  local opened, open_trouble = sql.open(source)
  if opened == nil then
    complain(source.name .. ": " .. open_trouble)
    return 1
  end
  -- A debugging read: another tool's working database is read as it
  -- is, unlike every other verb ([`work.tell_other_schema`]), but said.
  if parsed.set["--build"] == true then
    local other, _ = work.other_schema(opened.db)
    if other ~= nil then
      complain(source.name .. " is of schema " .. other ..
          ", not this tool's; reading it as it is, as another tool wrote it")
    end
  end
  if describes then
    local described, describe_trouble = describe_database(opened.db)
    if opened.owned then
      local _, _ = opened.db:close()
    end
    if described == nil then
      complain(source.name .. ": " .. describe_trouble)
      return 1
    end
    for _, line in ipairs(described.lines) do
      local written, write_trouble = to.out(line)
      if not written then
        complain(source.name .. ": " .. write_trouble)
        return 1
      end
    end
    local counted = tostring(described.tables) .. (if described.tables == 1 then " table" else " tables" end)
    if described.views > 0 then
      counted = counted .. " and " .. tostring(described.views) .. (if described.views == 1 then " view" else " views" end)
    end
    summarize(counted .. " from " .. source.name)
    return 0
  end
  statement_text = assert(statement_text, "a line that describes nothing has its statement")
  local hint: string? = nil
  if source.path == nil then hint = store_hint end
  local writer = if make ~= nil then make(true) else nil end
  local rows, trouble = stream(opened.db, statement_text, to.out, writer, hint)
  if opened.owned then
    local _, _ = opened.db:close()
  end
  if rows == nil then
    complain(source.name .. ": " .. trouble .. dot_hint(statement_text, in_build_directory(root, source.path)))
    return 1
  end
  summarize(tostring(rows) .. (if rows == 1 then " row" else " rows" end) .. " from " .. source.name)
  return 0
end

--- The `sql` verb as [`cmd/cosmic/verb_list.tl`] lists it. Never stale-checked,
--- unlike `db`, not even after a refused command line: a staleness check
--- stages the tree, and this verb reads the build directory's databases
--- and nothing of the tree (cmd/cosmic/verbs_store_test.tl's
--- test_sql_never_stages_the_tree).
sql.spec = {
  name = "sql",
  guide = "questions about a data file",
  tests = { "cmd.cosmic.sql_test", "cmd.cosmic.sql_tool_test", "cmd.cosmic.sql_store_test" },
  run = function(argv: {string}): integer return sql.run(argv) end,
  bare = false,
  reads = true,
  recheck_on_refusal = false,
  takes = "one statement",
}

return sql
