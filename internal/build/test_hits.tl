--- Encodes and decodes a test's hit row as stored in `hits_by_test` and shared verdicts. Places a finished worker's
--- hits onto this run's lines, folds them into the run's hits, formats them as a row, and reads back a row credited
--- by a standing verdict.

local type Coverage = require("cosmic.coverage")
local type Sqlite = require("cosmic.sqlite")
local bind = require("internal.build.bind")
local hashing = require("internal.build.digest")
local type importer = require("internal.build.importer")
local lua_tail = require("internal.build.lua_tail")
local raw_text = require("internal.cosmic.text")
local shared_verdicts = require("internal.build.shared_verdicts")
local test_report = require("internal.build.test_report")
local type State = require("internal.build.test_state")
local type worker = require("internal.build.test_worker")

local type Module = importer.Module
local hex_sha256 = hashing.hex_sha256
local text = bind.text

local record TestHits
  --- Maps a credited run's `run_at_ns` to every test id (`"path name"`) whose standing verdict credits that run.
  --- Gathered while replaying verdicts for what this run still owes `hits`, then resolved against `hits_by_test` in
  --- one query per credited run after the loop.
  type Credited = mut {integer: mut {string}}
end

--- The number of hexadecimal digits of a module's source hash that a row of hits uses to identify its text. Two texts
--- of one module do not share a prefix this long by chance, and a row includes a prefix for every module it holds.
local identity_digits <const> = 16

--- Returns a map from each module's path in `modules` to the prefix of its source hash used to identify its text in a
--- row of hits ([`row_line`]). A path that belongs to no module (the core's C) is omitted. Its lines are those of the
--- core in the runtime that every key holds.
function TestHits.identities(modules: {Module}): {string:string}
  local out: mut {string:string} = {}
  for _, m in ipairs(modules) do
    out[m.path] = m.source_hash:sub(1, identity_digits)
  end
  return out
end

--- Returns a map from each module's path to the prefix of its stripped bytecode digest (`stripped`, from
--- [`closure_store.Basis`]). A row for a pure store's import uses this prefix to identify the bytecode that numbers
--- its instructions ([`row_line`]), which [`lua_tail.numbered`] depends on. This prefix matches a source hash prefix
--- only with a chance of one in 2^64. An older tool that reads a row's numbers only as lines therefore sees a
--- different text and drops it, rather than crediting an instruction number as a line.
function TestHits.code_identities(stripped: {string:string}): {string:string}
  local out: mut {string:string} = {}
  for path, digest in pairs(stripped) do
    out[path] = digest:sub(1, identity_digits)
  end
  return out
end

--- Encodes a set of line numbers into the run format a row uses, implemented in C.
local line_runs = raw_text.runs

--- Returns a row line like [`TestHits.row_line`] from lines already encoded as `runs`.
local function runs_line(named: string, path: string, runs: string): string
  return shared_verdicts.packed_line(path .. " " .. named .. "\t" .. runs .. "\n")
end

--- Returns one module's line in a test's row of hits, as stored in `hits_by_test` and shared verdicts. The format is
--- `path`, a space, `named`, a tab, and the hit lines. `named` identifies what the lines are numbered in: an entry
--- from [`TestHits.identities`], "-" for a path that is not a module, or an entry from [`code_identities`] for a pure
--- store's import. The hit lines are ascending and comma-separated (the core's `runs`): a run of adjacent lines is
--- its first line, `+`, and the count of following lines (`5+3` is lines 5 to 8), and a single line is written as
--- itself. Each line or run's first number is its distance from the previous line ([`shared_verdicts.packed_line`]):
--- `5+3,2` is lines 5 to 8 and 10.
---
--- A path holds no tab or newline but may hold a space, so the text identifier is read as the last word only, and
--- only as `identity_digits` hex digits or "-" ([`text_of`]). Line numbers belong to a specific text. A comment that
--- moves a harness module's lines changes no key ([`test_key.harness`] uses stripped bytecode), so a standing row can
--- name lines that have since moved. [`TestHits.decode_hits`] credits a line only if its text still matches this
--- run's text. A pure store's import names its stripped bytecode instead, and its entries are instruction ordinals,
--- each past [`lua_tail.ordinal_base`] once its distances are added up, as its worker reported them. No text edit
--- moves these ordinals; the decoding run places them.
function TestHits.row_line(named: string, path: string, lines: {integer:boolean}): string
  return runs_line(named, path, line_runs(lines))
end

--- Matches the path and text identifier in a line's head (as [`row_line`] writes it): a module's `identity_digits`
--- hex digits, or "-" for a path that is not a module, after the path and a space. A head that ends in neither is
--- from an old row, written before rows named their text: [`text_of`] returns the whole head as the path and nil as
--- the text, so an old row's path that holds a space is never misread.
local hex_text <const> = "^(.+) (" .. string.rep("%x", identity_digits) .. ")$"
local function text_of(head: string): string, string?
  local path, named = head:match(hex_text)
  if path ~= nil and named ~= nil then return path, named end
  local plain = head:match("^(.+) %-$")
  if plain ~= nil then return plain, "-" end
  return head, nil
end

--- Caches the integer value of each digit string that [`TestHits.decode_hits`] encounters. A run's rows name millions
--- of lines using a few thousand distinct numbers, and `tonumber` parses each one once.
local numbers_met: mut {string:integer} = {}

--- Returns the integer value of `digits`, parsed once per process ([`numbers_met`]).
local function number_of(digits: string): integer
  local number = numbers_met[digits]
  if number == nil then
    number = math.tointeger(tonumber(digits)) or 0
    numbers_met[digits] = number
  end
  return number
end

--- Splits `runs` (ascending text from [`line_runs`]) before the first instruction ordinal. Returns the lines at or
--- below [`lua_tail.ordinal_base`] and the ordinals above it, using "" for either part if there are none.
local function split_runs(runs: string): string, string
  local at = 1
  for first, ends in runs:gmatch("(%d+)%+?%d*()") do
    if number_of(first) > lua_tail.ordinal_base then
      return runs:sub(1, math.max(at - 2, 0)), runs:sub(at)
    end
    at = math.tointeger(ends)! + 1
  end
  return runs, ""
end

--- Folds one line of a row of hits ([`TestHits.row_line`]) into `hits`, as described in [`TestHits.decode_hits`].
--- Returns the path the line names and the reason its lines, or some of them, were dropped, or "" if none were
--- dropped. A line that is not a row line folds nothing and returns "" and "".
local function fold_line(line: string, hits: Coverage.Tally, identities: {string:string},
                         lines_of?: function(string): {integer}?, string, codes?: {string:string}): string, string
  local head, lines = line:match("^([^\t\n]+)\t([^\n]*)\n$")
  if head == nil or lines == nil then return "", "" end
  local path, named = text_of(head)
  local known = identities[path]
  local code = if codes ~= nil then codes[path] else nil end
  local left = ""
  local numbered = known ~= nil and code ~= nil and named == code
  local placing: {integer}? = nil
  local unplaced = "the module has no instructions to place them by"
  if numbered and lines_of ~= nil then
    local found, why = lines_of(path)
    placing = found
    if found == nil then unplaced = why end
  end
  -- Decide how to interpret this module's lines once for all of them.
  local as_written = known == nil
  local own_text = not numbered and named == known
  local per_line = hits[path]
  local last = 0
  for first_digits, more_digits in lines:gmatch("(%d+)%+?(%d*)") do
    local first = last + number_of(first_digits)
    last = if more_digits == "" then first else first + number_of(more_digits) end
    for number = first, last do
      local at: integer? = nil
      if as_written or (own_text and number <= lua_tail.ordinal_base) then
        at = number
      elseif numbered then
        at = if placing ~= nil and number > lua_tail.ordinal_base then
          placing[number - lua_tail.ordinal_base] else nil end
        if at == nil then
          if placing ~= nil and number > lua_tail.ordinal_base then
            unplaced = "instruction " .. tostring(number - lua_tail.ordinal_base) .. " is past the module's " ..
              tostring(#placing)
          elseif placing ~= nil then
            unplaced = "line " .. tostring(number) .. " is not an instruction number"
          end
          left = "were not placed at its lines: " .. unplaced
        end
      else
        left = test_report.other_text
      end
      if at ~= nil then
        local into = per_line or {}
        if per_line == nil then
          hits[path] = into
          per_line = into
        end
        into[at] = true
      end
    end
  end
  return path, left
end

--- Folds every line named in `row` (written by [`TestHits.take`] for this checkout or for shared verdicts) into
--- `hits`, except for a module in `identities` whose line names a different text or no text; those lines would land
--- on the wrong lines of this run's text. A module's line that names the bytecode in `codes` ([`code_identities`])
--- holds instruction ordinals (a pure store's import), regardless of its text. The key the row stands under holds
--- that bytecode, so the ordinals match the instructions of this run's text, and `lines_of` places each on its line
--- in this run's text, as [`TestHits.take`] does. Each module whose lines are dropped is recorded in `stale` with the
--- reason ([`test_report.other_text`], or why an ordinal was not placed), which makes the run's figure partial. A
--- path that is not a module is folded as written; the key holds its text. Returns the lines of `row` as written,
--- except those for paths in `unowned`.
---
--- `met` caches lines folded by earlier calls: a cached line costs a lookup, and only an uncached line is read. Pass
--- the same `met` table only to calls that share every argument after it. A run stands on thousands of rows that
--- repeat most of their lines: the lines every test hits in the modules every test loads.
function TestHits.decode_hits(row: string, met: mut {string: State.SharedLine}, hits: Coverage.Tally,
                              identities: {string:string}, stale: mut {string:string}, unowned?: Coverage.Hits,
                              lines_of?: function(string): {integer}?, string, codes?: {string:string}): string
  local out: mut {string} = {}
  for line in row:gmatch("[^\n]*\n") do
    local known = met[line]
    if known == nil then
      local head = line:match("^([^\t\n]+)\t")
      if head ~= nil and unowned ~= nil and unowned[(text_of(head))] ~= nil then
        known = { text = "", path = "", left = "" }
      else
        local path, left = fold_line(line, hits, identities, lines_of, codes)
        known = { text = line, path = path, left = left }
      end
      met[line] = known
    end
    -- Replay what this line recorded in `stale` the first time; another line for the same path may have overwritten
    -- it since.
    if known.left ~= "" then stale[known.path] = known.left end
    out[#out + 1] = known.text
  end
  return table.concat(out)
end

--- Returns the lines of module `path` named in a test's `row`, placed as [`TestHits.decode_hits`] places them, or an
--- empty set if `row` names none. Returns nil if any lines are numbered in a text or bytecode other than this run's,
--- so the test's lines for `path` are not known.
function TestHits.lines_in(row: string, path: string, identities: {string:string},
                           lines_of: function(string): {integer}?, string,
                           codes: {string:string}): {integer:boolean}?
  local hits: Coverage.Tally = {}
  local head = "\n" .. path .. " "
  local whole = "\n" .. row
  local at = whole:find(head, 1, true)
  while at ~= nil do
    local ends = whole:find("\n", at + 1, true) or #whole
    local _, left = fold_line(whole:sub(at + 1, ends), hits, identities, lines_of, codes)
    if left ~= "" then return nil end
    at = whole:find(head, ends, true)
  end
  return hits[path] or {}
end

--- Returns the key for `credited`: the tests each run credits, and the texts and bytecode (`identities`, `codes`)
--- their lines are numbered against. These are all the inputs [`fold_credits`] reads besides the rows.
local function credit_key(credited: TestHits.Credited, identities: {string:string}, codes: {string:string}): string
  local runs: mut {integer} = {}
  for run_at_ns in pairs(credited) do
    runs[#runs + 1] = run_at_ns
  end
  table.sort(runs)
  local parts: mut {string} = { "credit-v2" }
  for _, run_at_ns in ipairs(runs) do
    local ids: mut {string} = {}
    for index, id in ipairs(credited[run_at_ns] or {}) do
      ids[index] = id
    end
    table.sort(ids)
    parts[#parts + 1] = tostring(run_at_ns) .. "\t" .. table.concat(ids, "\0")
  end
  for _, map in ipairs({ identities, codes }) do
    local names: mut {string} = {}
    for path in pairs(map) do
      names[#names + 1] = path
    end
    table.sort(names)
    local rows: mut {string} = {}
    for index, path in ipairs(names) do
      rows[index] = path .. "\0" .. (map[path] or "")
    end
    parts[#parts + 1] = table.concat(rows, "\0")
  end
  return hex_sha256(table.concat(parts, "\n"))
end

--- Resolves every run in `credited` against `hits_by_test` and folds the lines hit by its named tests into `hits`.
--- Only the run-wide union of hit lines per module matters to `write_coverage` in [`internal.build.test_coverage`],
--- never which test hit which line. Issues one query per credited run, naming only the tests this run still owes it,
--- rather than one query per standing verdict. A module whose lines are numbered in a text other than the one
--- `identities` names is dropped and recorded in `stale`. An instruction ordinal for the bytecode `codes` names is
--- placed at its line by `lines_of` ([`TestHits.decode_hits`]).
local function fold_credits(handle: Sqlite.Handle, credited: TestHits.Credited,
                            hits: Coverage.Tally, identities: {string:string},
                            stale: mut {string:string}, lines_of: function(string): {integer}?, string,
                            codes: {string:string}): string
  local met: mut {string: State.SharedLine} = {}
  for run_at_ns, tests in pairs(credited) do
    local placeholders: mut {string} = {}
    local args: mut {Sqlite.Value} = { { integer = run_at_ns } }
    for index, id in ipairs(tests) do
      placeholders[index] = "?" .. tostring((index + 1))
      args[#args + 1] = text(id)
    end
    local rows, trouble = handle:rows(
      "SELECT hits FROM hits_by_test WHERE ran_at_ns = ?1 " ..
        "AND test IN (" .. table.concat(placeholders, ", ") .. ")", args)
    if rows == nil then
      return tostring(trouble)
    end
    for _, row in ipairs(rows) do
      local _ = TestHits.decode_hits(row:text(1), met, hits, identities, stale, nil, lines_of, codes)
    end
  end
  return ""
end

--- The meta row that keeps the union [`TestHits.credit_hits`] last made.
local credit_memo <const> = "credit_union"

--- Folds the lines for the runs in `credited` into `hits` as [`fold_credits`] does, reusing the union kept by an
--- earlier run if the credits, texts and bytecode match ([`credit_key`]). A warm suite credits some ten thousand rows
--- of repeating lines, which takes a quarter of its time to read again. The union is stored as a first line holding
--- its key, each `stale` module and its reason, an empty line, and one row of lines as [`TestHits.decode_hits`] reads
--- them. If no stored union matches its key, the run builds one by folding its credits into an empty table first and
--- saves it for the next run. Failing to save only costs the next run time. Returns the key, "" if nothing is
--- credited, or nil and an error message if the credits could not be folded.
function TestHits.credit_hits(handle: Sqlite.Handle, credited: TestHits.Credited,
                              hits: Coverage.Tally, identities: {string:string},
                              stale: mut {string:string}, lines_of: function(string): {integer}?, string,
                              codes: {string:string}): string?, string
  if next(credited) == nil then return "", "" end
  local key = credit_key(credited, identities, codes)
  local kept, _ = handle:rows("SELECT value FROM meta WHERE key = ?1", { text(credit_memo) })
  local memo = if kept ~= nil and kept[1] ~= nil then kept[1]:text(1) else "" end
  local header = key .. "\n"
  if memo:sub(1, #header) ~= header then
    local fresh: Coverage.Tally = {}
    local left: mut {string:string} = {}
    local trouble = fold_credits(handle, credited, fresh, identities, left, lines_of, codes)
    if trouble ~= "" then return nil, trouble end
    local paths: mut {string} = {}
    for path in pairs(fresh) do
      paths[#paths + 1] = path
    end
    table.sort(paths)
    local notes: mut {string} = {}
    local lines: mut {string} = {}
    local plain = true
    for path, why in pairs(left) do
      if path:find("[\t\n]") ~= nil or why:find("[\t\n]") ~= nil then plain = false end
      notes[#notes + 1] = path .. "\t" .. why .. "\n"
    end
    table.sort(notes)
    for _, path in ipairs(paths) do
      local credited_lines = assert(fresh[path], "a path listed from the credits is in them")
      if next(credited_lines) ~= nil then
        lines[#lines + 1] = TestHits.row_line(identities[path] or "-", path, credited_lines)
      end
    end
    memo = header .. table.concat(notes) .. "\n" .. table.concat(lines)
    if plain then
      local _, _ = handle:run("INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2)",
        { text(credit_memo), text(memo) })
    end
  end
  local separator = assert(memo:find("\n\n", #header, true), "a credit union holds an empty line after its notes")
  for path, why in memo:sub(#header + 1, separator):gmatch("([^\t\n]+)\t([^\n]*)\n") do
    stale[path] = why
  end
  local _ = TestHits.decode_hits(memo:sub(separator + 2), {}, hits, identities, stale, nil, nil, codes)
  return key, ""
end

--- Folds `lines` reported by a worker for module `path` into the run's hits.
---
--- A pure store worker reports an imported module's lines as instruction ordinals ([`lua_tail.numbered`]), each past
--- [`lua_tail.ordinal_base`]. They are folded at the source lines `lines_of` maps them to in this run's text, whose
--- bytecode the store was numbered from. The row keeps the ordinals under the bytecode identifier `code`: the test's
--- key holds that bytecode, so [`TestHits.decode_hits`] places each ordinal on its line in the decoding run's text,
--- while a line placed here could have moved. Source lines reported beside the ordinals, when the module also ran
--- from its text, form a separate line in the row under the text identifier. With no `code`, the row records the
--- placed lines instead. An ordinal with no line is dropped and never put on a wrong line: the module is recorded in
--- the run's `unplaced` with the reason, and the result is not `whole`. Only a module of the run is placed; a chunk
--- that a test numbers itself names no module, and its lines are kept like any non-module's.
local function fold(run: State.Taking, path: string, lines: worker.Lines,
                    lines_of: function(string): {integer}?, string, code?: string): State.FoldedLines
  local into = run.hits[path] or {}
  run.hits[path] = into
  local named = run.identities[path] or "-"
  local whole = true
  local row = ""
  if lines.largest <= lua_tail.ordinal_base or run.identities[path] == nil then
    local _ = raw_text.add_runs(into, lines.runs)
    row = runs_line(named, path, lines.runs)
  else
    local base = lua_tail.ordinal_base
    local found, why = lines_of(path)
    local at = found or {}
    local missed = raw_text.add_runs(into, lines.runs, base, at)
    if missed ~= nil then
      whole = false
      if run.unplaced[path] == nil then
        run.unplaced[path] = if found == nil then why else "instruction " .. tostring(missed - base) ..
            " is past the module's " .. tostring(#at) end
      end
    end
    if code ~= nil then
      -- When the same module also runs from its text, it reports source lines beside the store's ordinals. Those
      -- source lines are numbered in that text, so their row line uses the text identifier and only the ordinals use
      -- the bytecode identifier.
      local plain, ordinals = split_runs(lines.runs)
      row = if plain == "" then runs_line(code, path, ordinals)
        else runs_line(named, path, plain) .. runs_line(code, path, ordinals) end
    else
      local placed: mut {integer:boolean} = {}
      local _ = raw_text.add_runs(placed, lines.runs, base, at)
      row = TestHits.row_line(named, path, placed)
    end
  end
  return { row = row, whole = whole }
end

--- Records one half of a finished worker's hits (its load hits or its test hits) from `reported` into `run`, except
--- the modules listed in `run`'s `unowned` (the core's). `reported` is as [`worker.decode`] read it and is not
--- modified. Returns that half of the test's `hits_by_test` row, sorted by module path. Each module gets one
--- [`row_line`] (two if it has source lines beside ordinals), and each [`row_line`] names the text its lines are
--- numbered in. A test's row is its load half followed by its test half. A module hit by both the load and the test
--- has a line in each half.
---
--- Workers of a module report the same lines for most modules, and [`worker.decode`] returns them as one table. Each
--- table is folded and formatted once per run ([`fold`]), leaving one test with only its own few lines of work. If
--- the half is not `whole`, the test's row is missing lines the test reached, so the runner keeps no verdict for it.
---
--- `lines_of` returns the source line of each instruction in a module, and `codes` holds the bytecode of each module
--- ([`TestHits.code_identities`]).
function TestHits.take(run: State.Taking, reported: {string:worker.Lines},
                       lines_of: function(string): {integer}?, string, codes: {string:string}): State.Taken
  local paths: mut {string} = {}
  for path in pairs(reported) do
    if run.unowned[path] == nil then paths[#paths + 1] = path end
  end
  table.sort(paths)
  local rows: mut {string} = {}
  local whole = true
  for at, path in ipairs(paths) do
    local lines = assert(reported[path], "a path listed from the hits is in them")
    local folded = run.folded[lines]
    if folded == nil then
      folded = fold(run, path, lines, lines_of, codes[path])
      run.folded[lines] = folded
    end
    rows[at] = folded.row
    if not folded.whole then whole = false end
  end
  return { rows = rows, whole = whole }
end

--- Returns the error messages, sorted by path, for the modules in `unplaced` whose reported hits [`TestHits.take`]
--- could not place, each with the reason.
function TestHits.unplaced_errors(unplaced: {string:string}): {string}
  local paths: mut {string} = {}
  for path in pairs(unplaced) do
    paths[#paths + 1] = path
  end
  table.sort(paths)
  local out: mut {string} = {}
  for _, path in ipairs(paths) do
    local why = assert(unplaced[path], "a path listed from unplaced is in it")
    out[#out + 1] = "coverage: the hits of " .. path .. " are not placed at its lines: " .. why ..
      "; no verdict of a test that reached them is kept"
  end
  return out
end

return TestHits
