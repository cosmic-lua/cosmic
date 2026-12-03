--- `cosmic json`: one lookup in a JSON document, for the ten-second
--- question ("is there a key `x` in this export?") that a script costs
--- more than. It reads a file, or standard input, reads the path as a
--- JSONPath query ([`Json.query`]: names, indices counted from 0, `*`
--- and `..`), and prints what is there -- and nothing else: no filter,
--- no transform. A singular query names one value and prints it as JSON;
--- `--flat` prints every leaf under it, and a query with `*` or `..` in
--- it every match ([`Json.select`]), each as a `path = value` line
--- ([`json_query.flat_line`]) whose path is JSONPath's shorthand form
--- (`$.users[1].name`, `$["a key"]`), so `--flat | grep` finds a leaf and
--- its path pastes into `cosmic json '<path>'`. JSONPath's filters, slices and
--- unions are refused, as [`Json.query`] refuses them: the verb is a
--- lookup and no query language, and `grep` over `--flat` does what they
--- would.
---
--- Like the other bare verbs (build/bare.tl) it prints no summary: its
--- standard output is data for a pipe or a `$(...)`, and what it found is
--- the value itself. Its exit status says how it went: 0 found, 1 the path is not
--- there, 2 a command line, 5 a file or a text it cannot read. Complaints
--- go to standard error, as every verb's do, a missing place named by
--- its JSON Pointer as [`Json.get`] names it. Its `spec`
--- (cmd/cosmic/verb_spec.tl) is `bare`.
---
--- A JSON `null` is a value here, not an absence: `--exists` is true of a
--- key whose value is `null`, and a path through one fails for what it
--- is (the document is read with `null_value = Json.null`).

local Verb = require("cmd.cosmic.help.json")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local json_query = require("cmd.cosmic.json_query")
local bare = require("build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")
local plural = require("build.plural")

--- The `cosmic json` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where `run` reads and writes: what a test stands in for.
  record Io
    --- Writes to standard output, as given: the caller adds newlines.
    --- False and why when the bytes did not all go, so the run can
    --- say so: its exit status is its only verdict.
    out: function(text: string): boolean, string
    --- Writes one complaint line, without its newline.
    err: function(line: string)
    --- The whole of standard input, or nil and why.
    stdin: function(): string?, string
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
    --- Whether the file is a lone word that reads like a path of
    --- another language than JSONPath (`.users`, `[0]`), for a hint
    --- when there is no such file.
    mut pathlike: boolean
    --- "value", "exists", "keys", "type" or "flat".
    mut mode: string
    compact: boolean
    raw: boolean
    --- Whether the text is JSON Lines, the query run on each line.
    lines: boolean
  end
end

local spec = Verb.spec or {}

--- The usage line a refusal ends with: the spec's ([`Flags.usage`]).
local usage <const> = Flags.usage(Verb, "cosmic json") ..
  "; a file whose name begins with $ is written ./name, or follows --"

--- Whether a lone word is the path and not the file: a JSONPath query
--- begins with `$`, and nothing else does.
--- Plain comment, not a TODO: a lone word has to be one or the other,
--- and a path is far likelier than a file named for one. The other
--- reading is always spelled: `./name`, or `--` before the words.
local function is_path(word: string): boolean
  return word:sub(1, 1) == "$"
end

--- `why` from cosmic.json without its `json: `, which the complaint's
--- own prefix already says.
local function plain(why: string): string
  return (why:gsub("^json: ", ""))
end

--- What `argv` asks for, or nil and why it is refused.
local function arguments(argv: {string}): verb.Request?, string
  local parsed, trouble = Flags.parse(argv, 2, spec)
  if parsed == nil then return nil, trouble end
  local modes: mut {string} = {}
  for _, name in ipairs({ "exists", "keys", "type", "flat" }) do
    if parsed.set["--" .. name] == true then modes[#modes + 1] = "--" .. name end
  end
  if #modes > 1 then
    return nil, "name one of " .. table.concat(modes, " and ") .. ", not both"
  end
  local raw = parsed.set["-r"] == true or parsed.set["--raw"] == true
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
  -- No option of this verb takes a value, so the first `--` is the one
  -- that ended the options, and every word before it is one that is
  -- not an option. A lone word is the file, whatever it begins with,
  -- when it comes after the `--`.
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
    if query == nil then return nil, plain(tostring(why)) end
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

--- What kind of value `value` is, for a complaint: a scalar's type, or
--- `{...}` and `[n x ...]` for a container.
local function shown(value: any): string
  return json_query.describe(value, { max_depth = 0 })
end

--- What `--keys` prints for `value`: an object's keys, sorted, one per
--- line, or an array's length; nil and why when it is neither.
local function keys_of(value: any): string?, string
  if value is {any:any} then -- declared: key_type
    local layout = Json.layout(value)
    if layout == "array" then return tostring(rawlen(value)) .. "\n", "" end -- checked: any_use
    if layout == "object" then
      local names: mut {string} = {}
      for key in pairs(value) do -- checked: any_use
        if key is string then names[#names + 1] = key end
      end
      table.sort(names)
      if #names == 0 then return "", "" end
      return table.concat(names, "\n") .. "\n", ""
    end
  end
  return nil, "--keys needs an object or an array, got " .. shown(value)
end

--- The bytes of standard input, refusing a terminal, where nothing
--- would ever end them.
local function read_stdin(): string?, string
  return bare.stdin_text("no file given and standard input is a terminal; give a file " ..
      "(written ./name, or after --, when its name begins with $), or pipe JSON in")
end

local standard: verb.Io = {
  out = bare.out,
  err = bare.err,
  stdin = read_stdin,
}

--- `found` with each place once, where it first appears: a query such
--- as `$..*..a` reaches one value by more than one way, and RFC 9535
--- lists it once for each.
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

--- The matches of `found` that no other match holds: a match inside
--- another is flattened with it, and listing it again would print each
--- of its leaves once per match above it (`$..a` over nested `a`s,
--- `$..*`). A pointer's prefixes ending before a `/` are its ancestors',
--- since a name's own `/` is written `~1`.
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

--- The steps of a singular `query`, as [`Json.get`] takes them: names,
--- and indices counted from 1 (or from the end when negative).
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

--- One match as a line of output: with `as_text`, its value, a string
--- as its text; else its `path = value` line. nil and why when the value
--- does not encode.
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

--- `--lines`: the query run on each line of the JSON Lines `text`, and
--- what it finds printed in the lines' order, a value to a line: a
--- singular query's value as compact JSON (a string as its text with
--- `-r`), and each match of a query of many values as a query prints it
--- alone. A line with no match prints nothing. It decodes some lines at
--- a time ([`Json.line_reader`]), so `--exists` stops at the first line
--- that holds the path, and what was found before a line that is not
--- JSON prints before the complaint. The exit code: 0 when some line
--- holds a match, 1 when none does.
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
  -- What printed so far goes out before a complaint and its exit code.
  local function stop(line: string, code: integer): integer
    if not flush() then return bare.undone end
    complain(line)
    return code
  end
  -- One line of the text, `record`: false when the run must end, with
  -- its exit code.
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
      if encoded == nil then return false, stop(plain(tostring(refused)), bare.failed) end
      held[#held + 1] = encoded
      return true, 0
    end
    local selected, select_trouble = Json.select(record, request.query)
    if selected == nil then return false, stop(plain(tostring(select_trouble)), bare.refused) end
    if #selected > 0 then
      found = true
      if exists then return false, bare.ok end
    end
    for _, item in ipairs(distinct(selected)) do
      local line, why = match_line(item, request.raw)
      if line == nil then return false, stop(plain(why), bare.failed) end
      held[#held + 1] = line
    end
    return true, 0
  end
  while true do
    local records, decode_trouble = reader:read(lines_held)
    if records == nil then
      return stop((request.file or "standard input") .. ": " .. tostring(decode_trouble), bare.undone)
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

--- `cosmic json [options] [<path>] [<file>|-]`: prints the value at the
--- path, and returns the exit code: 0 found, 1 the path is not there
--- (or `--keys` was asked of a scalar), 2 a command line it refused, 5 a
--- file, a text or a write it could not use.
--- @param argv the command line, `json` at slot 1
--- @param io where the text is read and written; the process's own when nil
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  local complain = bare.complainer("json", to.err)
  local function written(ok: boolean, why: string): integer
    return bare.written(complain, ok, why)
  end
  local parsed, trouble = arguments(argv)
  if parsed == nil then
    complain(trouble .. "; " .. usage)
    return bare.refused
  end
  local request: verb.Request = parsed
  local text: string?
  local read_trouble: string
  local file = request.file
  if file == nil then
    text, read_trouble = to.stdin()
  else
    local read, why = Fs.read(file)
    text, read_trouble = read, if why ~= nil then tostring(why) else "" end
  end
  if text == nil then
    local named = request.file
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
    complain((request.file or "standard input") .. ": " .. tostring(decode_trouble))
    return bare.undone
  end
  local selected, select_trouble = Json.select(document, request.query)
  if selected == nil then
    complain(plain(tostring(select_trouble)))
    return bare.refused
  end
  local matches: {Json.Match} = selected
  -- What `--flat` and a query of many values print: one `path = value`
  -- line per leaf or match; `-r` prints the matches as their text, one
  -- to a line.
  local function print_lines(found: {Json.Match}, as_text: boolean): integer
    local lines: mut {string} = {}
    for _, item in ipairs(found) do
      local line, why = match_line(item, as_text)
      if line == nil then
        complain(plain(why))
        return bare.failed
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
    return bare.failed
  end
  return written(to.out(encoded .. "\n"))
end

--- The `json` verb as [`cmd/cosmic/verb_list.tl`] lists it. Reads a document it
--- is given, never the tree, so never stale-checked either.
verb.spec = {
  name = "json",
  guide = "a quick question about a JSON file",
  tests = { "cmd.cosmic.json_test", "cmd.cosmic.json_tool_test", "cmd.cosmic.json_query_test" },
  run = function(argv: {string}): integer return verb.run(argv) end,
  bare = true,
  takes = "a path and a file",
  exits = "`json` prints its value and nothing after, for a pipe, and exits 0 when it found the path, 1 when the path is not there, 2 for a command line it refused, 5 for a file or a text it could not read, or a write that failed.",
  passthrough = "its output is data for a pipe, so its exit status is the verdict (cmd/cosmic/json_test.tl)",
}

return verb
