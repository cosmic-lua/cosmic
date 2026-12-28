--- `cosmic json` looks up a value in a JSON document, for quick questions ("is there a key `x` in this export?") that
--- do not warrant a script. It reads a file or standard input, parses the path as a JSONPath query ([`Json.query`]:
--- names, indices counted from 0, `*` and `..`), and prints what is there with no filter or transform.
---
--- A singular query names one value and prints it as JSON. `--flat` prints every leaf under it, and a query with `*`
--- or `..` prints every match ([`Json.select`]). Both print `path = value` lines ([`json_query.flat_line`]) using
--- JSONPath shorthand (`$.users[1].name`, `$["a key"]`), so `--flat | grep` finds a leaf and its path pastes into
--- `cosmic json '<path>'`. JSONPath filters, slices and unions are refused, as [`Json.query`] refuses them. This verb
--- is a lookup, not a query language, and `grep` over `--flat` covers those cases.
---
--- Like the other bare verbs (internal/build/bare.tl), it prints no summary. Standard output is data for a pipe or
--- `$(...)`, and the output is the value itself. Exit status: 0 found, 1 the path is not there, 2 a refused command
--- line, 5 a file or text it cannot read. Errors go to standard error, with a missing place named by its JSON Pointer
--- as [`Json.get`] names it. Its `spec` (cmd/cosmic/verb_spec.tl) is `bare`.
---
--- A JSON `null` is a value here, not an absence (the document is read with `null_value = Json.null`). `--exists` is
--- true for a key whose value is `null`, and a path through one fails for what it is.

local Verb = require("cmd.cosmic.help.json")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local json_query = require("cmd.cosmic.json_query")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")
local plural = require("internal.build.plural")

--- A person at the terminal wrote the query, so it may walk what it asks for; an interrupt ends it.
local WHOLE <const>: Json.SelectOptions = { max_walked = math.maxinteger }

--- The `cosmic json` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where `run` reads and writes: what a test stands in for.
  record Io is bare.Io
    --- Standard input: [`bare.stdin`].
    stdin: bare.Stdin
  end

  --- What a command line asks for.
  record Request
    --- The query to look up: `$`, the document itself, when none was
    --- given.
    mut query: Json.Query
    --- Whether the query names one value at most: no `*` and no `..`.
    mut singular: boolean
    --- The file to read; nil for standard input.
    mut file?: string
    --- Whether the file is a lone word that looks like a non-JSONPath path (`.users`, `[0]`), used to show a hint
    --- when no such file exists.
    mut pathlike: boolean
    --- "value", "exists", "keys", "type" or "flat".
    mut mode: string
    compact: boolean
    raw: boolean
    --- Whether the text is JSON Lines, the query run on each line.
    lines: boolean
  end
end

--- Hint shown when a word starting with `$` may have been meant as a file instead of a path: either a lone word that
--- is not a valid path, or a path that left standard input to be read and that read failed.
local DOLLAR_FILE <const> = "a file whose name begins with $ is written ./name, or follows --"

--- Returns whether a lone word is a path rather than a file. A JSONPath query begins with `$`, and nothing else does.
--- Not a TODO: a lone word must be one or the other, and a path is far more likely than a file named like one. To
--- name a file instead, write `./name` or put `--` before the words.
local function is_path(word: string): boolean
  return word:sub(1, 1) == "$"
end

--- Returns `why` from cosmic.json without its leading `json: `, which the error prefix already includes.
local function plain(why: string): string
  return (why:gsub("^json: ", ""))
end

--- Returns the request parsed from `read`, or nil and a reason if it is refused.
local function arguments(read: verb_spec.Read): verb.Request?, string
  local parsed, argv = read.line, read.argv
  local modes: mut {string} = {}
  for _, name in ipairs({ "exists", "keys", "type", "flat" }) do
    if parsed.set["--" .. name] == true then modes[#modes + 1] = "--" .. name end
  end
  if #modes > 1 then
    return nil, "name one of " .. table.concat(modes, " and ") .. ", not both"
  end
  local raw = parsed.set["--raw"] == true
  local compact = parsed.set["--compact"] == true
  local lines = parsed.set["--lines"] == true
  if lines and #modes == 1 and modes[1] ~= "--exists" then
    return nil, "--lines prints each line's values, and " .. modes[1] ..
      " reads one document; give --exists or no mode with --lines"
  end
  if #modes == 1 and (raw or compact) then
    return nil, (if raw then "--raw" else "--compact" end) .. " changes how the value prints, which " ..
      modes[1] .. (if modes[1] == "--flat" then " prints in one form" else " does not print the value" end)
  end
  local words = parsed.words
  -- No option of this verb takes a value, so the first `--` ends the options, and any word before it that is not an
  -- option is positional. A lone word after `--` is the file, whatever it begins with.
  local before = 0
  local slot = 2
  local seen = argv[slot]
  while seen ~= nil and seen ~= "--" do
    if seen == "-" or seen:sub(1, 1) ~= "-" then before = before + 1 end
    slot = slot + 1
    seen = argv[slot]
  end
  local after_dashes = argv[slot] == "--" and before == 0
  local request: verb.Request = {
    query = assert(Json.query("$")), singular = true, pathlike = false, mode = "value",
    compact = compact, raw = raw, lines = lines,
  }
  if #modes == 1 then request.mode = modes[1]:sub(3) end
  local path: string?
  if #words == 2 then
    path, request.file = words[1], words[2]
  elseif #words == 1 then
    local word = words[1]
    if is_path(word) and not after_dashes then
      path = word
    else
      request.file = word
      request.pathlike = not after_dashes and (word:match("^%.[^./]") ~= nil or word:sub(1, 1) == "[")
    end
  elseif #words > 2 then
    return nil, "give a path and a file at most, not " .. plural.count(#words, "word")
  end
  local file = request.file
  if file == "" then return nil, bare.empty_file end
  if file == "-" then request.file = nil end
  if path ~= nil then
    local query, why = Json.query(path)
    if query == nil then
      return nil, plain(tostring(why)) .. (if #words == 1 then "; " .. DOLLAR_FILE else "" end)
    end
    request.query = query
    for _, segment in ipairs(query.segments) do
      if segment.descendant or segment.kind == "wildcard" then request.singular = false end
    end
    if not request.singular and (request.mode == "keys" or request.mode == "type") then
      return nil, "--" .. request.mode .. " reads one value and `" .. path ..
        "` can match many; name one path (`--flat` lists every leaf under a query)"
    end
  end
  return request, ""
end

--- Returns a short description of `value` for an error message: a scalar's type, or `{...}` and `[n x ...]` for a
--- container.
local function shown(value: any): string
  return json_query.describe(value, { max_depth = 0 })
end

--- Returns what `--keys` prints for `value`: an object's sorted keys, one per line, or an array's length. Returns nil
--- and a reason if `value` is neither.
local function keys_of(value: any): string?, string
  if value is {any:any} then
    local layout = Json.layout(value)
    if layout == "array" then return tostring(rawlen(value)) .. "\n", "" end
    if layout == "object" then
      local names: mut {string} = {}
      for key in pairs(value) do
        if key is string then names[#names + 1] = key end
      end
      table.sort(names)
      if #names == 0 then return "", "" end
      return table.concat(names, "\n") .. "\n", ""
    end
  end
  return nil, "--keys needs an object or an array, got " .. shown(value)
end

local standard: verb.Io = {
  out = bare.out,
  err = bare.err,
  stdin = bare.stdin,
}

--- Returns `found` with each location kept once, at its first appearance. A query such as `$..*..a` can reach the
--- same value in more than one way, and RFC 9535 lists it each time.
local function distinct(found: {Json.Match}): {Json.Match}
  local seen: mut {string:boolean} = {}
  local kept: mut {Json.Match} = {}
  for _, hit in ipairs(found) do
    local pointer = assert(Json.pointer(hit.steps))
    if seen[pointer] ~= true then
      seen[pointer] = true
      kept[#kept + 1] = hit
    end
  end
  return kept
end

--- Returns the matches in `found` that are not inside another match. A nested match is already flattened with its
--- enclosing match, so keeping it would print its leaves once per enclosing match (`$..a` over nested `a`s, `$..*`).
--- A pointer's prefixes ending before a `/` are its ancestors, because a key's own `/` is escaped as `~1`.
local function outermost(found: {Json.Match}): {Json.Match}
  local pointers: mut {string} = {}
  local matched: mut {string:boolean} = {}
  for i, hit in ipairs(found) do
    local pointer = assert(Json.pointer(hit.steps))
    pointers[i] = pointer
    matched[pointer] = true
  end
  local kept: mut {Json.Match} = {}
  for i, hit in ipairs(found) do
    local pointer = assert(pointers[i], "each hit was given its pointer")
    local inside = pointer ~= "" and matched[""] == true
    local slash = pointer:find("/", 2, true)
    while not inside and slash ~= nil do
      inside = matched[pointer:sub(1, slash - 1)] == true
      slash = pointer:find("/", slash + 1, true)
    end
    if not inside then kept[#kept + 1] = hit end
  end
  return kept
end

--- Returns the steps of a singular `query` in the form [`Json.get`] takes: names, and indices counted from 1 (or from
--- the end when negative).
local function steps_of(query: Json.Query): Json.Steps
  local steps: mut {string | integer} = {}
  for i, segment in ipairs(query.segments) do
    local step: string | integer
    if segment.kind == "name" then
      step = assert(segment.name, "a name segment names one")
    else
      local index = assert(segment.index)
      step = if index >= 0 then index + 1 else index end
    end
    steps[i] = step
  end
  return steps
end

--- Formats `item` as one line of output. When `as_text` is true, returns its value (a string as plain text);
--- otherwise returns its `path = value` line. Returns nil and a reason if the value cannot be encoded.
local function match_line(item: Json.Match, as_text: boolean): string?, string
  local leaf = item.value
  if as_text and leaf is string then return leaf, "" end
  if as_text then
    local encoded, refused = Json.encode_any(leaf)
    if encoded == nil then return nil, tostring(refused) end
    return encoded, ""
  end
  return json_query.flat_line(item.steps, leaf)
end

--- How many lines `--lines` decodes at a time, and how many lines of
--- output it holds before it writes them.
local lines_held <const> = 4096

--- Runs the `--lines` query on each line of the JSON Lines `text` and prints each match in line order, one value per
--- line. A singular query prints its value as compact JSON, or a string as its text with `-r`. A query of many values
--- prints each match as a standalone query does. A line with no match prints nothing. It decodes some lines at a time
--- with [`Json.line_reader`], so `--exists` stops at the first line that holds the path. Matches found before a line
--- that is not JSON print before the error. Returns exit code 0 if some line holds a match, or 1 if none does.
local function each_line(request: verb.Request, text: string, to: verb.Io,
                         complain: function(line: string)): integer
  local steps: Json.Steps? = nil
  local only: {Json.Steps}? = nil
  if request.singular then
    local path = steps_of(request.query)
    steps = path
    -- `only` builds only the value at the path, which a step counted
    -- from the end cannot name before the array is read.
    local forward = true
    for _, step in ipairs(path) do
      if step is integer and step < 1 then forward = false end
    end
    if forward then only = { path } end
  end
  local reader = assert(Json.line_reader(text, { null_value = Json.null, only = only }))
  local exists = request.mode == "exists"
  local found = false
  local held: mut {string} = {}
  local function flush(): boolean
    if #held == 0 then return true end
    local ok, why = to.out(table.concat(held, "\n") .. "\n")
    held = {}
    return bare.delivered(complain, ok, why)
  end
  -- Flushes buffered output before writing the error and returning `code`.
  local function stop(line: string, code: integer): integer
    if not flush() then return bare.undone end
    complain(line)
    return code
  end
  -- Processes one line (`record`); returns false and an exit code when the run must end.
  local function look(record: Json.Value): boolean, integer
    if steps ~= nil then
      local value, missing = Json.get(record, steps)
      if missing ~= nil then return true, 0 end
      found = true
      if exists then return false, bare.ok end
      if request.raw and value is string then
        held[#held + 1] = value
        return true, 0
      end
      local encoded, refused = Json.encode_any(value)
      if encoded == nil then return false, stop(plain(tostring(refused)), bare.undone) end
      held[#held + 1] = encoded
      return true, 0
    end
    local selected, select_trouble = Json.select(record, request.query, WHOLE)
    if selected == nil then return false, stop(plain(tostring(select_trouble)), bare.refused) end
    if #selected > 0 then
      found = true
      if exists then return false, bare.ok end
    end
    for _, item in ipairs(distinct(selected)) do
      local line, why = match_line(item, request.raw)
      if line == nil then return false, stop(plain(why), bare.undone) end
      held[#held + 1] = line
    end
    return true, 0
  end
  while true do
    local records, decode_trouble = reader:next(lines_held)
    if records == nil then
      return stop((request.file or "standard input") .. ": " .. plain(tostring(decode_trouble)), bare.undone)
    end
    if records == false then break end
    for _, record in ipairs(records) do
      local going, code = look(record)
      if not going then return code end
    end
    if #held >= lines_held and not flush() then return bare.undone end
  end
  if not flush() then return bare.undone end
  if not found then
    if not exists then complain(request.query.text .. ": no match in any line") end
    return bare.failed
  end
  return bare.ok
end

--- Runs the line Flags.dispatch read (`read`), reading and writing through `to`, as [`verb.run`] says.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  local complain = bare.complainer("json", to.err)
  local function written(ok: boolean, why: string): integer
    return bare.written(complain, ok, why)
  end
  local parsed, trouble = arguments(read)
  if parsed == nil then
    return Flags.refuser(Verb, "cosmic json", complain)(trouble)
  end
  local request: verb.Request = parsed
  local text, read_trouble = bare.input(request.file, to.stdin)
  if text == nil then
    local named = request.file
    -- A file named `$...` read as the path leaves standard input to read: say how to name it.
    if named == nil then read_trouble = read_trouble .. "; " .. DOLLAR_FILE end
    if request.pathlike and named ~= nil then
      local there_status, _ = Fs.status(named)
      local there = there_status ~= nil and there_status.exists
      if there ~= true then read_trouble = read_trouble .. "; a path starts with `$`" end
    end
    complain(read_trouble)
    return bare.undone
  end
  if request.lines then return each_line(request, text, to, complain) end
  local document, decode_trouble = Json.decode(text, { null_value = Json.null })
  if document == nil then
    complain((request.file or "standard input") .. ": " .. plain(tostring(decode_trouble)))
    return bare.undone
  end
  local selected, select_trouble = Json.select(document, request.query, WHOLE)
  if selected == nil then
    complain(plain(tostring(select_trouble)))
    return bare.refused
  end
  local matches: {Json.Match} = selected
  -- Prints the output for `--flat` or a multi-value query: one `path = value` line per leaf or match, or plain text
  -- one per line when `as_text` (`-r`) is set.
  local function print_lines(found: {Json.Match}, as_text: boolean): integer
    local lines: mut {string} = {}
    for _, item in ipairs(found) do
      local line, why = match_line(item, as_text)
      if line == nil then
        complain(plain(why))
        return bare.undone
      end
      lines[#lines + 1] = line
    end
    if #lines == 0 then return 0 end
    return written(to.out(table.concat(lines, "\n") .. "\n"))
  end
  -- The leaves under each of `found`, in its order.
  local function flattened(found: {Json.Match}): integer
    local leaves: mut {Json.Match} = {}
    for _, hit in ipairs(found) do
      local under, why = json_query.flatten(hit.value, { max_depth = Json.depth_limit, root = hit.steps })
      if under == nil then
        complain(why)
        return bare.undone
      end
      for _, leaf in ipairs(under) do
        leaves[#leaves + 1] = leaf
      end
    end
    return print_lines(leaves, false)
  end
  if not request.singular then
    if #matches == 0 then
      if request.mode ~= "exists" then complain(request.query.text .. ": no match") end
      return bare.failed
    end
    if request.mode == "exists" then return 0 end
    local each = distinct(matches)
    if request.mode ~= "flat" then return print_lines(each, request.raw) end
    return flattened(outermost(each))
  end
  if #matches == 0 then
    if request.mode ~= "exists" then
      local _, missing = Json.get(document, steps_of(request.query))
      if missing == nil then
        error("json: Json.select found nothing where Json.get finds a value")
      end
      complain(plain(tostring(missing)))
    end
    return bare.failed
  end
  local found = matches[1]
  local value = found.value
  if request.mode == "exists" then return 0 end
  if request.mode == "flat" then return flattened(matches) end
  if request.mode == "type" then
    return written(to.out(json_query.describe(value) .. "\n"))
  end
  local place = "pointer " .. Json.quote((assert(Json.pointer(found.steps))))
  if request.mode == "keys" then
    local listed, why = keys_of(value)
    if listed == nil then
      complain(place .. ": " .. why)
      return bare.failed
    end
    return written(to.out(listed))
  end
  if request.raw and value is string then
    return written(to.out(value .. "\n"))
  end
  local encoded, encode_trouble = Json.encode_any(value, { layout = if request.compact then "compact" else "fractured" end })
  if encoded == nil then
    complain(place .. ": " .. plain(tostring(encode_trouble)))
    return bare.undone
  end
  return written(to.out(encoded .. "\n"))
end

--- Runs `cosmic json [options] [<path>] [<file>|-]`, printing the value at the path. Returns the exit code: 0 if
--- found, 1 if the path is missing (or `--keys` was asked of a scalar), 2 for a refused command line, or 5 if a file,
--- text or write fails. `argv` is the command line with `json` at slot 1. `io` provides input and output, defaulting
--- to the process's own when nil.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("json", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `json` verb as [`cmd/cosmic/verb_list.tl`] lists it. Reads a document it
--- is given, never the tree, so never stale-checked either.
verb.spec = {
  name = "json",
  guide = "a quick question about a JSON file",
  tests = { "cmd.cosmic.json_test", "cmd.cosmic.json_tool_test", "cmd.cosmic.json_query_test" },
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  exits = "`json` prints its value and nothing after, for a pipe. It exits 0 when it finds the path, 1 when the path is missing, 2 when it refuses the command line, or 5 when it cannot read a file or text or a write fails.",
  passthrough = "its output is data for a pipe, so its exit status is the verdict (cmd/cosmic/json_test.tl)",
}

return verb
