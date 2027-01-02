--- JSON text to Lua values and back. `decode` returns a [`Json.Value`], the closed union of what JSON can hold.
--- Narrow it with `is`. To read it as a record of your own, check it with [`cosmic.shape`]:
--- `Shape.record_of("Job"):into(value)` returns a `Job`, or the path of the first field that does not fit. Do not
--- cast fields with `as`, which checks nothing (`cosmic docs cosmic.shape`).
---
--- Reading is RFC 8259 and nothing else: no comments, no trailing commas, no NaN, and a string must be UTF-8 with no
--- lone surrogate. A failure names the line and column where the text stopped being JSON. What it refuses is what
--- comes first in the text.
---
--- `decode(text, { json5 = true })` reads JSON5 instead, for text people write, like configuration: comments,
--- trailing commas, single-quoted strings, unquoted keys, hexadecimal and `+`/`.5`/`5.` numbers, NaN and Infinity.
--- This JSON5 is a little wider than the specification: it also takes escapes such as `\a` and `\e`, unquoted keys
--- with any character past U+007F, and `nan`, `inf` and `infinity` in any case. Output is always RFC 8259, which
--- every JSON5 reader reads.
---
--- `decode(text, { hash_comments = true })` also reads `#` line comments in both JSON and JSON5 (neither format
--- includes them). With `json5`, it reads a text that YAML reads too, written in YAML's flow style, such as a GitHub
--- workflow. That text has:
---
--- - double-quoted strings
--- - keys quoted unless they are identifiers that YAML reads as their text
---   (YAML does not read `on`, `no` and `null` as their text)
--- - a space after each `:`, and a space before each `#`
---
---     local text = '{\n  # what GitHub shows\n  name: "ci",\n}'
---     local workflow = assert(Json.decode_object(text, { json5 = true, hash_comments = true }))
---     assert(workflow["name"] == "ci")
---
--- [`cosmic.yaml`] reads YAML in its other styles too.
---
---     local value, why = Json.decode('{"name": "cosmic", "tags": ["lua"]}')
---     if value == nil then error(tostring(why)) end
---
--- Every fallible function returns its value alone on success, and `nil` and a [`Failure`] on failure. The failure's
--- text starts with `json: `, and names the line and column when the error has a position in the text. A value read
--- is never nil: a document containing only `null` decodes to [`Json.null`].
---
--- A number decodes to an integer when it is written as one and fits in 64 bits, and to a float otherwise, so
--- `9007199254740993` survives a round trip exactly and `1.0` stays a float. An encoded float is the shortest text
--- that reads back to the same float.
---
--- Lua tables cannot hold nil, so JSON `null` decodes to nil by default: a null-valued key is absent, and a null in
--- an array leaves a hole. `decode(text, { null_value = Json.null })` puts [`Json.null`] where the text says `null`,
--- and [`Json.null`] encodes as `null`, so the round trip is whole. An array with a hole is an error to encode, never
--- a silent truncation, unless it was marked [`Json.with_holes`], which writes each hole as `null`.
---
--- A decoded array carries a mark ([`Json.is_array`]), so an empty `[]` encodes back as `[]` and not `{}`;
--- [`Json.array`] marks a table you build. An unmarked table is an object when every key is a string, an array when
--- every key is an integer from 1 up, and an error when its keys mix the two or are anything else ([`Json.layout`]
--- says which).
---
--- Two functions write JSON, and the value's type determines which to call. [`Json.encode`] takes a [`Json.Value`]: a
--- string, a number, a boolean, [`Json.null`], or an array or object of those. The checker verifies a literal
--- (`Json.encode({ name = "x", tags = { "a" } })`) or a map of your own, and refuses a function, a record, a class or
--- a nil where it is written. [`Json.encode_any`] takes `any`, for a record or class the checker cannot see into. It
--- uses the same rules and returns the same error at run time for values that are not JSON.
---
--- [`Json.decode`] and [`Json.get`] return a [`Json.Value`]. Unless you pass `null_value = Json.null`, `null` decodes
--- to nil. In an array, that nil is a hole, which [`Json.encode`] refuses. To get a value that [`Json.encode`]
--- accepts, decode with `null_value = Json.null`.
---
--- To explore a document whose shape is not known, `Json.encode_any(v, { layout = "fractured" })` formats a value.
--- [`Json.decode_object`] and [`Json.decode_array`] narrow the outermost value so you can `pairs` or `ipairs` it
--- without a cast. [`Json.quote`] formats a key for a message of your own.
---
--- An object with a duplicate key is refused, naming the second occurrence. Readers disagree on which entry wins, so
--- duplicate keys make the same text mean different things to different parsers. Keys are compared as decoded, so
--- `"a"` and `"\u0061"` are the same key. `decode(text, { duplicate_keys = true })` accepts duplicate keys, and the
--- last member for a key wins. Encoded objects list their keys in byte order, so the same value always encodes to the
--- same text.
---
--- Three functions work on JSON text directly, without building a value:
---
--- - [`Json.check`] checks whether `decode` accepts the text.
--- - [`Json.format`] rewrites it in any [`Json.TextLayout`], keeping members in their original order and numbers as
---   written.
--- - [`Json.canonical`] writes its RFC 8785 canonical form, for digests or signatures that two programs must agree
---   on.
---
---     assert(Json.format('{ "b": 1.50, "a": [ ] }') == '{"b":1.50,"a":[]}')
---     assert(Json.canonical('{"b": 1.50, "a": []}') == '{"a":[],"b":1.5}')
---
--- A failure outside syntax, such as a duplicate key or nesting past `max_depth`, also names its location by JSON
--- Pointer (with 0-based array indexes): `json: duplicate key at line 3, column 5 (pointer "/users/1/role")`. Every
--- message in this module names a place this way. A pointer too long for a message keeps its innermost segments as
--- `pointer ending "..."`.
---
--- A place in a value has three representations:
---
--- - [`Json.Steps`] use Lua indexing: `{"users", 2, "role"}`, counted from 1 or negative from the end.
--- - A JSON Pointer (RFC 6901), `/users/1/role`, counts from 0.
--- - A JSONPath query (RFC 9535), `$.users[1].role`, counts from 0.
---
--- [`Json.pointer`] and [`Json.path`] convert steps to a pointer or path, [`Json.from_path`] parses a path back to
--- steps, and [`Json.get`] follows steps. [`Json.query`] parses a JSONPath query that can select many values (`*`,
--- `..`), using a strict subset without filters, slices or unions. [`Json.select`] runs the query.
---
--- This module only computes. [`cosmic.json.file`] reads a file of JSON.
--- @computes

-- The raw module behind this one lives under the reserved `internal.cosmic.` namespace. See cosmic/store.tl for why
-- it is off the public surface.
local type raw_json = require("internal.cosmic.json")

local raw = require("internal.cosmic.json")

local Array = require("cosmic.array")
local Failure = require("cosmic.failure")
local FieldPath = require("internal.cosmic.field_path")
local String = require("cosmic.string")

local record Json
  --- How [`Json.encode`] and [`Json.format`] lay their text out.
  enum TextLayout
    --- On one line, with no space (the default).
    "compact"
    --- Over lines, one member or element to a line, indented by two
    --- spaces a level.
    "expanded"
    --- Human-readable layout following FracturedJson (https://github.com/j-brooke/FracturedJson) default rules, with
    --- a two-space indent:
    ---
    --- - A line holds at most `width` characters, including indent, when values allow. A longer value is still
    ---   written whole. A character is a UTF-8 code point, regardless of terminal display width.
    --- - A value's complexity is its nesting depth: 0 for a scalar or an empty array or object, otherwise 1 more than
    ---   its most complex member.
    --- - A value of complexity 2 or less is written on one line when it fits. Its brackets are padded inside when it
    ---   nests: `[1, 2]`, but `[ [1, 2], [3] ]`.
    --- - An array of complexity 2 or less with 3 or more elements places several elements per line when 3 fit on one
    ---   line, aligned in columns when that fits.
    --- - An array or object whose members (rows) are all arrays or all objects (possibly including `null`), each of
    ---   complexity 2 or less, formats as a table when its rows fit: one member per line, fields in aligned columns.
    ---   Object row fields appear in the order they first occur, and a missing field leaves its column blank. A table
    ---   that is too wide drops its deepest columns from alignment first. Rows do not form a table if one holds an
    ---   array or object and another holds a scalar in the same field, or if any row has duplicate keys.
    --- - A number column aligns its numbers by their decimal point.
    --- - Anything else uses `expanded` layout. An object aligns its values in one column when its longest key is at
    ---   most 16 characters longer than its shortest.
    "fractured"
  end

  --- Options for `encode`. Every field is optional.
  record EncodeOptions
    --- How to lay the text out (default `"compact"`).
    layout?: Json.TextLayout
    --- The most characters a line of `"fractured"` text holds, indent
    --- included, where its values allow (default 120). A value longer
    --- than that is still written whole. Raises when it is less than 1.
    width?: integer
    --- Maximum nesting depth of arrays and objects, from 1 to [`Json.depth_limit`] (1000; default
    --- [`Json.default_depth`], 64). A value outside this range raises. A table that contains itself fails here.
    mut max_depth?: integer
    --- Write every character past U+007F as a `\uXXXX` escape (a pair of escapes above U+FFFF) so the output is pure
    --- ASCII and can travel in an HTTP header (default false). Decoding it produces the same value. A string that is
    --- not valid UTF-8 is still refused.
    mut ascii?: boolean
  end

  --- Options for [`Json.format`]. Every field is optional. Options for reading the text have the same meaning as in
  --- `decode`.
  record FormatOptions
    --- How to lay the text out, as `encode` takes it (default
    --- `"compact"`).
    layout?: Json.TextLayout
    --- The most characters a line of `"fractured"` text holds, as
    --- `encode` takes it. [`Json.canonical`] takes neither: its text is
    --- always compact.
    width?: integer
    --- How many arrays and objects may nest, as `decode` takes it.
    max_depth?: integer
    --- Read JSON5, as `decode` does; what is written is RFC 8259.
    json5?: boolean
    --- Read `#` line comments, as `decode` does.
    hash_comments?: boolean
    --- Read a lone surrogate escape as U+FFFD, as `decode` does.
    lone_surrogates?: boolean
    --- Read an object that holds a key twice rather than refusing it
    --- (default false); each member is written, in its place.
    duplicate_keys?: boolean
  end

  --- Options for [`Json.canonical`]. Every field is optional and has the same meaning as in `decode`. Duplicate keys
  --- are always refused because RFC 8785 has no form for them.
  record CanonicalOptions
    --- How many arrays and objects may nest, as `decode` takes it.
    max_depth?: integer
    --- Read JSON5, as `decode` does.
    json5?: boolean
    --- Read `#` line comments, as `decode` does.
    hash_comments?: boolean
    --- Read a lone surrogate escape as U+FFFD, as `decode` does.
    lone_surrogates?: boolean
  end

  --- Options for `decode`. Every field is optional.
  record DecodeOptions
    --- What to put where the text says `null`, so a Lua table can hold
    --- it. Only [`Json.null`], the stand-in that encodes back as `null`.
    mut null_value?: Json.Null
    --- Maximum nesting depth of arrays and objects, from 1 to [`Json.depth_limit`] (1000; default
    --- [`Json.default_depth`], 64). A value outside this range raises.
    max_depth?: integer
    --- Read JSON5 rather than RFC 8259 JSON (default false). NaN and
    --- Infinity decode to the float they name.
    json5?: boolean
    --- Read a line comment that begins with `#`, as YAML and shells
    --- write one, besides whatever else the text is (default false). It
    --- ends where a `//` comment would.
    hash_comments?: boolean
    --- Decode an integer that does not fit in 64 bits, or a number past a double's range, as a [`Json.Number`]
    --- holding its text instead of the nearest float (default false). For example, `18446744073709551615` stays exact
    --- and encodes back as that number. Use this for large unsigned IDs.
    big_numbers?: boolean
    --- Read a lone surrogate escape (`\ud83d` without a low half, or a low half alone) as U+FFFD instead of failing
    --- (default false). This handles text cut mid-character, as Python's json module and Claude Code transcripts can
    --- produce. A valid surrogate pair still decodes to the character it names. Keys that differ only in lone
    --- surrogates become identical and are refused as duplicate keys unless `duplicate_keys` is set.
    lone_surrogates?: boolean
    --- Read an object that holds a key twice, the last of its members
    --- standing, rather than refusing it (default false).
    mut duplicate_keys?: boolean
    --- Builds only the values these paths reach and leaves the rest of the document out. Each path is a
    --- [`Json.Steps`] with 1-based positions (none from the end). For example, `{{"user", "name"}, {"id"}}` decodes a
    --- tweet as `{user = {name = ...}, id = ...}`. The whole text is still checked, so `decode` still refuses the
    --- same texts. Unselected values allocate no table or string, which is much faster for a few fields of a large
    --- document. A path that reaches nothing is left out. An array keeps each selected element at its position,
    --- marked as one that may have holes. An empty path keeps the whole value. A text that is neither an array nor an
    --- object is kept whole.
    only?: {Json.Steps}
  end

  --- How a Lua table encodes: see [`Json.layout`].
  type TableLayout = raw.TableLayout

  --- How [`Json.members`] reads a table.
  record MembersOptions
    --- List the integer keys of a marked array that has a gap.
    gaps?: boolean
  end

  --- What a walk over a table visits: see [`Json.members`].
  record Members
    --- How the table encodes: see [`Json.layout`].
    layout: Json.TableLayout
    --- The keys to visit, in order: an object's or a hole's, and a marked
    --- array's integer keys when it has a gap; none for any other array.
    keys: {string | integer}
    --- An array's highest index, 0 for any other layout.
    extent: integer
  end

  --- A JSON Lines text read some lines at a time, from
  --- [`Json.line_reader`], so a large text is not held as values all at
  --- once.
  interface LineReader
    --- Returns up to `most` decoded lines as a marked array, read as [`Json.decode_lines`] reads them. The array
    --- holds fewer than `most` only at the end of the text. Returns false once every line has been read. Returns nil
    --- and a [`Failure`] naming the line when a line is not JSON, and returns that same failure on every later read.
    --- A `null` line leaves a hole unless `null_value` is given, so pass `null_value` to count the values with `#`.
    next: function(LineReader, most: integer): ({Json.Value} | false) | (nil, Failure)
  end

  --- The type of [`Json.null`], the one value of it.
  type Null = raw_json.Null

  --- A JSON number past what a Lua number keeps exactly, created by [`Json.decode`] under `big_numbers` or by
  --- [`Json.number`]. It is a userdata holding the number's text, which `encode` writes as it is. `tostring` returns
  --- the text, and two values are `==` when their texts match. [`Json.compare_numbers`] orders them, and
  --- [`Json.diff`] compares them exactly.
  type Number = raw_json.Number

  --- A JSON value represented in Lua: a string, a number, a boolean, [`Json.null`], a [`Json.Number`], or an array or
  --- object of these, nested up to [`Json.depth_limit`]. [`Json.encode`] and `Web.json` take it, so
  --- `Json.encode({ name = "x", n = 1, tags = { "a", "b" } })` is checked where it is written. A record, a class or
  --- nil is not a [`Json.Value`]; see [`Json.encode_any`]. [`Json.decode`] returns a [`Json.Value`].
  type Value = string | number | boolean | Json.Null | Json.Number | {Json.Value} | {string: Json.Value}

  --- A path to a value inside another, as Lua steps. Each step is a member name (a string) or an array position (an
  --- integer). Positions count from 1, or from the end when negative (-1 is the last, as in `string.sub`).
  --- `{"users", 3, "name"}` is the third user's name: `/users/2/name` in JSON Pointer and `$['users'][2]['name']` in
  --- JSONPath, which count from 0.
  type Steps = {string | integer}

  --- What a JSONPath selector selects: see [`Json.Segment`].
  enum SelectorKind
    --- An object's member of one name.
    "name"
    --- An array's element at one index.
    "index"
    --- Every member of an object, every element of an array.
    "wildcard"
  end

  --- One segment of a JSONPath query. Its selector applies to the values the query has reached. For a descendant
  --- segment (`..`), it also applies to every value beneath them.
  record Segment
    --- Whether it is a descendant segment.
    descendant: boolean
    --- What it selects.
    mut kind?: Json.SelectorKind
    --- The member's name, for a "name" selector.
    mut name?: string
    --- The element's index, for an "index" selector: counted from 0,
    --- or from the end when negative, as JSONPath writes it.
    mut index?: integer
  end

  --- A JSONPath query (RFC 9535), as [`Json.query`] reads one.
  record Query
    --- The query as it was written.
    text: string
    --- Its segments, in order.
    segments: {Json.Segment}
  end

  --- One value a query selected, and where it is.
  record Match
    --- The steps from the queried value to it, each position counted
    --- from 1.
    steps: Json.Steps
    --- The value itself.
    value: any
  end

  --- One place where two values differ, as [`Json.diff`] reports it.
  record Difference
    --- Where, as a JSON Pointer (RFC 6901): "" for the whole value.
    path: string
    --- The wanted value there; nil when the wanted value has nothing at
    --- `path`. A [`Json.null`] is a value, not nothing.
    want?: Json.Value
    --- The value found there; nil when it has nothing at `path`.
    got?: Json.Value
  end

  --- Options for [`Json.select`]. Every field is optional.
  record SelectOptions
    --- How deep a descendant segment (`..`) may walk, 1 to
    --- [`Json.depth_limit`] (the default); a value outside that raises. A
    --- table that contains itself fails here.
    max_depth?: integer
    --- The maximum number of values that descendant segments (`..`) after the first may walk in total. A value under
    --- 1 raises. The first descendant segment walks each value once. Later ones revisit a value for each match above
    --- it, so a chain like `$..*..*` multiplies work and matches. `select` fails past this limit. Defaults to four
    --- times the values walked by the first segment, with a minimum of 100000.
    max_walked?: integer
  end

  --- The stand-in for JSON `null`: pass it as `null_value` to keep a
  --- document's nulls, and it encodes as `null`. It is a userdata, so
  --- indexing it by mistake raises; `v == Json.null` is the test.
  null: Json.Null

  --- How many arrays and objects may nest when `max_depth` is not
  --- given: 64.
  default_depth: integer

  --- The most `max_depth` may be: 1000. Each level of nesting is a
  --- level of recursion in the core, on the C stack.
  depth_limit: integer
end

Json.null = raw.null
Json.default_depth = raw.default_depth
Json.depth_limit = raw.depth_limit

--- What a function returns for a failure of this module: nil and a
--- [`Failure`] of `why` under the module's name.
local refuse <const> = Failure.refuser("json")

--- How every walk here lists a table: one value, so no walk makes its own.
local GAPS <const>: Json.MembersOptions = { gaps = true }

--- Returns `v` as a map of values, or nil if it is not one.
local function members_of(v: any): {string: Json.Value}?
  if v is {string: Json.Value} then return v end -- checked: is_on_record
  return nil
end

--- Returns `v` as a list of values, or nil if it is not one.
local function items_of(v: any): {Json.Value}?
  if v is {Json.Value} then return v end -- checked: is_on_record
  return nil
end

--- Returns `v` as a [`Json.Value`] if it matches one of its arms, or nil otherwise. A table is checked by its tag
--- alone, as [`Json.decode`] builds it. This is the single place that narrows the core's raw `any`.
local function value_of(v: any): Json.Value?
  if v is string then return v end
  if v is number then return v end
  if v is boolean then return v end
  if rawequal(v, Json.null) then return Json.null end
  local big = raw.as_number(v)
  if big ~= nil then return big end
  local object = members_of(v)
  if object == nil or Json.layout(object) == "mixed" then return nil end
  return object
end

--- Returns a decoded value from the core as a [`Json.Value`]. A `null` read as nil becomes [`Json.null`], so a
--- decoded value is never nil.
local function decoded(v: any): Json.Value
  local value = value_of(v)
  if value == nil then return Json.null end
  return value
end

--- Returns an error reason if step `i` of a path is invalid, or nil if it is valid (a UTF-8 string or a nonzero
--- integer).
local function bad_step(i: integer, step: string | integer): string?
  if step is string then
    if utf8.len(step) == nil then return ("step %d is a name that is not UTF-8"):format(i) end
    return nil
  end
  if step == 0 then
    return ("step %d is 0: positions count from 1, or from -1 at the end"):format(i)
  end
  return nil
end

local type Selection = raw.Selection

--- Returns `paths` as the selection [`raw.decode`] takes for `only`, or false if any path is empty (which keeps the
--- whole value). A path that ends where a longer path continues keeps the whole value at that point. Returns nil and
--- a [`Failure`] if a path has an invalid step.
local function selection(paths: {Json.Steps}): (Selection | false) | (nil, Failure)
  local root: Selection = { whole = false, names = {}, positions = {} }
  for i, steps in ipairs(paths) do
    if #steps == 0 then root.whole = true end
    local node = root
    for j, step in ipairs(steps) do
      local bad = bad_step(j, step)
      if bad == nil and step is integer and step < 0 then
        bad = ("step %d is %d: positions here count from 1, not from the end"):format(j, step)
      end
      if bad ~= nil then return refuse(("only: path %d: %s"):format(i, bad)) end
      local child: Selection?
      if step is string then child = node.names[step] else child = node.positions[step] end
      if child == nil then
        child = { whole = false, names = {}, positions = {} }
        if step is string then node.names[step] = child else node.positions[step] = child end
      end
      if j == #steps then child.whole = true end
      node = child
    end
  end
  if root.whole then return false end
  return root
end

--- Decodes `text` with [`raw.decode`] under `opts`. When given, `record` is the JSON Lines line number for `text`,
--- named in any failure. `chosen` is a prebuilt `opts.only` from [`selection`] when the caller reuses it across many
--- texts. A text that is `null` alone, decoded without `null_value`, returns [`Json.null`], so a decoded value is
--- never nil.
local function decode_with(text: string, opts: Json.DecodeOptions, record?: integer,
                           null_value?: Json.Null, chosen?: Selection): (Json.Value) | (nil, Failure)
  if null_value == nil then null_value = opts.null_value end
  local only: Selection? = chosen
  if only == nil and opts.only ~= nil then
    local made, why = selection(opts.only)
    if made == nil then return nil, why end
    if made ~= false then only = made end
  end
  local value, err = raw.decode(text, null_value, opts.max_depth, opts.json5,
    opts.big_numbers, opts.lone_surrogates, record, opts.hash_comments,
    opts.duplicate_keys, only)
  if err ~= "" then return refuse(err) end
  return decoded(value)
end

--- Parses JSON text into a [`Json.Value`]. Returns nil and a [`Failure`] naming the line and column when the text is
--- not a single JSON value, has a duplicate object key, or nests past `max_depth`. A `null` inside the value is nil
--- unless `null_value` is given. A text that is `null` alone returns [`Json.null`], so a decoded value is never nil.
--- To read the result as your own record, check it with [`cosmic.shape`]: `Shape.record_of("Job"):into(value)`
--- returns a `Job`, or nil and the path of the first field that does not fit. By contrast, `value.cmd as {string}`
--- checks nothing, so a wrong field fails later, far from the text. To check only the outermost value, narrow it with
--- `is`, or use [`decode_object`] or [`decode_array`].
function Json.decode(text: string, opts?: Json.DecodeOptions): (Json.Value) | (nil, Failure)
  if opts == nil then
    local value, err = raw.decode(text)
    if err ~= "" then return refuse(err) end
    return decoded(value)
  end
  return decode_with(text, opts)
end

--- What JSON calls a decoded value, for a wrong-shape message.
local function kind(v: any): string
  if v == nil or rawequal(v, raw.null) then
    return "null"
  end
  if raw.as_number(v) ~= nil then return "number" end
  if type(v) == "table" then
    return if raw.is_array(v) then "array" else "object" end
  end
  return type(v)
end

--- Returns the object `text` holds as a map. Returns nil and a [`Failure`] when `text` is not JSON or its outermost
--- value is not an object.
function Json.decode_object(text: string, opts?: Json.DecodeOptions): ({string: Json.Value}) | (nil, Failure)
  local value, why = Json.decode(text, opts)
  if value == nil then return nil, why end
  local object = members_of(value)
  if object ~= nil and not raw.is_array(object) then
    return object
  end
  return refuse("expected a JSON object, got " .. kind(value))
end

--- Returns the array `text` holds as a list. Returns nil and a [`Failure`] when `text` is not JSON or its outermost
--- value is not an array.
function Json.decode_array(text: string, opts?: Json.DecodeOptions): ({Json.Value}) | (nil, Failure)
  local value, why = Json.decode(text, opts)
  if value == nil then return nil, why end
  local list = items_of(value)
  if list ~= nil and raw.is_array(list) then
    return list
  end
  return refuse("expected a JSON array, got " .. kind(value))
end

--- `value` encoded under `opts`: what [`Json.encode`] and [`Json.encode_any`] return.
local function encoded(value: any, opts?: Json.EncodeOptions): (string) | (nil, Failure)
  local text: string?
  local err: string
  if opts == nil then
    text, err = raw.encode(value)
  else
    text, err = raw.encode(value, opts.layout, opts.max_depth, opts.ascii, opts.width)
  end
  if text == nil then return refuse(err) end
  return text
end

--- Serializes `value` as [`Json.encode`] does, for a value of any type: your own record or class, a decoded value, or
--- nil (which encodes as `null`). Because the type checker cannot see inside it, invalid values fail at run time with
--- the same message rather than at the call site. Call [`Json.encode`] for a value the checker can see.
function Json.encode_any(value: any, opts?: Json.EncodeOptions): (string) | (nil, Failure)
  return encoded(value, opts)
end

--- Serializes `value` as JSON text. Returns nil and a [`Failure`] when `value` holds:
---
--- - a function, or userdata other than [`Json.null`]
--- - NaN or an infinity
--- - a string that is not UTF-8
--- - a table whose keys are neither all strings nor all integers from 1 up
--- - an array with a hole
--- - nesting past `max_depth`
---
--- The message gives the location as a JSON Pointer (arrays counted from 0), such as
--- `json: cannot encode a function at pointer "/users/2/name"`.
---
--- Because `value` is a [`Json.Value`], the type checker verifies literals like
--- `{ name = "x", tags = { "a", "b" } }`, strings, numbers, booleans, [`Json.null`], and arrays or maps of those at
--- the call site. A record or class of your own, a decoded value, or nil is not a [`Json.Value`]; encode those with
--- [`Json.encode_any`].
function Json.encode(value: Json.Value, opts?: Json.EncodeOptions): (string) | (nil, Failure)
  return encoded(value, opts)
end

--- Returns true when `decode(text, opts)` would read `text`, or nil and the [`Failure`] it would fail with. It builds
--- no value, so it costs a fraction of a decode. `null_value` has no effect.
function Json.check(text: string, opts?: Json.DecodeOptions): (true) | (nil, Failure)
  local o: Json.DecodeOptions = opts or {}
  if o.only ~= nil then
    local made, why = selection(o.only)
    if made == nil then return nil, why end
  end
  local ok, err = raw.check(text, o.max_depth, o.json5, o.lone_surrogates, o.hash_comments,
    o.duplicate_keys, o.big_numbers)
  if not ok then return refuse(err) end
  return true
end

--- Rewrites the JSON value in `text` as RFC 8259 text, either with no spaces or laid out according to `layout` (as
--- `encode` does). Returns nil and a [`Failure`] for anything `decode` would refuse, with the same message. Also
--- returns nil and a [`Failure`] naming the location for NaN or an infinity, which JSON cannot represent.
---
--- Otherwise nothing changes: members keep their order, strings keep their characters (escaped only where JSON
--- requires), and numbers keep their text, including `1.50` and thirty-digit numbers. JSON5 number forms are
--- rewritten as RFC 8259 numbers: `+1` as `1`, `.5` as `0.5`, `5.` as `5.0`, and `0x1F` as `31`.
function Json.format(text: string, opts?: Json.FormatOptions): (string) | (nil, Failure)
  local o: Json.FormatOptions = opts or {}
  local out, err = raw.format(text, o.max_depth, o.json5, o.lone_surrogates, o.hash_comments,
    o.duplicate_keys, o.layout, false, o.width)
  if out == nil then return refuse(err) end
  return out
end

--- Returns the JSON value in `text` in the canonical form of RFC 8785 (the JSON Canonicalization Scheme): no
--- whitespace, object members sorted by their keys' UTF-16 code units, strings escaped only where JSON requires, and
--- every number written as ECMAScript writes the double it parses to (so `1.0`, `1` and `1e0` all become `1`). Two
--- texts for the same value produce the same bytes, for a digest or a signature. An integer past 2^53 becomes the
--- nearest double, as the scheme requires; keep an identifier that large in a string. Returns nil and a [`Failure`]
--- if `decode` would refuse `text`, if an object has a duplicate key, or if a number is NaN, an infinity, or outside
--- the range of a double.
---
---     local text = '{"b": [1.0, 2e2], "a": "\\u00e9"}'
---     assert(Json.canonical(text) == '{"a":"\u{e9}","b":[1,200]}')
function Json.canonical(text: string, opts?: Json.CanonicalOptions): (string) | (nil, Failure)
  local o: Json.CanonicalOptions = opts or {}
  local out, err = raw.format(text, o.max_depth, o.json5, o.lone_surrogates, o.hash_comments,
    false, nil, true)
  if out == nil then return refuse(err) end
  return out
end

-- Returns the selection for `opts.only`, or false if it is nil or keeps the whole value. Returns nil and a
-- [`Failure`] if it is refused.
local function lines_selection(opts: Json.DecodeOptions): (Selection | false) | (nil, Failure)
  if opts.only == nil then return false end
  return selection(opts.only)
end

-- Some lines' values, and the byte and line the next read starts at
-- (nil where the text is done).
local record Batch
  values: {Json.Value}
  at: integer?
  line: integer?
end

-- Returns up to `most` values from `text` starting at byte `at` (line `line`), or nil and a failure if a line does
-- not decode.
local function lines_from(text: string, opts: Json.DecodeOptions, chosen: Selection?, at: integer,
                          line: integer, most?: integer): (Batch) | (nil, Failure)
  -- One C call splits the lines and decodes each, with no Lua call per line. Failure messages use the record's own
  -- line number: the decoder would otherwise count a lone \r (or, in JSON5, U+2028 or U+2029) inside a record as a
  -- line end, which is not a record boundary.
  local values, err, next_at, next_line = raw.decode_lines(text, opts.null_value, opts.max_depth,
    opts.json5, opts.big_numbers, opts.lone_surrogates, opts.hash_comments,
    opts.duplicate_keys, chosen, at, line, most)
  -- What [`decode_lines`] built is an array of what `decode` builds.
  local items = items_of(values)
  if items == nil then return refuse(err) end
  return { values = items, at = next_at, line = next_line }
end

--- Returns the values from JSON Lines text (NDJSON), one JSON value per line, in a marked array. Skips blank lines;
--- lines may end in `\r\n`. `opts` applies to every line, and a `null` line leaves a hole unless `null_value` is set.
--- Returns nil and a [`Failure`] naming the line if a line is not valid JSON.
function Json.decode_lines(text: string, opts?: Json.DecodeOptions): ({Json.Value}) | (nil, Failure)
  local line_opts: Json.DecodeOptions = opts or {}
  local chosen, why = lines_selection(line_opts)
  if chosen == nil then return nil, why end
  local batch, err = lines_from(text, line_opts, if chosen ~= false then chosen else nil end, 1, 1)
  if batch == nil then return nil, err end
  return batch.values
end

local class LinesOfText is Json.LineReader
  text: string
  opts: Json.DecodeOptions
  chosen: Selection?
  -- The byte the next read starts at, and its line; nil once the text is read.
  mut at?: integer
  mut line: integer
  -- Why a read failed, which every later one returns too.
  mut failed?: Failure

  function next(self, most: integer): ({Json.Value} | false) | (nil, Failure)
    if most < 1 then error(("json: next(%d): read at least one value"):format(most), 2) end
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    local at = self.at
    if at == nil then return false end
    local batch, why = lines_from(self.text, self.opts, self.chosen, at, self.line, most)
    if batch == nil then
      self.failed = why
      return nil, why
    end
    self.at = batch.at
    local next_line = batch.line
    if next_line ~= nil then self.line = next_line end
    return batch.values
  end
end

--- Returns a reader for the JSON Lines text `text` that decodes a batch of lines per read, with the same rules as
--- [`Json.decode_lines`]. A filter over a large text holds only the lines it reads and can stop early without reading
--- the rest. Returns nil and a [`Failure`] if `opts` is refused.
---
---     local lines = assert(Json.line_reader('{"n": 1}\n{"n": 2}\n'))
---     local values = lines:next(100)!
---     assert(values ~= false and #values == 2 and lines:next(100) == false)
function Json.line_reader(text: string, opts?: Json.DecodeOptions): (Json.LineReader) | (nil, Failure)
  local line_opts: Json.DecodeOptions = opts or {}
  local chosen, why = lines_selection(line_opts)
  if chosen == nil then return nil, why end
  local reader: LinesOfText = { text = text, opts = line_opts, chosen = if chosen ~= false then chosen else nil end,
    at = 1, line = 1, failed = nil }
  return reader
end

--- Marks `t` as a JSON array so it encodes as `[]` even when empty, and returns it with its original type (an array
--- of records stays one). With no argument, returns a new empty array of the expected type. A table marked by
--- [`Json.with_holes`] keeps that mark. Raises if `t` already has a metatable.
function Json.array<T>(t?: {T}): {T}
  if t == nil then
    return raw.array()
  end
  return raw.array(t)
end

--- Returns whether `v` is a table marked as a JSON array (built by `decode` or marked by [`Json.array`]).
function Json.is_array(v: any): boolean
  return raw.is_array(v)
end

--- Returns a [`Json.Number`] holding `text`, which `encode` writes verbatim. Use this for numbers that a Lua number
--- cannot hold exactly, such as a 128-bit ID or a fixed-scale decimal. Returns nil and a [`Failure`] if `text` is not
--- an RFC 8259 number (no `+`, no leading zero, digits on both sides of a decimal point).
---
---     local id = assert(Json.number("340282366920938463463374607431768211455"))
---     assert(assert(Json.encode({ id = id })) == '{"id":340282366920938463463374607431768211455}')
function Json.number(text: string): (Json.Number) | (nil, Failure)
  local n, why = raw.number(text)
  if n == nil then return refuse(("%s is %s"):format(Json.quote(text), why)) end
  return n
end

--- Returns `v` if it is a [`Json.Number`], or nil otherwise.
function Json.as_number(v: any): Json.Number?
  return raw.as_number(v)
end

--- Returns -1, 0 or 1 as `a` is less than, equal to or greater than `b`, or nil if either is NaN. Either argument may
--- be a [`Json.Number`], which Lua's `<` does not order and whose `==` compares text (`1e3` is not equal to `1000`).
--- Comparisons are exact for integers and Json.Numbers (an exponent past 10^18 is read as 10^18). A float is compared
--- as a double, so it may equal two different integers; sort with this only when no float is present.
---
---     local id = assert(Json.number("18446744073709551617"))
---     assert(Json.compare_numbers(id, assert(Json.number("18446744073709551616"))) == 1)
---     assert(Json.compare_numbers(1000, assert(Json.number("1e3"))) == 0)
function Json.compare_numbers(a: number | Json.Number, b: number | Json.Number): integer?
  return raw.compare_numbers(a, b)
end

--- Marks `items` itself, not a copy, as an array and returns it. If `items` has a hole (a missing index below its
--- highest key), the array is marked as allowing holes. [`Json.encode`] and [`Json.encode_any`] write it up to its
--- highest key and encode each missing index as `null`, at any depth, so later changes to `items` change what it
--- encodes as. For example, `{ [1] = "a", [3] = "c" }` encodes as `["a",null,"c"]`, and as `["a"]` if its last item
--- is removed. If `items` has no hole, it is marked like [`Json.array`], so adding a hole later still fails to
--- encode. [`Json.decode`] never returns an array marked as allowing holes.
---
--- Returns nil and a [`Failure`] if `items` has a key below 1 (naming the key) or already has a metatable. Encoding
--- refuses an array with more than 1048576 holes, because a high key costs nothing to create; use an object for data
--- that sparse. [`Json.to_value`] and [`Json.to_array`] refuse an array with a hole, naming its position; fill each
--- hole with [`Json.null`] first.
---
---     local row = assert(Json.with_holes({ [1] = "a", [3] = "c" }))
---     assert(Json.encode_any(row) == '["a",null,"c"]')
function Json.with_holes<T>(items: {integer: T}): ({integer: T}) | (nil, Failure)
  local count, top = 0, 0
  for key in pairs(items) do
    if key < 1 then
      return refuse(("an array with holes has keys from 1 up, not %d"):format(key))
    end
    count = count + 1
    if key > top then top = key end
  end
  if getmetatable(items) ~= nil then
    return refuse("a table that has a metatable already cannot be marked as an array with holes")
  end
  return raw.with_holes(items, top > count)
end

--- Returns how `t` encodes under `encode`'s rules:
---
--- - "array" for a marked array ([`Json.is_array`]) or a table whose keys are exactly the integers 1 to its length
--- - "object" for string keys only, including an empty table
--- - "hole" for integer keys from 1 up with a gap
--- - "mixed" for anything else
---
--- A marked array is classified without scanning it. Like `encode`, this reads keys raw and ignores any `__pairs`
--- metamethod.
---
---     assert(Json.layout({ 1, 2 }) == "array")
---     assert(Json.layout({ a = 1 }) == "object")
---     assert(Json.layout({ [1] = 1, [3] = 3 }) == "hole")
---     assert(Json.layout({ 1, a = 2 }) == "mixed")
function Json.layout(t: {any:any}): Json.TableLayout
  return raw.classify(t)
end

--- Returns `t`'s [`Json.layout`] together with what a walk over `t` visits. The keys are an object's string keys or a
--- hole's integer keys, sorted so elements around a gap keep their indexes. An array has no keys unless `opts.gaps`
--- is true and it is a marked array with a gap; then it lists its integer keys so a walk does not have to count up to
--- a stray high index. The extent is an array's highest index (where `rawlen` is only a border of a decoded array
--- that dropped a `null`), or 0 for any other layout. Unlike [`Json.layout`], this scans a marked array to find that
--- extent and to report "mixed" if it holds a key other than a positive integer.
function Json.members(t: {any:any}, opts?: Json.MembersOptions): Json.Members
  local layout, keys, extent = raw.classify(t, true, opts ~= nil and opts.gaps == true)
  return { layout = layout, keys = keys, extent = extent }
end

--- Returns the integer that `digits` spells in `base` (10 or 16). Callers must pass only valid digits and bound the
--- length so the value fits; this function checks neither.
local function integer_of(digits: string, base: integer): integer
  local value = 0
  for i = 1, #digits do
    local b = String.byte_at(digits, i)
    local digit = if b <= 57 then b - 48 elseif b <= 70 then b - 55 else b - 87 end
    value = value * base + digit
  end
  return value
end

--- Returns `s` as a JSON string literal for display in messages or JSON Path names. Escapes `"` and `\\`, and writes
--- every control character, U+0080 to U+009F, line separators, and bidirectional marks as `\u` escapes so keys and
--- values read safely. This is not a JSON encoder: it accepts any bytes, UTF-8 or not, whereas `encode` refuses
--- invalid UTF-8. Use [`Json.encode`] to write JSON.
function Json.quote(s: string): string
  return FieldPath.quote(s)
end

-- ---- paths ---------------------------------------------------------

--- Returns the JSON Pointer token for member `name`, with `~` escaped as `~0` and `/` as `~1`. Use [`Json.pointer`]
--- for a whole path; use this when extending a pointer one member at a time.
---
---     assert("/users/" .. Json.pointer_token("a/b") == "/users/a~1b")
function Json.pointer_token(name: string): string
  return (name:gsub("~", "~0"):gsub("/", "~1"))
end

--- Formats `pointer` for a message, matching the core's messages: `pointer "/users/2"`. If `pointer` is longer than
--- 199 bytes, keeps as many innermost segments as fit as `pointer ending "..."`. If even the innermost segment does
--- not fit, truncates it to at most 40 bytes followed by `...`.
local function at_pointer(pointer: string): string
  if #pointer < 200 then return "pointer " .. Json.quote(pointer) end
  local segments: mut {string} = {}
  for segment in pointer:gmatch("/[^/]*") do
    segments[#segments + 1] = segment
  end
  -- A text with no `/` has no segment: the whole of it is the innermost.
  if #segments == 0 then segments[1] = pointer end
  local kept = Array.at(segments, #segments)
  if #kept >= 200 then
    kept = kept:sub(1, 41)
    while utf8.len(kept) == nil or kept:sub(-1) == "~" do kept = kept:sub(1, -2) end
    return "pointer ending " .. Json.quote(kept .. "...")
  end
  for i = #segments - 1, 1, -1 do
    local segment = Array.at(segments, i)
    if #kept + #segment >= 200 then break end
    kept = segment .. kept
  end
  return "pointer ending " .. Json.quote(kept)
end

--- `v` as a table, or nil when it is none.
local function table_of(v: any): {any: any}?
  if v is {any: any} then return v end
  return nil
end

--- The JSON Pointer for steps that all count from 1, as a match's do.
local function pointer_of(steps: Json.Steps): string
  local parts: mut {string} = {}
  for _, step in ipairs(steps) do
    if step is string then
      parts[#parts + 1] = "/" .. Json.pointer_token(step)
    else
      parts[#parts + 1] = "/" .. tostring(step - 1)
    end
  end
  return table.concat(parts)
end

--- The checks [`Json.to_value`] makes, which call themselves.
local record Check
end

--- One check of a value ([`Json.to_value`]), kept as it walks down.
local record Checking
  --- The steps to the value being checked, by depth: the value at `depth` is reached by those below `depth`. Deeper
  --- ones are left from values checked before.
  path: mut {integer: string | integer}
  --- The tables being checked, by address, so one that holds itself is found.
  active: mut {string: boolean}
  --- The copy of each table checked, and how many levels of tables it holds, itself one.
  done: mut {string: Json.Value}
  heights: mut {string: integer}
  --- The levels of the table checked last.
  mut height: integer
end

local function new_checking(): Checking
  return { path = {}, active = {}, done = {}, heights = {}, height = 0 }
end

--- The value at `depth` for a message, which is all that needs its JSON Pointer.
local function place(walk: Checking, depth: integer): string
  local steps: mut {string | integer} = {}
  for i = 1, depth - 1 do
    steps[i] = walk.path[i]!
  end
  return at_pointer(pointer_of(steps))
end

--- The elements of the array `v`, whose members are `m`, checked.
function Check.items(v: any, m: Json.Members, walk: Checking, depth: integer): ({Json.Value}) | (nil, Failure)
  local t = table_of(v)
  if t == nil then return refuse("the value at " .. place(walk, depth) .. " is not a table") end
  local items: mut {Json.Value} = {}
  local below = 0
  for i = 1, m.extent do
    walk.path[depth] = i
    local item, why = Check.value(t[i], walk, depth + 1)
    if item == nil then return nil, why end
    items[i] = item
    if type(item) == "table" then below = math.max(below, walk.height) end
  end
  walk.height = below + 1
  return Json.array(items)
end

--- The object `v`, whose members are `m`, checked.
function Check.members(v: any, m: Json.Members, walk: Checking, depth: integer): ({string: Json.Value}) | (nil, Failure)
  local t = table_of(v)
  if t == nil then return refuse("the value at " .. place(walk, depth) .. " is not a table") end
  local members: mut {string: Json.Value} = {}
  local below = 0
  for _, key in ipairs(m.keys) do
    if key is string then
      if utf8.len(key) == nil then
        return refuse("a name at " .. place(walk, depth) .. " is not UTF-8")
      end
      walk.path[depth] = key
      local member, why = Check.value(t[key], walk, depth + 1)
      if member == nil then return nil, why end
      members[key] = member
      if type(member) == "table" then below = math.max(below, walk.height) end
    end
  end
  walk.height = below + 1
  return members
end

--- Returns why JSON cannot encode table `t` (with members `m`) as an array or object, or "" when it can. Also refuses
--- nesting past the limit.
local function table_why(m: Json.Members, walk: Checking, depth: integer): string
  if depth > Json.depth_limit then
    return ("nesting at %s is deeper than %d"):format(place(walk, depth), Json.depth_limit)
  end
  if m.layout == "mixed" then
    return "the table at " .. place(walk, depth) .. " has keys that are neither all names nor all positions from 1"
  end
  if m.layout == "hole" or (m.layout == "array" and #m.keys > 0) then
    return "the array at " .. place(walk, depth) .. " has a hole; fill it with Json.null (decode with null_value = Json.null keeps a null)"
  end
  return ""
end

--- Returns `v` as a [`Json.Value`] with its parts checked, or nil and a [`Failure`] naming the first invalid part by
--- its JSON Pointer.
function Check.value(v: any, walk: Checking, depth: integer): (Json.Value) | (nil, Failure)
  if v is string then
    if utf8.len(v) == nil then
      return refuse("the string at " .. place(walk, depth) .. " is not UTF-8")
    end
    return v
  end
  if v is number then
    if v ~= v or v == math.huge or v == -math.huge then
      return refuse("the number at " .. place(walk, depth) .. " is NaN or an infinity")
    end
    return v
  end
  if v is boolean then return v end
  if rawequal(v, raw.null) then return Json.null end
  local big = raw.as_number(v)
  if big ~= nil then return big end
  local t = table_of(v)
  if t == nil then
    if v == nil then return refuse("no value at " .. place(walk, depth)) end
    return refuse(("the value at %s is a %s, which JSON cannot represent"):format(place(walk, depth), type(v)))
  end
  -- A table is told apart by its address: a map cannot be keyed by a table.
  local id = ("%p"):format(t)
  local converted = walk.done[id]
  if converted ~= nil then
    -- A copy already made stands wherever the tables below it still nest within the limit from here.
    local height = walk.heights[id] or 1
    walk.height = height
    if depth + height - 1 > Json.depth_limit then
      return refuse(("nesting at %s is deeper than %d"):format(place(walk, depth), Json.depth_limit))
    end
    return converted
  end
  if walk.active[id] == true then
    return refuse("the table at " .. place(walk, depth) .. " contains itself")
  end
  local m = Json.members(t, GAPS)
  local why = table_why(m, walk, depth)
  if why ~= "" then return refuse(why) end
  walk.active[id] = true
  local result: Json.Value
  if m.layout == "array" then
    local items, trouble = Check.items(v, m, walk, depth)
    if items == nil then return nil, trouble end
    result = items
  else
    local members, trouble = Check.members(v, m, walk, depth)
    if members == nil then return nil, trouble end
    result = members
  end
  walk.active[id] = nil
  walk.done[id], walk.heights[id] = result, walk.height
  return result
end

--- Returns `value` (decoded or otherwise) as a [`Json.Value`], letting you read what [`Json.decode`] returned as
--- typed data without a cast. It copies `value` and checks every part so the result is valid for [`Json.encode`]:
--- strings must be UTF-8, numbers must be finite, and tables must be arrays or objects by [`Json.layout`]. Every
--- array (including a Teal array literal) is marked so [`Json.is_array`] returns true for it; an empty table is an
--- object unless [`is_array`] marks it. Because the result is a copy, changing it never changes `value`.
---
--- Returns nil and a [`Failure`] naming the first invalid part by its JSON Pointer if `value` contains:
---
--- - nil (including a decoded `null`, unless `null_value` kept it)
--- - a function, or userdata other than [`Json.null`]
--- - a table with mixed keys or a hole
--- - a string that is not UTF-8
--- - nesting past [`Json.depth_limit`]
---
--- A table that contains itself at any depth is refused, naming where the cycle returns. A table reached by multiple
--- paths is copied once and shared, so 40 levels each referencing the next twice take 40 steps rather than 2^40. Each
--- path to a shared table is still checked against [`Json.depth_limit`] using that table's height, so reaching it
--- deeper past the limit fails at that place.
---
--- A `null` that `decode` dropped from the end of an array is already gone from `value` and is not detected here; one
--- inside an array is a hole and is refused. The result may nest up to [`Json.depth_limit`], which is deeper than
--- [`Json.encode`] writes by default; pass `max_depth` to encode deeper values.
---
---     local decoded = Json.decode('{"tools": ["a", "b"]}')!
---     local value = Json.to_value(decoded)!
function Json.to_value(value: any): (Json.Value) | (nil, Failure)
  return Check.value(value, new_checking(), 1)
end

--- Returns `v` as an object if it is one, or nil if it is missing, a scalar, [`Json.null`] or an array. It checks `v`
--- alone and not its members, because a [`Json.Value`]'s members are already values. Walking a value narrows each
--- level at no cost. Use [`Json.to_object`] for a value of any type. A table with no keys is an object unless
--- [`Json.is_array`] marks it.
function Json.object_of(v?: Json.Value): {string: Json.Value}?
  local t = table_of(v)
  if t == nil or raw.is_array(t) or Json.layout(t) ~= "object" then return nil end
  return members_of(v)
end

--- Returns `v` as an array if it is one, or nil otherwise, like [`Json.object_of`] does for an object.
function Json.array_of(v?: Json.Value): {Json.Value}?
  local t = table_of(v)
  if t == nil then return nil end
  if not raw.is_array(t) and Json.layout(t) ~= "array" then return nil end
  return items_of(v)
end

--- Returns `v` as a string if it is one, or nil otherwise, like [`Json.object_of`] does for an object:
--- `local name = Json.string_of(row["name"]) or ""`.
function Json.string_of(v?: Json.Value): string?
  if v is string then return v end
  return nil
end

--- Returns the strings in the array `v`, in order, without its other items and the gaps that a decoded `null` leaves.
--- Returns an empty list if `v` is not an array.
---
---     local transports = Json.strings_of(response["transports"])
function Json.strings_of(v?: Json.Value): {string}
  local out: mut {string} = {}
  local items = Json.array_of(v)
  if items == nil then return out end
  -- Only an array with a gap lists its keys.
  local at = Json.members(items, GAPS).keys
  for i = 1, if #at > 0 then #at else #items end do
    local item = items[Json.integer_of(at[i]) or i]
    if item is string then out[#out + 1] = item end
  end
  return out
end

--- Returns the number `v` holds (an integer, a float, or a [`Json.Number`] as its nearest double). Returns nil for
--- any other kind, including the string `"1"`.
function Json.number_of(v?: Json.Value): number?
  if v is number then return v end
  local big = raw.as_number(v)
  if big == nil then return nil end
  return tonumber(tostring(big))
end

--- Returns the whole number `v` holds as an integer, even if the text wrote `3.0`. Returns nil for a fraction or a
--- non-number.
function Json.integer_of(v?: Json.Value): integer?
  local n = Json.number_of(v)
  if n == nil then return nil end
  return math.tointeger(n)
end

--- Returns `true` or `false` if `v` is a JSON boolean, or nil for anything else, including [`Json.null`]. This keeps
--- a `false` that `v or default` would drop.
function Json.boolean_of(v?: Json.Value): boolean?
  if v is boolean then return v end
  return nil
end

--- Returns `value` as an object (a map of [`Json.Value`]), like [`Json.to_value`] for a value that must be an object.
--- Returns nil and a [`Failure`] if `value` is not an object (an array, a scalar or nil), or if any part of it is not
--- a JSON value as [`to_value`] requires.
function Json.to_object(value: any): ({string: Json.Value}) | (nil, Failure)
  local t = table_of(value)
  if t == nil then return refuse("expected a JSON object, got " .. kind(value)) end
  local m = Json.members(t, GAPS)
  local walk = new_checking()
  local why = table_why(m, walk, 1)
  if why ~= "" then return refuse(why) end
  if m.layout ~= "object" then return refuse("expected a JSON object, got " .. kind(value)) end
  walk.active[("%p"):format(t)] = true
  return Check.members(value, m, walk, 1)
end

--- Returns `value` as an array (a list of [`Json.Value`]), like [`Json.to_value`] for a value that must be an array.
--- Returns nil and a [`Failure`] if `value` is not an array (an object, a scalar or nil), or if any part of it is not
--- a JSON value as [`to_value`] requires. A table with no keys is an array only if [`Json.is_array`] marks it, as
--- `decode` does for `[]`.
function Json.to_array(value: any): ({Json.Value}) | (nil, Failure)
  local t = table_of(value)
  if t == nil then return refuse("expected a JSON array, got " .. kind(value)) end
  local m = Json.members(t, GAPS)
  local walk = new_checking()
  local why = table_why(m, walk, 1)
  if why ~= "" then return refuse(why) end
  if m.layout ~= "array" then return refuse("expected a JSON array, got " .. kind(value)) end
  walk.active[("%p"):format(t)] = true
  return Check.items(value, m, walk, 1)
end

--- Returns the highest position of the array described by `m`, including holes.
local function last_of(m: Json.Members): integer
  local last = m.keys[#m.keys]
  if m.layout == "hole" and last is integer then return last end
  return m.extent
end

--- Returns the highest position of the array `t`, as [`last_of`] does for its members.
local function last_position(t: {any: any}): integer
  return last_of(Json.members(t, GAPS))
end

--- Returns the container kind of `t` as `encode` treats it: "array" if marked or keyed from 1 (with or without gaps),
--- "object", or "mixed" if it is neither.
local function container(t: {any: any}): string
  local layout = Json.layout(t)
  if layout == "hole" then return "array" end
  return layout
end

--- Returns `steps` as a JSON Pointer (RFC 6901), such as `/users/2/name`, with positions counted from 0. Returns nil
--- and a [`Failure`] for a step a pointer cannot express (a negative index from the end) or an invalid step (0 or a
--- name that is not UTF-8).
---
---     assert(Json.pointer({ "users", 3, "a/b" }) == "/users/2/a~1b")
function Json.pointer(steps: Json.Steps): (string) | (nil, Failure)
  local parts: mut {string} = {}
  for i, step in ipairs(steps) do
    local bad = bad_step(i, step)
    if bad ~= nil then return refuse(bad) end
    if step is string then
      parts[#parts + 1] = "/" .. Json.pointer_token(step)
    elseif step >= 1 then
      parts[#parts + 1] = "/" .. tostring(step - 1)
    else
      return refuse(("step %d is %d, from the end, which a JSON Pointer cannot represent"):format(i, step))
    end
  end
  return table.concat(parts)
end

--- Returns the JSON kind of `v` for [`Json.diff`]: "array" (including arrays with holes as [`Json.layout`] classifies
--- them), "object", "string", "number", "boolean" or "null". For a table, also returns its [`Json.members`] so a walk
--- classifies each table once. Raises on a table with mixed keys or a non-JSON value.
local function diff_shape(v: any): string, Json.Members?
  if v is string then return "string", nil end
  if v is number then return "number", nil end
  if v is boolean then return "boolean", nil end
  if rawequal(v, raw.null) then return "null", nil end
  if raw.as_number(v) ~= nil then return "number", nil end
  local t = table_of(v)
  if t == nil then error("json: diff: a " .. type(v) .. " is not a JSON value", 0) end
  local m = Json.members(t, GAPS)
  if m.layout == "mixed" then
    error("json: diff: a table with mixed keys is not a JSON value", 0)
  end
  return if m.layout == "object" then "object" else "array" end, m
end

--- Raises if `level` exceeds [`Json.depth_limit`] (counting tables from the root through the current table, as
--- `decode` and [`to_value`] do), which also catches a table that contains itself.
local function diff_level(level: integer, steps: {string | integer})
  if level > Json.depth_limit then
    error(("json: diff: nesting at %s is deeper than %d, or a table contains itself"):format(
      at_pointer(pointer_of(steps)), Json.depth_limit), 0)
  end
end

--- Copies `v` from a value walked by [`Json.diff`] into a [`Json.Value`] for a [`Json.Difference`], or returns nil
--- for nil. Unlike [`Json.to_value`], this keeps NaN and infinities and does not check strings.
local function diff_value(v: any, steps: mut {string | integer}, level: integer): Json.Value?
  if v == nil then return nil end
  if v is string then return v end
  if v is number then return v end
  if v is boolean then return v end
  if rawequal(v, raw.null) then return Json.null end
  local big = raw.as_number(v)
  if big ~= nil then return big end
  local t = table_of(v)
  local shape, m = diff_shape(v)
  if t == nil or m == nil then return nil end
  if shape == "array" then
    diff_level(level + 1, steps)
    local items: mut {Json.Value} = {}
    for i = 1, last_of(m) do
      steps[#steps + 1] = i
      local item = diff_value(t[i], steps, level + 1)
      steps[#steps] = nil
      items[#items + 1] = if item == nil then Json.null else item end
    end
    return Json.array(items)
  end
  local members: mut {string: Json.Value} = {}
  diff_level(level + 1, steps)
  for _, key in ipairs(m.keys) do
    if key is string then
      steps[#steps + 1] = key
      local member = diff_value(t[key], steps, level + 1)
      steps[#steps] = nil
      if member ~= nil then members[key] = member end
    end
  end
  return members
end

--- Appends to `out` the difference of `want` and `got` at `steps`.
local function differ(want: any, got: any, steps: mut {string | integer}, level: integer, out: mut {Json.Difference})
  local wanted, found = diff_value(want, steps, level), diff_value(got, steps, level)
  local path = pointer_of(steps)
  out[#out + 1] = { path = path, want = wanted, got = found }
end

--- Appends to `out` each place where `want` and `got` differ, in the order [`Json.diff`] documents. Either value may
--- be nil to mean absent. `steps` tracks the 1-based path from the root. A JSON Pointer is built from `steps` only on
--- a difference or failure.
local function diff_walk(want: any, got: any, steps: mut {string | integer}, level: integer, out: mut {Json.Difference})
  if want == nil and got == nil then return end
  local want_kind, mine: string, Json.Members? = "", nil
  if want ~= nil then want_kind, mine = diff_shape(want) end
  local got_kind, theirs: string, Json.Members? = "", nil
  if got ~= nil then got_kind, theirs = diff_shape(got) end
  if want_kind ~= got_kind then
    differ(want, got, steps, level, out)
    return
  end
  -- The core checks whole tables at once, so the walk only descends into subtrees that differ.
  if (want_kind == "array" or want_kind == "object") and raw.same(want, got, level) == true then
    return
  end
  if want_kind == "array" then
    local a, b = table_of(want), table_of(got)
    if a == nil or b == nil or mine == nil or theirs == nil then return end
    diff_level(level + 1, steps)
    local last = math.max(last_of(mine), last_of(theirs))
    for i = 1, last do
      steps[#steps + 1] = i
      diff_walk(a[i], b[i], steps, level + 1, out)
      steps[#steps] = nil
    end
    return
  end
  if want_kind == "object" then
    local a, b = table_of(want), table_of(got)
    if a == nil or b == nil or mine == nil or theirs == nil then return end
    diff_level(level + 1, steps)
    -- Both lists of names are sorted, so one pass merges them in order.
    local wanted, found = mine.keys, theirs.keys
    local i, j = 1, 1
    local last: string? = nil
    while i <= #wanted or j <= #found do
      local x, y = wanted[i], found[j]
      local name: string
      if x is string and (not (y is string) or x <= y) then
        name = x
        i = i + 1
        if y is string and x == y then j = j + 1 end
      elseif y is string then
        name = y
        j = j + 1
      else
        break
      end
      -- A table that lists its keys by `__pairs` may list one twice.
      if name ~= last then
        last = name
        steps[#steps + 1] = name
        diff_walk(a[name], b[name], steps, level + 1, out)
        steps[#steps] = nil
      end
    end
    return
  end
  if raw.same(want, got) ~= true then differ(want, got, steps, level, out) end
end

--- Returns a list of [`Json.Difference`] where `got` differs from `want`. Walks arrays by position and objects by
--- member name in byte order, returning an empty list when they are equal. If one value has a member or element the
--- other lacks, that side's `want` or `got` is nil. Values of different kinds (such as an object and an array, or a
--- string and a number) produce one difference at that path without walking into them. Object member order does not
--- matter.
---
--- Numbers compare as [`Json.compare_numbers`] orders them: `1`, `1.0` and `1e0` are equal. Two integers or
--- [`Json.Number`]s are equal only when they match to the last digit, even past 2^53 where [`Json.canonical`] reads
--- both as one double. NaN equals NaN and each infinity equals itself, so a value never differs from itself. Tables
--- are classified as objects or arrays by [`Json.layout`], so an empty table is an object unless [`Json.array`] marks
--- it.
---
--- A [`Json.Value`] is valid JSON, so the walk does not fail on it. Raises on a non-JSON value: a table with mixed
--- keys, nesting past [`Json.depth_limit`] (as `decode` counts it), or a table that contains itself. To diff a
--- decoded value, check it with [`Json.to_value`] first.
---
---     local want: Json.Value = { name = "cosmic", tags = Json.array({ "lua" }), n = 1 }
---     local got: Json.Value = { name = "cosmic", tags = Json.array({ "lua", "teal" }), n = 1.0 }
---     local differences = Json.diff(want, got)
---     assert(#differences == 1 and differences[1].path == "/tags/1" and differences[1].got == "teal")
function Json.diff(want: Json.Value, got: Json.Value): {Json.Difference}
  local out: mut {Json.Difference} = {}
  diff_walk(want, got, {}, 0, out)
  return out
end

--- Returns the JSON Pointer reached by the first `count` entries of `steps` in `value`, for a message. [`Json.get`]
--- walks to it again only after failing.
local function reached_by(value: any, steps: Json.Steps, count: integer): string
  local at = value
  local places: mut {string | integer} = {}
  for i = 1, count do
    local step = Array.at(steps, i)
    local t = assert(table_of(at))
    if step is integer and step < 0 then step = last_position(t) + 1 + step end
    places[i] = step
    at = t[step]
  end
  return at_pointer(pointer_of(places))
end

--- Returns the value that `steps` reach in `value`, with negative positions counting from the end. Returns nil and a
--- [`Failure`] naming the first failing step by its JSON Pointer: a missing member or element, a step into a value
--- that is not an array or object, a name into an array, or a position into an object. A member whose value is nil (a
--- JSON `null` decoded without `null_value`) counts as missing. Refuses a reached value that is not a [`Json.Value`],
--- such as a function or a table with mixed keys.
function Json.get(value: any, steps: Json.Steps): (Json.Value) | (nil, Failure)
  local at = value
  for i, step in ipairs(steps) do
    local bad = bad_step(i, step)
    if bad ~= nil then return refuse(bad) end
    local t = table_of(at)
    if t == nil then
      return refuse(("the value at %s is %s, not an array or object"):format(reached_by(value, steps, i - 1), kind(at)))
    end
    local shape = container(t)
    if step is string then
      if shape ~= "object" then
        return refuse(("the value at %s is %s, not an object"):format(reached_by(value, steps, i - 1),
          if shape == "array" then "an array" else "a table with mixed keys" end))
      end
      at = t[step]
    else
      if shape ~= "array" then
        return refuse(("the value at %s is %s, not an array"):format(reached_by(value, steps, i - 1),
          if shape == "object" then "an object" else "a table with mixed keys" end))
      end
      local position = step
      if position < 0 then position = last_position(t) + 1 + position end
      if position < 1 then
        return refuse(("no element %s from the end at %s"):format(tostring(step):sub(2), reached_by(value, steps, i - 1)))
      end
      at = t[position]
    end
    if at == nil then return refuse("no value at " .. reached_by(value, steps, i)) end
  end
  local found = value_of(at)
  if found == nil and at ~= nil then
    return refuse(("the value at %s is not a JSON value"):format(reached_by(value, steps, #steps)))
  end
  if found == nil then return Json.null end
  return found
end

--- The control characters a normalized path writes by a short escape.
local SHORT_ESCAPES <const>: {string: string} = {
  ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

--- Returns `name` in single quotes for a normalized path (RFC 9535, 2.7), escaping `'`, `\` and control characters as
--- JSON does (using short escapes where available).
local function normal_name(name: string): string
  return "'" .. name:gsub("[%c'\\]", function(c: string): string
    if c == "'" or c == "\\" then return "\\" .. c end
    local short = SHORT_ESCAPES[c]
    if short ~= nil then return short end
    local byte = String.byte_at(c, 1)
    if byte == 127 then return c end
    return ("\\u%04x"):format(byte)
  end) .. "'"
end

--- Returns `steps` as a JSONPath query (RFC 9535), formatted as a normalized path like `$['users'][2]['name']`, with
--- positions counted from 0 and member names in single quotes. A step counted from the end is written as `[-1]`,
--- which a query reads as the same element but is not a normalized path. Returns nil and a [`Failure`] for an invalid
--- step: 0 or a name that is not UTF-8.
---
---     assert(Json.path({ "users", 3, "it's" }) == "$['users'][2]['it\\'s']")
function Json.path(steps: Json.Steps): (string) | (nil, Failure)
  local parts: mut {string} = { "$" }
  for i, step in ipairs(steps) do
    local bad = bad_step(i, step)
    if bad ~= nil then return refuse(bad) end
    if step is string then
      parts[#parts + 1] = "[" .. normal_name(step) .. "]"
    elseif step >= 1 then
      parts[#parts + 1] = "[" .. tostring(step - 1) .. "]"
    else
      parts[#parts + 1] = "[" .. tostring(step) .. "]"
    end
  end
  return table.concat(parts)
end

--- Returns a failure for a JSONPath query error at byte `at`.
local function query_error(at: integer, why: string): nil, Failure
  return refuse(("JSONPath byte %d: %s"):format(at, why))
end

--- What a piece of a JSONPath query reads as, and the byte after it.
local record Piece
  name: string
  after: integer
end

--- A bracketed selection read as a segment, and the byte after it.
local record Bracket
  segment: Json.Segment
  after: integer
end

--- Single-character escapes allowed in a JSONPath string, other than `\u` and the enclosing quote.
local STRING_ESCAPES <const>: {string: string} = {
  b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", ["/"] = "/", ["\\"] = "\\",
}

--- The largest index RFC 9535 reads: I-JSON's integers, 2^53 - 1.
local MAX_INDEX <const> = (1 << 53) - 1

--- Returns whether byte `b` may start an unquoted member name.
local function name_first(b: integer?): boolean
  return b ~= nil and ((b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 or b >= 128)
end

--- Reads the string literal at byte `at` of `text`, delimited by the quote byte there. Returns the parsed piece, or
--- nil and a [`Failure`].
local function query_string(text: string, at: integer): (Piece) | (nil, Failure)
  local quote = text:sub(at, at)
  local out: mut {string} = {}
  local i = at + 1
  while true do
    local b = text:byte(i)
    if b == nil then return query_error(at, "the query ends inside a string") end
    local c = text:sub(i, i)
    if c == quote then return { name = table.concat(out), after = i + 1 } end
    if b < 32 then
      return query_error(i, "a control character in a string, which must be escaped")
    elseif c == "\\" then
      local e = text:sub(i + 1, i + 1)
      local simple = STRING_ESCAPES[e]
      if simple ~= nil then
        out[#out + 1] = simple
        i = i + 2
      elseif e == quote then
        out[#out + 1] = quote
        i = i + 2
      elseif e == "u" then
        local hex = text:sub(i + 2, i + 5)
        if not hex:match("^%x%x%x%x$") then
          return query_error(i, "`\\u` takes four hexadecimal digits")
        end
        local unit = integer_of(hex, 16)
        i = i + 6
        if unit >= 0xDC00 and unit <= 0xDFFF then
          return query_error(i - 6, "a low surrogate with no high one before it")
        end
        if unit >= 0xD800 and unit <= 0xDBFF then
          local low = text:match("^\\u(%x%x%x%x)", i)
          local low_unit = if low ~= nil then integer_of(low, 16) else 0 end
          if low_unit < 0xDC00 or low_unit > 0xDFFF then
            return query_error(i - 6, "a high surrogate with no low one after it")
          end
          unit = 0x10000 + ((unit - 0xD800) << 10) + (low_unit - 0xDC00)
          i = i + 6
        end
        out[#out + 1] = utf8.char(unit)
      else
        return query_error(i, "`\\" .. e .. "` is not a valid escape in a JSONPath string")
      end
    else
      out[#out + 1] = c
      i = i + 1
    end
  end
end

--- Returns the last byte of the run that `pattern` (anchored, ending in `+`) matches in `text` from byte `at`, or
--- `at - 1` if it does not match.
local function run_end(text: string, pattern: string, at: integer): integer
  local _, last = text:find(pattern, at)
  if last == nil then return at - 1 end
  return last
end

--- Passes blank space (RFC 9535's `S`) from byte `at`.
local function blank(text: string, at: integer): integer
  return run_end(text, "^[ \t\n\r]+", at) + 1
end

--- The selector of the bracketed selection at byte `at` (`[`), as a
--- piece's segment; or nil and a [`Failure`].
local function bracketed(text: string, at: integer, descendant: boolean): (Bracket) | (nil, Failure)
  local i = blank(text, at + 1)
  local c = text:sub(i, i)
  local seg: Json.Segment = { descendant = descendant }
  if c == "'" or c == '"' then
    local piece, why = query_string(text, i)
    if piece == nil then return nil, why end
    seg.kind, seg.name, i = "name", piece.name, piece.after
  elseif c == "*" then
    seg.kind, i = "wildcard", i + 1
  elseif c == "-" or c:match("^%d$") ~= nil then
    local digits = text:match("^%-?%d+", i)
    if digits == nil or not (digits:match("^0$") or digits:match("^%-?[1-9]%d*$")) then
      return query_error(i, "an index is 0, or has no leading zero and is not -0")
    end
    local index = if #digits <= 17 then math.tointeger(tonumber(digits)) else nil end
    if index == nil or index > MAX_INDEX or index < -MAX_INDEX then
      return query_error(i, "an index past 2^53 - 1")
    end
    seg.kind, seg.index, i = "index", index, i + #digits
  elseif c == ":" then
    return query_error(i, "slices (`start:end:step`) are not in the subset cosmic reads")
  elseif c == "?" then
    return query_error(i, "filters (`?`) are not in the subset cosmic reads")
  elseif c == "" then
    return query_error(i, "the query ends inside `[`")
  else
    return query_error(i, "a selector is a name in quotes, an index or `*`")
  end
  i = blank(text, i)
  c = text:sub(i, i)
  if c == ":" then
    return query_error(i, "slices (`start:end:step`) are not in the subset cosmic reads")
  end
  if c == "," then return query_error(i, "unions (`[a, b]`) are not in the subset cosmic reads") end
  if c ~= "]" then return query_error(i, "expected `]`") end
  return { segment = seg, after = i + 1 }
end

--- Returns the unquoted member name at byte `at` and the byte after it.
local function shorthand(text: string, at: integer): string, integer
  local i = at
  while true do
    local b = text:byte(i)
    if b == nil or not (name_first(b) or (b >= 48 and b <= 57)) then break end
    i = i + 1
  end
  return text:sub(at, i - 1), i
end

--- Reads the JSONPath query `text` (RFC 9535) in the subset cosmic supports. A query starts with the root `$`
--- followed by segments: a member name (`.name`, `['name']` or `["name"]`), an element index (`[2]`, or `[-1]` from
--- the end), or `*` (`.*` or `[*]`) for every member or element. Any segment may follow `..` to match at every depth
--- below.
---
--- Each segment follows the RFC grammar, including blank space and string escapes. Filters (`?`), slices (`1:3`),
--- unions (`[0, 1]`) and functions are refused with an error naming the unsupported construct. Returns nil and a
--- [`Failure`] naming the byte where parsing fails.
---
---     local q = assert(Json.query("$.users[*]['name']"))
---     assert(#q.segments == 3 and q.segments[2].kind == "wildcard")
function Json.query(text: string): (Json.Query) | (nil, Failure)
  local _, bad = utf8.len(text)
  if bad ~= nil then return query_error(bad, "a byte that is not UTF-8") end
  if text:sub(1, 1) ~= "$" then return query_error(1, "a query starts with `$`") end
  local segments: mut {Json.Segment} = {}
  local at = 2
  while at <= #text do
    local before = at
    at = blank(text, at)
    if at > #text then return query_error(before, "blank space after the last segment") end
    local descendant = text:sub(at, at + 1) == ".."
    local seg: Json.Segment
    local after: integer
    if descendant or text:sub(at, at) == "." then
      local i = at + (if descendant then 2 else 1 end)
      local c = text:sub(i, i)
      if c == "[" and descendant then
        local piece, why = bracketed(text, i, true)
        if piece == nil then return nil, why end
        seg, after = piece.segment, piece.after
      elseif c == "*" then
        seg, after = { descendant = descendant, kind = "wildcard" }, i + 1
      elseif name_first(text:byte(i)) then
        local name, next_at = shorthand(text, i)
        seg, after = { descendant = descendant, kind = "name", name = name }, next_at
      else
        return query_error(i, if descendant then "after `..` comes a name, `*` or `[`" else
          "after `.` comes a name or `*`" end)
      end
    elseif text:sub(at, at) == "[" then
      local piece, why = bracketed(text, at, false)
      if piece == nil then return nil, why end
      seg, after = piece.segment, piece.after
    else
      return query_error(at, "a segment starts with `.`, `..` or `[`")
    end
    segments[#segments + 1] = seg
    at = after
  end
  return { text = text, segments = segments }
end

--- Returns the steps from the singular JSONPath query `text` (`$` with names and indices only, as [`Json.query`]
--- reads them). Each index is counted from 1, or from the end when negative. Returns nil and a [`Failure`] if `text`
--- is not a valid query or can select more than one value (`*`, `..`). Use [`Json.select`] for those.
---
---     local steps = assert(Json.from_path("$.users[0]['a key']"))
---     assert(steps[1] == "users" and steps[2] == 1 and steps[3] == "a key")
function Json.from_path(text: string): (Json.Steps) | (nil, Failure)
  local q, err = Json.query(text)
  if q == nil then return nil, err end
  local steps: mut {string | integer} = {}
  for i, seg in ipairs(q.segments) do
    local seg_kind = seg.kind
    if seg.descendant or seg_kind == "wildcard" then
      return refuse(("JSONPath %s selects many values (segment %d): read it with Json.query"):
          format(Json.quote(text), i))
    end
    local step: string | integer
    local seg_name = seg.name
    if seg_kind == "name" and seg_name ~= nil then
      step = seg_name
    else
      local index = assert(seg.index)
      step = if index >= 0 then index + 1 else index end
    end
    steps[i] = step
  end
  return steps
end

--- Returns the steps to the children of `t` in order: array elements by position, or object members by name in byte
--- order. Returns nil for a table with mixed keys.
local function steps_under(t: {any: any}): {string | integer}?
  local m = Json.members(t, GAPS)
  if m.layout == "mixed" then return nil end
  if m.layout == "object" or #m.keys > 0 then return m.keys end
  local out: mut {string | integer} = {}
  for i = 1, m.extent do
    if t[i] ~= nil then out[#out + 1] = i end
  end
  return out
end

--- Returns a new list containing `steps` followed by `step`.
local function extended(steps: Json.Steps, step: string | integer): Json.Steps
  local out: mut {string | integer} = table.move(steps, 1, #steps, 1, {})
  out[#out + 1] = step
  return out
end

--- Returns a failure reporting a table with mixed keys at `steps`.
local function mixed_at(steps: Json.Steps): nil, Failure
  return refuse("the value at " .. at_pointer(pointer_of(steps)) .. " is a table with mixed keys")
end

--- Appends to `out` what `seg`'s selector selects in `node`.
local function apply(seg: Json.Segment, node: Json.Match, out: mut {Json.Match}): (true) | (nil, Failure)
  local t = table_of(node.value)
  if t == nil then return true end
  local shape = container(t)
  if shape == "mixed" then return mixed_at(node.steps) end
  local seg_kind = seg.kind
  if seg_kind == "name" then
    local name = seg.name
    if shape == "object" and name ~= nil and t[name] ~= nil then
      table.insert(out, { steps = extended(node.steps, name), value = t[name] })
    end
  elseif seg_kind == "index" then
    if shape == "array" then
      local index = assert(seg.index)
      local position = index + 1
      if index < 0 then position = last_position(t) + 1 + index end
      if position >= 1 and t[position] ~= nil then
        table.insert(out, { steps = extended(node.steps, position), value = t[position] })
      end
    end
  else
    local under = steps_under(t)
    if under == nil then return mixed_at(node.steps) end
    for _, step in ipairs(under) do
      table.insert(out, { steps = extended(node.steps, step), value = t[step] })
    end
  end
  return true
end

--- The minimum default value of `max_walked` when it is not given.
local LEAST_WALKED <const> = 100000

--- The values descendant segments may walk: how many in all, and how many
--- are left.
local record Walk
  most: integer
  mut left: integer
end

--- Applies `seg` to `node` and every value beneath it, visiting each node before its children and array elements in
--- order as RFC 9535 specifies. `depth` counts the levels walked up to `limit`, and `walk` counts the values.
local function descend(seg: Json.Segment, value: any, path: mut {string | integer}, out: mut {Json.Match}, depth: integer,
                       limit: integer, walk: Walk): (true) | (nil, Failure)
  if walk.left <= 0 then
    return refuse("the query's descendant segments after the first walk more than " ..
        String.counted(walk.most, "value") .. " (max_walked)")
  end
  walk.left = walk.left - 1
  local ok, why = apply(seg, { steps = path, value = value }, out)
  if ok == nil then return nil, why end
  local t = table_of(value)
  if t == nil then return true end
  if depth >= limit then
    return refuse("a value nests deeper than " .. String.counted(limit, "level") ..
        " at " .. at_pointer(pointer_of(path)) .. " (does it contain itself?)")
  end
  local under = steps_under(t)
  if under == nil then return mixed_at(path) end
  for _, step in ipairs(under) do
    path[#path + 1] = step
    local walked, trouble = descend(seg, t[step], path, out, depth + 1, limit, walk)
    if walked == nil then return nil, trouble end
    table.remove(path)
  end
  return true
end

--- Returns the values `query` selects in `value`, each with its steps, in RFC 9535 order. A missing member or element
--- selects nothing, and object members are visited in byte order of their names, as `encode` writes them. Returns nil
--- and a [`Failure`] if a table along the way has mixed keys, or if a descendant segment walks past `max_depth` or
--- `max_walked`.
---
---     local doc = Json.decode('{"a": {"id": 1}, "b": [{"id": 2}]}')!
---     local found = assert(Json.select(doc, assert(Json.query("$..id"))))
---     assert(#found == 2 and found[1].value == 1 and found[2].value == 2)
---     assert(Json.pointer(found[2].steps) == "/b/0/id")
function Json.select(value: any, query: Json.Query, opts?: Json.SelectOptions): ({Json.Match}) | (nil, Failure)
  local limit = (opts or {}).max_depth or Json.depth_limit
  if math.type(limit) ~= "integer" or limit < 1 or limit > Json.depth_limit then
    error(("json: max_depth must be an integer from 1 to %d"):format(Json.depth_limit), 2)
  end
  local most = (opts or {}).max_walked
  if most ~= nil and (math.type(most) ~= "integer" or most < 1) then
    error("json: max_walked must be an integer of 1 or more", 2)
  end
  -- The first walk is held by the value's own size, and those after it share one count.
  local first: Walk = { most = math.maxinteger, left = math.maxinteger }
  local walk = first
  local nodes: {Json.Match} = { { steps = {}, value = value } }
  for _, seg in ipairs(query.segments) do
    local out: mut {Json.Match} = {}
    for _, node in ipairs(nodes) do
      if seg.descendant then
        local ok, why = descend(seg, node.value, table.move(node.steps, 1, #node.steps, 1, {}), out, 0, limit, walk)
        if ok == nil then return nil, why end
      else
        local ok, why = apply(seg, node, out)
        if ok == nil then return nil, why end
      end
    end
    if seg.descendant and rawequal(walk, first) then
      local rest = most or math.max(LEAST_WALKED, 4 * (first.most - first.left))
      walk = { most = rest, left = rest }
    end
    nodes = out
  end
  return nodes
end

return Json
