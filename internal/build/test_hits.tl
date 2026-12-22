--- A test's row of hits, as `hits_by_test` and the shared verdicts hold it: how a finished worker's hits are placed at
--- this run's lines, folded into the run's and spelled as a row, and how a row a standing verdict credits is read back.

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

local type Module = importer.Module
local type Placed = State.Placed
local type Placing = State.Placing
local hex_sha256 = hashing.hex_sha256
local text = bind.text

local record TestHits
  --- Every test id (`"path name"`) whose standing verdict credits a
  --- given run, by that run's `run_at_ns`: what this run still owes
  --- `hits`, gathered while replaying verdicts and resolved against
  --- `hits_by_test` in one query per run credited, after the loop.
  type Credited = mut {integer: mut {string}}

  --- What calls of [`TestHits.decode_hits`] have folded. The first key is a module's head in a row of hits (its path
  --- and what its lines are numbered in), the second its lines as the row writes them. The value is what folding them
  --- left in `stale` for the path, or "" where it left nothing.
  type Folded = mut {string: mut {string: string}}
end

--- How many hexadecimal digits of a module's source hash a row of hits
--- names its text by: two texts of one module that share a prefix this long
--- are not met by chance, and a row names one for every module it holds.
local identity_digits <const> = 16

--- The text each module of `modules` is, by path, as a row of hits names
--- it ([`row_line`]): a prefix of its source hash. A path no module
--- has (the core's C) is not among them: its lines are those of the core
--- the runtime every key holds is.
function TestHits.identities(modules: {Module}): {string:string}
  local out: mut {string:string} = {}
  for _, m in ipairs(modules) do
    out[m.path] = m.source_hash:sub(1, identity_digits)
  end
  return out
end

--- The bytecode each module's instructions are numbered in, by path, as a row of a pure store's import names it
--- ([`row_line`]): a prefix of the digest of its bytecode stripped (`stripped`, [`closure_store.Basis`]'s), which
--- [`lua_tail.numbered`] is a function of. Never a prefix of a source hash but by a chance of one in 2^64, so a tool
--- that reads a row's numbers as lines alone, older than rows of instructions, finds it names another text and
--- drops it as such, rather than crediting an instruction's number as a line.
function TestHits.code_identities(stripped: {string:string}): {string:string}
  local out: mut {string:string} = {}
  for path, digest in pairs(stripped) do
    out[path] = digest:sub(1, identity_digits)
  end
  return out
end

--- The lines of a set as a row writes them, spelled in C.
local line_runs = raw_text.runs

--- One module's line of a test's row of hits, as `hits_by_test` holds it:
--- the path, a space, what its lines are
--- numbered in (`named`: [`TestHits.identities`]' entry, "-" for a path that is
--- no module, or [`code_identities`]' for a pure store's import), a
--- tab, then the lines it hit, ascending, comma-separated, each run of adjacent lines as its first, a `+` and how
--- many follow it (`5+3` is lines 5 to 8), and a line alone as itself (the core's `runs`). A path
--- holds no tab or newline but may hold a space, so the text is read as the
--- last word alone, and only as `identity_digits` hex digits or "-"
--- ([`text_of`]). A line numbers what a text held: a
--- comment that moves a harness module's lines moves no key
--- ([`test_key.harness`] is of stripped bytecode), so a standing row can
--- name lines the text has since moved, and [`TestHits.decode_hits`] credits a
--- line only where its text is still this run's. A pure store's import
--- names its stripped bytecode instead, and its lines are instructions'
--- ordinals, each past [`lua_tail.ordinal_base`], as its worker reported
--- them, which no text moves: the decoding run places them.
function TestHits.row_line(named: string, path: string, lines: {integer:boolean}): string
  return path .. " " .. named .. "\t" .. line_runs(lines) .. "\n"
end

--- The text a lines' head names (as [`row_line`] writes it): a module's
--- `identity_digits` hex digits, or "-" for a path that is no module, after
--- the path and a space. A head that ends in neither is a row from before
--- rows named their text, the whole of it the path, which names no text
--- (nil), so an old row's path that holds a space is never misread.
local hex_text <const> = "^(.+) (" .. string.rep("%x", identity_digits) .. ")$"
local function text_of(head: string): string, string?
  local path, named = head:match(hex_text)
  if path ~= nil and named ~= nil then return path, named end
  local plain = head:match("^(.+) %-$")
  if plain ~= nil then return plain, "-" end
  return head, nil
end

--- The number each run of digits [`TestHits.decode_hits`] has met spells: the rows of a run name millions of lines in a
--- few thousand different numbers, each of which `tonumber` then reads once.
local numbers_met: mut {string:integer} = {}

--- The number `digits` spells, read once a process ([`numbers_met`]).
local function number_of(digits: string): integer
  local number = numbers_met[digits]
  if number == nil then
    number = math.tointeger(tonumber(digits)) or 0
    numbers_met[digits] = number
  end
  return number
end

--- The first line of a row whose modules' lines are written as distances, each from the one before it, as the
--- shared verdicts keep them ([`internal.build.shared_verdicts`]): a row this checkout took from there is kept as it
--- came, under this line, and is never written out in full. No module's line is read as it, since it holds no tab.
local distances_mark <const> = "lines as distances\n"

--- [`TestHits.decode_hits`] of the lines of a row, without its first line where it has one: `distances` says whether a
--- module's lines are written as distances. Returns the lines but those of a path `unowned` names, as written.
local function fold_row(encoded: string, distances: boolean, hits: Coverage.Tally, identities: {string:string},
                        stale: mut {string:string}, unowned?: Coverage.Hits,
                        lines_of?: function(string): {integer}?, string, codes?: {string:string},
                        folded?: TestHits.Folded): string
  local kept: mut {string} = {}
  for head, lines in encoded:gmatch("([^\t\n]+)\t([^\n]*)\n") do
    local path, named = text_of(head)
    local known = identities[path]
    local code = if codes ~= nil then codes[path] else nil end
    local owned = unowned == nil or unowned[path] == nil
    if owned then kept[#kept + 1] = head .. "\t" .. lines .. "\n" end
    local met: mut {string:string}? = nil
    if owned and folded ~= nil then
      local of_head: mut {string:string} = folded[head] or {}
      folded[head] = of_head
      met = of_head
      local left = of_head[lines]
      if left ~= nil then
        -- What it left in `stale` the first time, said again: another line of the path may have said otherwise since.
        if left ~= "" then stale[path] = left end
        owned = false
      end
    end
    if owned then
      local left = ""
      local numbered = known ~= nil and code ~= nil and named == code
      local placing: {integer}? = nil
      local unplaced = "the module has no instructions to place them by"
      if numbered and lines_of ~= nil then
        local found, why = lines_of(path)
        placing = found
        if found == nil then unplaced = why end
      end
      -- What a line of this module's is, settled once for them all: a number is read millions of times a run.
      local as_written = known == nil
      local own_text = not numbered and named == known
      local per_line = hits[path]
      local last = 0
      -- A line alone, or a run of them as [`row_line`] writes it; where lines are distances, a run's first is its
      -- distance from the line before it, the last of the run before.
      for first_digits, more_digits in lines:gmatch("(%d+)%+?(%d*)") do
        local first = number_of(first_digits)
        if distances then first = last + first end
        local final = if more_digits == "" then first else first + number_of(more_digits) end
        last = final
        for line = first, final do
          local at: integer? = nil
          if as_written or (own_text and line <= lua_tail.ordinal_base) then
            at = line
          elseif numbered then
            at = if placing ~= nil and line > lua_tail.ordinal_base then
              placing[line - lua_tail.ordinal_base] else nil end
            if at == nil then
              if placing ~= nil and line > lua_tail.ordinal_base then
                unplaced = "instruction " .. tostring(line - lua_tail.ordinal_base) .. " is past the module's " ..
                  tostring(#placing)
              elseif placing ~= nil then
                unplaced = "line " .. tostring(line) .. " is not an instruction's number"
              end
              left = "were not placed at its lines: " .. unplaced
              stale[path] = left
            end
          else
            left = test_report.other_text
            stale[path] = left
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
      if met ~= nil then met[lines] = left end
    end
  end
  return table.concat(kept)
end

--- Folds every line `encoded` (a row [`TestHits.take_hits`] wrote) names into
--- `hits`, but for a module of `identities` whose line names another text,
--- or none (a row written before rows named their text): its lines would
--- land on the wrong ones of this run's text. A module's line that names the
--- bytecode `codes` says it is ([`code_identities`]) holds
--- instructions' ordinals (a pure store's import), whatever its text: the key
--- the row stands under holds that bytecode, so the ordinals number the
--- instructions of this run's text alike, and `lines_of` places each at the
--- line this run's text has it on, as [`TestHits.place_hits`] does. Each module
--- whose lines are dropped goes in `stale`, with why
--- ([`test_report.other_text`], or why an ordinal was not placed), which
--- makes the run's figure partial. A path that is no module is folded as it
--- stands: the key holds its text. Returns the lines of `encoded` but those
--- of a path `unowned` names, as written. A row whose first line says its lines are distances
--- ([`TestHits.decode_kept`] returns one) is read so, and comes back under that line.
---
--- `folded` holds the module's lines earlier calls folded. Pass one table only to calls that share every other
--- argument but `encoded`: a line met again is then not read a second time, since it would set the same entries of
--- `hits` and of `stale`. Most of a test's row is the lines every test hits of the modules every test loads, so the
--- rows of a suite repeat them.
---
--- `folded` is for rows of lines written in full: it is not asked about a row of distances, whose lines read
--- otherwise.
function TestHits.decode_hits(encoded: string, hits: Coverage.Tally, identities: {string:string},
                              stale: mut {string:string}, unowned?: Coverage.Hits,
                              lines_of?: function(string): {integer}?, string, codes?: {string:string},
                              folded?: TestHits.Folded): string
  if encoded:sub(1, #distances_mark) == distances_mark then
    return distances_mark .. fold_row(encoded:sub(#distances_mark + 1), true, hits, identities, stale, unowned,
      lines_of, codes)
  end
  return fold_row(encoded, false, hits, identities, stale, unowned, lines_of, codes, folded)
end

--- Folds a row as the shared verdicts keep it ([`shared_verdicts.Found`]'s `kept`: each module's lines as
--- distances) into `hits`, as [`TestHits.decode_hits`] does, in one pass over its lines: a line `met` holds costs a
--- lookup, and only one it does not is read. Pass one `met` only to calls that share every argument after it. A
--- run stands on thousands of rows that repeat most of their lines, and a row of a hundred lines names few that no
--- earlier row held. Returns the row for this checkout to keep: the lines as they came, but those of a path
--- `unowned` names, under the line that says they are distances, so nothing writes their numbers out.
function TestHits.decode_kept(kept: string, met: mut {string: State.SharedLine}, hits: Coverage.Tally,
                              identities: {string:string}, stale: mut {string:string}, unowned?: Coverage.Hits,
                              lines_of?: function(string): {integer}?, string, codes?: {string:string}): string
  local out: mut {string} = { distances_mark }
  for line in kept:gmatch("[^\n]*\n") do
    local known = met[line]
    if known == nil then
      local left: mut {string:string} = {}
      local as_kept = fold_row(line, true, hits, identities, left, unowned, lines_of, codes)
      local path, why = next(left)
      known = { text = as_kept, path = path, left = why }
      met[line] = known
    end
    -- What it left in `stale` the first time, said again: another line of the path may have said otherwise since.
    local path, why = known.path, known.left
    if path ~= nil and why ~= nil then stale[path] = why end
    out[#out + 1] = known.text
  end
  return table.concat(out)
end

--- The key of what `credited` makes of the rows it names: the tests each run credits, and the texts and bytecode
--- (`identities`, `codes`) their lines are numbered against, which are all [`fold_credits`] reads besides the rows.
local function credit_key(credited: TestHits.Credited, identities: {string:string}, codes: {string:string}): string
  local runs: mut {integer} = {}
  for run_at_ns in pairs(credited) do
    runs[#runs + 1] = run_at_ns
  end
  table.sort(runs)
  local parts: mut {string} = { "credit-v1" }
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

--- Resolves every run `credited` names against `hits_by_test`,
--- folding the lines its named tests hit into `hits`: only the run-wide
--- union of hit lines per module matters to `write_coverage` of [`internal.build.test_coverage`], never
--- which test hit which line. One query per run credited, each naming
--- only the tests this run actually still owes it, rather than one per
--- standing verdict. A module whose lines a row numbers in a text other
--- than `identities` names is dropped and named in `stale`, and an instruction's ordinal of the bytecode `codes`
--- names placed at its line by `lines_of` ([`TestHits.decode_hits`]).
local function fold_credits(handle: Sqlite.Handle, credited: TestHits.Credited,
                            hits: Coverage.Tally, identities: {string:string},
                            stale: mut {string:string}, lines_of: function(string): {integer}?, string,
                            codes: {string:string}): string
  local folded: TestHits.Folded = {}
  -- The rows this checkout took from the shared verdicts, which repeat most of their lines as those of one run do.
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
      local encoded = row:text(1)
      if encoded:sub(1, #distances_mark) == distances_mark then
        local _ = TestHits.decode_kept(encoded:sub(#distances_mark + 1), met, hits, identities, stale, nil,
          lines_of, codes)
      else
        local _ = TestHits.decode_hits(encoded, hits, identities, stale, nil, lines_of, codes, folded)
      end
    end
  end
  return ""
end

--- The meta row that keeps the union [`TestHits.credit_hits`] last made.
local credit_memo <const> = "credit_union"

--- Folds the lines the runs `credited` names into `hits` as [`fold_credits`] does, from the union an earlier run kept
--- where the credits, texts and bytecode are the same ([`credit_key`]): a warm suite credits some ten thousand rows
--- of lines that repeat, which took a quarter of its time to read again. The union is kept as one row of lines, as
--- [`TestHits.decode_hits`] reads them, under a first line that is its key, then each module it names `stale` and why,
--- then an empty line. A run that finds no union of its key makes it, folding what it credits into an empty table
--- first, and keeps it for the next; one that cannot keep it has lost the next run some time, and nothing else.
--- Returns the key, "" where nothing is credited, or nil and why the credits could not be folded.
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
  local _ = TestHits.decode_hits(memo:sub(separator + 2), hits, identities, stale, nil, nil, codes)
  return key, ""
end

--- A module's hit lines as a row of `hits_by_test` holds them
--- ([`row_line`]), kept in `spelled` by the table
--- [`worker.decode`] shares among the reports that held them. Where the
--- report wrote the lines as the row does (`runs`, [`worker.Report`]'s),
--- the row is that text; else the core spells the lines.
local function spell(spelled: mut {{integer:boolean}:string}, path: string, -- declared: key_type
                     per_line: {integer:boolean}, named: string, runs?: string): string
  local row = spelled[per_line]
  if row == nil then
    row = if runs ~= nil then path .. " " .. named .. "\t" .. runs .. "\n" else
      TestHits.row_line(named, path, per_line) end
    spelled[per_line] = row
  end
  return row
end

--- Folds one half of a finished worker's hits, those its load made or
--- those its test did (`taken`, a table [`worker.decode`] shares, never
--- changed here), into `hits` but for the modules `unowned` names (the
--- core's), and returns that half of the test's own `hits_by_test` row, a
--- [`row_line`] a module, each naming the text `identities` says it is.
--- A test's row is its load's half, then its test's: a module the load and
--- the test both hit has a line in each.
---
--- `placed` is what [`TestHits.place_hits`] returned for `taken`, and where a
--- module's lines were placed, those are what is folded. Its row keeps the
--- instructions' ordinals as reported, named by the bytecode `codes` says
--- the module is: the test's key holds that bytecode, so
--- [`TestHits.decode_hits`] places each at the line of the text of the run that
--- stands on it, where a line placed here could have moved. A module
--- `codes` names nothing of is spelled at its placed lines.
---
--- A worker's load hits are the same lines in every worker of a module, so each is
--- folded once and spelled once, whatever the number of tests: the work
--- of one test is its own few lines. `folded` and `spelled` remember
--- which tables have been, and are one run's, since a table folded into
--- another run's `hits` is not in this one's. `runs` holds the lines of a
--- module as the report wrote them ([`worker.Report`]'s `load_runs` or
--- `test_runs`), which its row is spelled of.
---
--- Where `packed_out` is given, each module's line goes there too, packed as the shared verdicts keep it
--- ([`shared_verdicts.packed_line`]): `packs` holds each line packed, by the line as `spelled` holds it, so a line
--- is packed once a run, and a lookup of it hashes no text again.
function TestHits.take_hits(hits: Coverage.Tally, unowned: Coverage.Hits,
                            folded: mut {{integer:boolean}:boolean}, -- declared: key_type
                            spelled: {{integer:boolean}:string}, -- declared: key_type
                            taken: Coverage.Hits, identities: {string:string}, placed?: Coverage.Hits,
                            codes?: {string:string}, runs?: {string:string},
                            packs?: mut {string:string}, packed_out?: mut {string}): string
  local out: mut {string} = {}
  local placed_or_taken = placed or taken
  -- A row holds its modules in the order of their paths as strings.
  local paths: mut {string} = {}
  for path in pairs(taken) do
    if unowned[path] == nil then paths[#paths + 1] = path end
  end
  table.sort(paths)
  for _, path in ipairs(paths) do
    local per_line = assert(taken[path], "a path listed from the hits is in them")
    local lines = placed_or_taken[path] or per_line
    if not folded[lines] then
      folded[lines] = true
      local into = hits[path] or {}
      hits[path] = into
      for line in pairs(lines) do
        into[line] = true
      end
    end
    local code = if codes ~= nil then codes[path] else nil end
    -- The reported lines come with their text where the report wrote it so; placed ones are sorted.
    local written = if runs ~= nil then runs[path] else nil end
    local row: string
    if lines ~= per_line and code ~= nil then
      row = spell(spelled, path, per_line, code, written)
    elseif lines == per_line then
      row = spell(spelled, path, lines, identities[path] or "-", written)
    else
      row = spell(spelled, path, lines, identities[path] or "-")
    end
    out[#out + 1] = row
    if packs ~= nil and packed_out ~= nil then
      local packed = packs[row]
      if packed == nil then
        packed = shared_verdicts.packed_line(row)
        packs[row] = packed
      end
      packed_out[#packed_out + 1] = packed
    end
  end
  return table.concat(out)
end

--- How many tables of one module's hits [`TestHits.place_hits`] remembers placed: a load's are the same table in every
--- worker of a module, and the workers of a few modules finish in turn.
local placed_kept <const> = 8

--- `hits`, as a worker reported them, with the line of each instruction of a chunk numbered by instruction
--- ([`lua_tail.numbered`]: an imported module of a pure store), a line past [`lua_tail.ordinal_base`], placed at the
--- source line `lines_of` says that instruction is on. Placed by this run's text, whose bytecode the store was
--- numbered from: the store's address holds that bytecode stripped, so a store standing at it numbers the same
--- instructions alike, and the lines placed are this run's text's, which [`TestHits.take_hits`] folds into the run's
--- figure; the row it spells keeps the ordinals. It returns `hits` itself where no line is past the base, and for a
--- module's table the same placed table while `placed` remembers it, so [`take_hits`] folds a load's lines once. A
--- module whose instructions
--- `lines_of` cannot place (nil and why), or a line past the instructions it places, is returned without its
--- numbered lines, never on the wrong ones, and named with why in `unplaced`; then the result is not `whole`, and
--- the test's row lacks lines it reached, so the runner keeps no verdict of it. Only a module of the run, a path of
--- `modules`, is placed: a chunk a test numbers itself names none, and its lines are kept as no module's are.
--- `largest` holds a module's largest line where the report read it ([`worker.Report`]'s `load_largest` and
--- `test_largest`): such lines are not walked to find one past the base.
function TestHits.place_hits(hits: Coverage.Hits, modules: {string:string},
                             lines_of: function(string): {integer}?, string,
                             placed: mut {string:mut {Placed}}, unplaced: mut {string:string},
                             largest?: {string:integer}): Placing
  local numbered: mut {string} = {}
  for path, per_line in pairs(hits) do
    if modules[path] == nil then continue end
    local highest = if largest ~= nil then largest[path] else nil end
    if highest ~= nil then
      if highest > lua_tail.ordinal_base then numbered[#numbered + 1] = path end
      continue
    end
    for line in pairs(per_line) do
      if line > lua_tail.ordinal_base then
        numbered[#numbered + 1] = path
        break
      end
    end
  end
  if #numbered == 0 then return { hits = hits, whole = true } end
  local all_placed = true
  local out: mut {string:{integer:boolean}} = {}
  for path, per_line in pairs(hits) do
    out[path] = per_line
  end
  for _, path in ipairs(numbered) do
    local per_line = assert(hits[path], "a path listed from hits is in hits")
    local known = placed[path] or {}
    placed[path] = known
    local found: Placed? = nil
    for _, entry in ipairs(known) do
      if entry.from == per_line then found = entry end
    end
    if found == nil then
      local made: mut {integer:boolean} = {}
      local whole = true
      local lines, why = lines_of(path)
      for line in pairs(per_line) do
        if line <= lua_tail.ordinal_base then
          made[line] = true
        elseif lines ~= nil and lines[line - lua_tail.ordinal_base] ~= nil then
          made[assert(lines[line - lua_tail.ordinal_base])] = true
        else
          whole = false
          if unplaced[path] == nil then
            unplaced[path] = if lines == nil then why else "instruction " ..
                tostring(line - lua_tail.ordinal_base) .. " is past the module's " .. tostring(#lines) end
          end
        end
      end
      if #known >= placed_kept then table.remove(known, 1) end
      found = { from = per_line, to = made, whole = whole }
      known[#known + 1] = found
    end
    out[path] = found.to
    if not found.whole then all_placed = false end
  end
  return { hits = out, whole = all_placed }
end

--- The errors of a run whose workers reported hits of the modules `unplaced` names that [`TestHits.place_hits`] could
--- not place, each with why, by path.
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
