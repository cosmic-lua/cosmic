--- JSON text to Lua values and back. `decode` returns a [`Json.Value`], the
--- closed union of what JSON can hold. Narrow it with `is`. To read it as a
--- record of your own, check it with [`cosmic.shape`]:
--- `Shape.record_of("Job"):into(value)` returns a `Job`, or the path of the
--- first field that does not fit. Do not cast fields with `as`, which
--- checks nothing (`cosmic docs cosmic.shape`).
---
--- Reading is RFC 8259 and nothing else: no comments, no trailing
--- commas, no NaN, and a string must be UTF-8 with no lone surrogate.
--- A failure names the line and column where the text stopped being
--- JSON. The reader is yyjson.
---
--- `decode(text, { json5 = true })` reads JSON5 instead, for text people
--- write, like configuration: comments, trailing commas, single-quoted
--- strings, unquoted keys, hexadecimal and `+`/`.5`/`5.` numbers, NaN and
--- Infinity. yyjson's JSON5 is a little wider than
--- the specification: it also takes escapes such as `\a` and `\e`,
--- unquoted keys with any character past U+007F, and `nan`, `inf` and
--- `infinity` in any case. Output is always RFC 8259, which every JSON5
--- reader reads.
---
--- `decode(text, { hash_comments = true })` also reads `#` line
--- comments, which neither JSON nor JSON5 has, in either. With `json5`,
--- it reads a text that YAML reads too, written in YAML's flow style, such
--- as a GitHub workflow. That text has:
---
--- - double-quoted strings
--- - keys quoted unless they are identifiers that YAML reads as their text
---   (YAML does not read `on`, `no` and `null` as their text)
--- - a space after each `:`, and a space before each `#`
---
---     local text = '{\n  # what GitHub shows\n  name: "ci",\n}'
---     local workflow = assert(Json.decode_object(text, { json5 = true, hash_comments = true }))
---     assert(workflow.name == "ci")
---
---     local value, why = Json.decode('{"name": "cosmic", "tags": ["lua"]}')
---     if value == nil then error(tostring(why)) end
---
--- Every fallible function returns its value alone on success, and `nil`
--- and a [`Failure`] on failure. The failure's text opens `json: `, and
--- names the line and column of a refusal at a place in the text. A
--- value read is never nil: a document that is just `null` decodes to
--- [`Json.null`].
---
--- A number decodes to an integer when it is written as one and fits
--- in 64 bits, and to a float otherwise, so `9007199254740993` survives
--- a round trip exactly and `1.0` stays a float. An encoded float is
--- the shortest text that reads back to the same float.
---
--- Lua tables cannot hold nil, so JSON `null` decodes to nil by
--- default: a null-valued key is absent, and a null in an array leaves
--- a hole. `decode(text, { null_value = Json.null })` puts [`Json.null`]
--- where the text says `null`, and [`Json.null`] encodes as `null`, so
--- the round trip is whole. An array with a hole is an error to encode,
--- never a silent truncation, unless it was marked [`Json.with_holes`],
--- which writes each hole as `null`.
---
--- A decoded array carries a mark ([`Json.is_array`]), so an empty `[]`
--- encodes back as `[]` and not `{}`; [`Json.array`] marks a table you
--- build. An unmarked table is an object when every key is a string, an
--- array when every key is an integer from 1 up, and an error when its
--- keys mix the two or are anything else ([`Json.layout`] says which).
---
--- Two functions write JSON, and the type of the value says which to call.
--- [`Json.encode`] takes a [`Json.Value`]: a string, a number, a boolean,
--- [`Json.null`], or an array or an object of those, so a literal written
--- in the call (`Json.encode({ name = "x", tags = { "a" } })`) or a map
--- of your own is checked, and a function, a record, a class or a nil is
--- refused where it is written. [`Json.encode_any`] takes `any`, for
--- what the checker cannot see into: a record or a class of your own.
--- It encodes by the same rules, and what is not JSON is the same
--- error, found when it runs and not before.
---
--- [`Json.decode`] and [`Json.get`] return a [`Json.Value`]. But a `null`
--- decodes to nothing unless `null_value = Json.null` is given, and nothing
--- in an array is a hole, which [`Json.encode`] refuses. To get a value that
--- it takes back, decode with `null_value = Json.null`.
---
--- To explore a document whose shape is not known, `Json.encode_any(v,
--- { layout = "fractured" })` dumps a value, and [`Json.decode_object`] and
--- [`Json.decode_array`] narrow the outermost value so a caller can `pairs`
--- or `ipairs` it without a cast. [`Json.quote`] spells a key in a message
--- of your own.
---
--- An object that holds a key twice is refused, naming the second
--- one: readers disagree about which of the two stands, so text that
--- means one thing to this reader can mean another to the next. A key
--- is compared as it reads, so `"a"` and `"\u0061"` are the same key.
--- `decode(text, { duplicate_keys = true })` reads such an object, and
--- the last of the key's members stands. Encoded objects list their keys
--- in byte order, so the same value always encodes to the same text.
---
--- A text too large to hold whole, or a stream of values, is read a
--- token at a time by [`Json.reader`], from a [`Stream.Reader`], and a
--- part of it can be decoded whole with the reader's `value`.
---
--- Text can be handled as text, without building a value:
--- [`Json.check`] says whether `decode` would read it, [`Json.format`]
--- writes it again compact or laid out (any [`Json.TextLayout`]), its members in their order and
--- its numbers as they were written, and [`Json.canonical`] writes the
--- one text RFC 8785 makes of it, for a digest or a signature that two
--- programs must agree on.
---
---     assert(Json.format('{ "b": 1.50, "a": [ ] }') == '{"b":1.50,"a":[]}')
---     assert(Json.canonical('{"b": 1.50, "a": []}') == '{"a":[],"b":1.5}')
---
--- A failure that is not in the text's syntax -- a key twice, nesting
--- past `max_depth` -- also names where it is in the value, by its JSON
--- Pointer, as every message of this module names a place: `json:
--- duplicate key at line 3, column 5 (pointer "/users/1/role")`, an
--- array's index counted from 0. A pointer too long for a message keeps
--- its innermost segments, named `pointer ending "..."`.
---
--- A place in a value has three spellings, each named for what it is.
--- [`Json.Steps`] are Lua's: `{"users", 2, "role"}`, a position counted
--- from 1 or, negative, from the end. A JSON Pointer (RFC 6901),
--- `/users/1/role`, and a JSONPath query (RFC 9535), `$.users[1].role`,
--- count from 0. [`Json.pointer`] and [`Json.path`] write steps as either;
--- [`Json.from_pointer`] and [`Json.from_path`] read them back;
--- [`Json.get`] follows steps, and [`Json.set`] and [`Json.remove`] return
--- a changed copy. [`Json.query`] reads a JSONPath query that can select
--- many values (`*`, `..`). It reads strictly, in a subset that leaves out
--- filters, slices and unions. [`Json.select`] runs the query.

-- The raw module behind this one lives under the reserved
-- `cosmic.internal.` namespace -- see cosmic/store.tl for why it is off
-- the public surface.
local type raw_json = require("cosmic.internal.json")

local raw = require("cosmic.internal.json")

local type Stream = require("cosmic.stream")
local Array = require("cosmic.array")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local String = require("cosmic.string")

local record Json
  --- How [`Json.encode`] and [`Json.format`] lay their text out.
  enum TextLayout
    --- On one line, with no space (the default).
    "compact"
    --- Over lines, one member or element to a line, indented by two
    --- spaces a level.
    "expanded"
    --- As FracturedJson lays it out (https://github.com/j-brooke/FracturedJson),
    --- for people to read, by its default rules but for a two-space
    --- indent:
    ---
    --- - A line holds at most `width` characters, indent included,
    ---   where the values allow: a longer value is still written whole.
    ---   A character is a UTF-8 code point, whatever a terminal draws
    ---   it as.
    --- - A value's complexity is how deep it nests: 0 for a scalar and
    ---   an empty array or object, else 1 more than its most complex
    ---   member.
    --- - A value of complexity 2 or less is written on one line when it
    ---   fits. Its brackets are padded inside when it nests:
    ---   `[1, 2]`, but `[ [1, 2], [3] ]`.
    --- - An array of complexity 2 or less, with 3 elements or more, is
    ---   written several elements to a line when 3 fit on one, lined
    ---   up in columns when that still fits.
    --- - An array or object whose members (its rows) are all arrays or
    ---   all objects (`null` among them too), each of complexity 2 or
    ---   less, is a table when its rows fit: one member to a line,
    ---   fields in aligned columns. An object row's fields go in the
    ---   order they first appear in the rows, and a field a row lacks
    ---   leaves its column blank. A table too wide drops its deepest
    ---   columns from the alignment first. Rows where one holds an array
    ---   or object and another a scalar in the same field are not a
    ---   table, nor are rows that hold a key twice.
    --- - A number column lines its numbers up by their decimal point.
    --- - Anything else is written as `expanded` writes it, an object's
    ---   values in one column when its longest key is at most 16
    ---   characters longer than its shortest.
    "fractured"
  end

  --- What `encode` may be told. Every field is optional.
  record EncodeOptions
    --- How to lay the text out (default `"compact"`).
    layout?: Json.TextLayout
    --- The most characters a line of `"fractured"` text holds, indent
    --- included, where its values allow (default 120). A value longer
    --- than that is still written whole. Raises when it is less than 1.
    width?: integer
    --- How many arrays and objects may nest, 1 to [`Json.depth_limit`]
    --- (1000; default [`Json.default_depth`], 64); a value outside that
    --- raises. A table that contains itself fails here.
    mut max_depth?: integer
    --- Write every character past U+007F as a `\uXXXX` escape, a pair
    --- of them above U+FFFF, so that the text is ASCII throughout and
    --- can travel in an HTTP header (default false). Decoding it gives
    --- the same value. A string that is not UTF-8 is refused as it is
    --- without this.
    mut ascii?: boolean
  end

  --- What [`Json.format`] may be told. Every field is optional, and those
  --- that say how to read the text mean what they mean to `decode`.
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

  --- What [`Json.canonical`] may be told: how to read the text, as
  --- `decode` reads it. Every field is optional. A key twice is always
  --- refused: RFC 8785 has no form for it.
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

  --- What `decode` may be told. Every field is optional.
  record DecodeOptions
    --- What to put where the text says `null`, so a Lua table can hold
    --- it. Only [`Json.null`], the stand-in that encodes back as `null`.
    mut null_value?: Json.Null
    --- How many arrays and objects may nest, 1 to [`Json.depth_limit`]
    --- (1000; default [`Json.default_depth`], 64); a value outside that
    --- raises.
    max_depth?: integer
    --- Read JSON5 rather than RFC 8259 JSON (default false). NaN and
    --- Infinity decode to the float they name.
    json5?: boolean
    --- Read a line comment that begins with `#`, as YAML and shells
    --- write one, besides whatever else the text is (default false). It
    --- ends where a `//` comment would.
    hash_comments?: boolean
    --- Decode an integer that does not fit in 64 bits, or a number
    --- past a double's range, as its digits in a string rather than
    --- the nearest float (default false): `18446744073709551615` stays
    --- exact as `"18446744073709551615"`. For large unsigned IDs. It
    --- encodes back as a string, not a number.
    big_numbers_as_strings?: boolean
    --- Read a lone surrogate escape -- `\ud83d` with no low half after
    --- it, or a low half alone -- as U+FFFD rather than failing
    --- (default false), for text a writer cut in the middle of a
    --- character, as Python's json module and Claude Code transcripts
    --- can hold. A pair still reads as the character it names. Keys
    --- that differ only in their lone surrogates become the same key,
    --- refused as any key twice is unless `duplicate_keys` is given.
    lone_surrogates?: boolean
    --- Read an object that holds a key twice, the last of its members
    --- standing, rather than refusing it (default false).
    mut duplicate_keys?: boolean
    --- Build only the values these paths reach, each a [`Json.Steps`]
    --- whose positions count from 1 (none from the end), and leave the
    --- rest of the document out: `{{"user", "name"}, {"id"}}` decodes a
    --- tweet as `{user = {name = ...}, id = ...}`. The text is still
    --- checked whole, so a text `decode` refuses is refused, but the
    --- values nothing selects cost no table and no string: much faster
    --- for a few fields of a large document. A path that reaches nothing
    --- is left out, and an array keeps each element it holds at its
    --- position (marked as one that may have holes). An empty path keeps
    --- the whole value; a text that is no array or object is the value whole.
    only?: {Json.Steps}
  end

  --- How a Lua table encodes: see [`Json.layout`].
  type TableLayout = raw.TableLayout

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

  --- What a token [`Json.reader`] reads is.
  enum TokenKind
    --- `{`, which opens an object.
    "object"
    --- `}`, which closes one.
    "end_object"
    --- `[`, which opens an array.
    "array"
    --- `]`, which closes one.
    "end_array"
    --- An object's key, its value the key's text.
    "key"
    --- A string, its value the string's text.
    "string"
    --- A number, its value an integer or a float as `decode` reads it.
    "number"
    --- `true` or `false`, its value the boolean.
    "boolean"
    --- `null`, its value nil.
    "null"
  end

  --- One token of a JSON text: see [`Json.reader`].
  record Token
    --- What the token is.
    kind: Json.TokenKind
    --- A key's or a string's text, a number, a boolean; nil for the
    --- rest.
    value?: string | number | boolean
  end

  --- What [`Json.reader`] may be told. Every field is optional, and each
  --- means what it means to `decode`.
  record ReaderOptions
    --- How many arrays and objects may be open at once, 1 to
    --- [`Json.depth_limit`] (default [`Json.default_depth`]); a value
    --- outside that raises.
    max_depth?: integer
    --- Read an object that holds a key twice rather than refusing it.
    duplicate_keys?: boolean
    --- Read a number past 64 bits or a double's range as its digits.
    big_numbers_as_strings?: boolean
    --- Read a lone surrogate escape as U+FFFD.
    lone_surrogates?: boolean
    --- Read JSON5, as `decode` does: comments, single-quoted strings,
    --- unquoted keys, trailing commas, hex and signed numbers, `Infinity`
    --- and `NaN`, and JSON5's whitespace, whose U+2028 and U+2029 end a
    --- line.
    json5?: boolean
    --- Read `#` line comments, as `decode` does, with or without `json5`.
    hash_comments?: boolean
    --- What `value` puts where a `null` stands inside an array or object
    --- it reads whole: nil (the default) or [`Json.null`]. A `null` that
    --- `value` reads alone is [`Json.null`] whatever this says.
    null_value?: Json.Null
  end

  --- A JSON Lines text read some lines at a time, from
  --- [`Json.line_reader`], so a large text is not held as values all at
  --- once.
  interface LineReader
    --- The values of the next lines, `most` of them at most, as
    --- [`Json.decode_lines`] reads them: a marked array, which holds
    --- fewer than `most` only at the end of the text. false once every
    --- line has been read. nil and a [`Failure`] naming the line when
    --- one is not JSON, and the same again on every later read. A
    --- `null` line leaves a hole unless `null_value` is given, so give
    --- it to count the values with `#`.
    read: function(LineReader, most: integer): ({Json.Value} | false) | (nil, Failure)
  end

  --- A reader of JSON text a token at a time, from [`Json.reader`]. A
  --- failure, the stream's or the text's, is returned again, the same
  --- [`Failure`], on every later call.
  interface Reader
    --- The next token; false when the stream has ended with every value
    --- whole; nil and a [`Failure`], whose message names the line and
    --- column, when the text is not JSON -- and its JSON Pointer, when the fault
    --- is in where the token stands rather than in its own text (a
    --- string's escape, a number's digits, which `decode` reads). A
    --- failure of the source is the source's own Failure, as it gave it.
    next: function(Reader): (Json.Token | false) | (nil, Failure)
    --- The kind of the next token, without reading it; false at the end;
    --- nil and a [`Failure`] as `next` fails. It goes by the
    --- token's first byte (and, under `json5`, an `n`'s second, `nan`
    --- being a number): `next` may still refuse the rest of it (`nope`
    --- peeks as "null").
    peek: function(Reader): (Json.TokenKind | false) | (nil, Failure)
    --- The next whole value -- a scalar, or an array or object with
    --- everything in it -- decoded as `decode` decodes one. The
    --- reader must be where a value goes: not at a key, a closing
    --- bracket or the end, which it refuses. A `null` is [`Json.null`], as
    --- `decode` gives it; inside an array or object it is nil unless
    --- `null_value` says otherwise.
    value: function(Reader): (Json.Value) | (nil, Failure)
    --- Where the reader is, as steps: the array or object it is in and
    --- the element or member it read last, each position counted from 1.
    --- [`Json.pointer`] and [`Json.path`] spell them.
    steps: function(Reader): Json.Steps
    --- How many bytes of the stream it has read past.
    offset: function(Reader): integer
  end

  --- The type of [`Json.null`], the one value of it.
  type Null = raw_json.Null

  --- What JSON can say, as a Lua value: a string, a number, a boolean, [`Json.null`], an array of these
  --- or an object of these, nested as deep as [`Json.depth_limit`] allows. [`Json.encode`] and `Web.json`
  --- take it, so `Json.encode({ name = "x", n = 1, tags = { "a", "b" } })` is checked as it is written.
  --- A record, a class or a nil is none of its arms: see [`Json.encode_any`]. What [`Json.decode`] returns is a [`Json.Value`].
  ---
  --- The fork reads this declaration, and every parameter that takes it, as `any`; the new checker reads `string | number | boolean |
  --- Json.Null | {Json.Value} | {string: Json.Value}`.
  type Value = string | number | boolean | Json.Null | {Json.Value} | {string: Json.Value}

  --- A path to one value inside another, as Lua steps: each a member's
  --- name (a string) or an array's position (an integer), counted from
  --- 1 as Lua counts, or from the end when negative, -1 the last, as
  --- `string.sub` counts. `{"users", 3, "name"}` is the third user's
  --- name: JSON Pointer's `/users/2/name` and JSONPath's
  --- `$['users'][2]['name']`, which count from 0.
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

  --- One segment of a JSONPath query: one selector, applied to the
  --- values the query has reached or, for a descendant segment (`..`),
  --- to them and to every value beneath them.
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

  --- What [`Json.select`] may be told. Every field is optional.
  record SelectOptions
    --- How deep a descendant segment (`..`) may walk, 1 to
    --- [`Json.depth_limit`] (the default); a value outside that raises. A
    --- table that contains itself fails here.
    max_depth?: integer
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

--- What a function returns for a failure of this module: nil and `why`
--- under the module's name.
local function refuse(why: string): nil, string
  return nil, "json: " .. why
end

--- `v` as a map of values, or nil when it is none.
local function members_of(v: any): {string: Json.Value}?
  if v is {string: Json.Value} then return v end -- checked: is_on_record
  return nil
end

--- `v` as a list of values, or nil when it is none.
local function items_of(v: any): {Json.Value}?
  if v is {Json.Value} then return v end -- checked: is_on_record
  return nil
end

--- `v`, which the core decoded or any other value, as a [`Json.Value`] when it is one of its arms (a table by its tag
--- alone, as [`Json.decode`] builds it), else nil: the one place the raw `any` of the core is told.
local function value_of(v: any): Json.Value?
  if v is string then return v end
  if v is number then return v end
  if v is boolean then return v end
  if rawequal(v, Json.null) then return Json.null end
  local object = members_of(v)
  if object == nil or Json.layout(object) == "mixed" then return nil end
  return object
end

--- Why step `i` of a path is none, or nil when it is one: a name that
--- is UTF-8, or an integer.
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

--- `paths` as the selection [`raw.decode`] takes for `only`, or nil when
--- a path is empty, which keeps the whole value. A path that ends where a
--- longer one passes keeps the whole value there.
local function selection(paths: {Json.Steps}): Selection?, string
  local root: Selection = { whole = false, names = {}, positions = {} }
  for i, steps in ipairs(paths) do
    if #steps == 0 then root.whole = true end
    local node = root
    for j, step in ipairs(steps) do
      local bad = bad_step(j, step)
      if bad == nil and step is integer and step < 0 then
        bad = ("step %d is %d, from the end, which only counts from 1"):format(j, step)
      end
      if bad ~= nil then return nil, ("only: path %d: %s"):format(i, bad) end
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
  if root.whole then return nil, "" end
  return root, ""
end

--- [`raw.decode`] of `text` under `opts`; `record`, when given, is the
--- JSON Lines line `text` is, which a failure names.
--- `chosen` is `opts.only` as [`selection`] built it, when the caller
--- built it once for many texts.
local function decode_with(text: string, opts: Json.DecodeOptions, record?: integer,
                           null_value?: Json.Null, chosen?: Selection): Json.Value?, string
  if null_value == nil then null_value = opts.null_value end
  local only = chosen
  if only == nil and opts.only ~= nil then
    local why: string
    only, why = selection(opts.only)
    if why ~= "" then return refuse(why) end
  end
  local value, err = raw.decode(text, null_value, opts.max_depth, opts.json5,
    opts.big_numbers_as_strings, opts.lone_surrogates, record, opts.hash_comments,
    opts.duplicate_keys, nil, nil, nil, nil, only)
  if err ~= "" then return refuse(err) end
  return value_of(value), ""
end

-- Json.decode, its failure in words.
local function decode_text(text: string, opts?: Json.DecodeOptions): Json.Value?, string
  if opts == nil then
    local value, err = raw.decode(text)
    if err ~= "" then return refuse(err) end
    return value_of(value), ""
  end
  return decode_with(text, opts)
end

--- Parses JSON text into the value it holds. nil and a [`Failure`],
--- whose text names the line and column, when the text is not one
--- JSON value, holds an object with a key twice, or nests past
--- `max_depth`. The value is a [`Json.Value`]: a `null` inside it is
--- nil unless `null_value` is given, and a text that is `null` alone is
--- [`Json.null`], so a value read is never nil. To read it as a record of your own, check it with
--- [`cosmic.shape`], whose `Shape.record_of("Job"):into(value)` returns
--- a `Job`, or nil and the path of the first field that does not fit,
--- where `value.cmd as {string}` checks nothing and a wrong field fails
--- later, far from the text. To check only the outermost value, narrow
--- it with `is`, or use [`decode_object`] or [`decode_array`].
function Json.decode(text: string, opts?: Json.DecodeOptions): (Json.Value) | (nil, Failure)
  local got, why = decode_text(text, opts)
  if got == nil and why == "" then return Json.null end
  if got == nil then return nil, Failure.new(why) end
  return got
end

--- What JSON calls a decoded value, for a wrong-shape message.
local function kind(v: any): string
  if v == nil or rawequal(v, raw.null) then
    return "null"
  end
  if type(v) == "table" then
    return if raw.is_array(v) then "array" else "object" end
  end
  return type(v)
end

-- Json.decode_object, its failure in words.
local function decode_object_text(text: string, opts?: Json.DecodeOptions): {string: Json.Value}?, string
  local value, err = decode_text(text, opts)
  if err ~= "" then
    return nil, err
  end
  local object = members_of(value)
  if object ~= nil and not raw.is_array(object) then
    return object, ""
  end
  return refuse("expected a JSON object, got " .. kind(value))
end

--- The object `text` holds, as a map. nil and a [`Failure`] when
--- the text is not JSON, or its outermost value is not an object.
function Json.decode_object(text: string, opts?: Json.DecodeOptions): ({string: Json.Value}) | (nil, Failure)
  local got, why = decode_object_text(text, opts)
  if got == nil then return nil, Failure.new(why) end
  return got
end

-- Json.decode_array, its failure in words.
local function decode_array_text(text: string, opts?: Json.DecodeOptions): {Json.Value}?, string
  local value, err = decode_text(text, opts)
  if err ~= "" then
    return nil, err
  end
  local list = items_of(value)
  if list ~= nil and raw.is_array(list) then
    return list, ""
  end
  return refuse("expected a JSON array, got " .. kind(value))
end

--- The array `text` holds, as a list. nil and a [`Failure`] when
--- the text is not JSON, or its outermost value is not an array.
function Json.decode_array(text: string, opts?: Json.DecodeOptions): ({Json.Value}) | (nil, Failure)
  local got, why = decode_array_text(text, opts)
  if got == nil then return nil, Failure.new(why) end
  return got
end

-- Json.encode_any, its failure in words.
local function encode_any_text(value: any, opts?: Json.EncodeOptions): string?, string
  local text: string?
  local err: string
  if opts == nil then
    text, err = raw.encode(value)
  else
    text, err = raw.encode(value, opts.layout, opts.max_depth, opts.ascii, opts.width)
  end
  if text == nil then return refuse(err) end
  return text, ""
end

--- Serializes `value` as [`Json.encode`] does, for a value of any type: a
--- record or a class of your own, a value you decoded, a nil (which
--- encodes as `null`). The type checker cannot see inside it, so what JSON
--- cannot say is found when this runs, as the same message, and not where
--- the value is written. Call [`Json.encode`] for a value the checker can
--- see.
function Json.encode_any(value: any, opts?: Json.EncodeOptions): (string) | (nil, Failure)
  local got, why = encode_any_text(value, opts)
  if got == nil then return nil, Failure.new(why) end
  return got
end

-- Json.encode, its failure in words.
local function encode_text(value: Json.Value, opts?: Json.EncodeOptions): string?, string
  return encode_any_text(value, opts)
end

--- Serializes `value` as JSON text. nil and a [`Failure`] when it
--- holds a function, userdata other than [`Json.null`], NaN or an infinity,
--- a string that is not UTF-8, a table whose keys are neither all strings
--- nor all integers from 1 up, an array with a hole, or nesting past
--- `max_depth`. The message says where, by its JSON Pointer: `json:
--- cannot encode a function at pointer "/users/2/name"`, an array's
--- index counted from 0.
---
--- `value` is a [`Json.Value`], so what is written in the call is checked
--- there: a literal like `{ name = "x", tags = { "a", "b" } }`, a string,
--- a number, a boolean, [`Json.null`], an array or a map of those. A
--- record or a class of your own, a value you decoded and a nil are not
--- one: encode those with [`Json.encode_any`].
function Json.encode(value: Json.Value, opts?: Json.EncodeOptions): (string) | (nil, Failure)
  local got, why = encode_text(value, opts)
  if got == nil then return nil, Failure.new(why) end
  return got
end

--- true when `decode(text, opts)` would read the text; else nil and
--- the [`Failure`] it would fail with. It builds no value, so it
--- costs a fraction of a decode. `null_value` changes nothing here.
function Json.check(text: string, opts?: Json.DecodeOptions): (true) | (nil, Failure)
  local o: Json.DecodeOptions = opts or {}
  if o.only ~= nil then
    local _, why = selection(o.only)
    if why ~= "" then return nil, Failure.new("json: " .. why) end
  end
  local ok, err = raw.check(text, o.max_depth, o.json5, o.lone_surrogates, o.hash_comments,
    o.duplicate_keys, o.big_numbers_as_strings)
  if not ok then return nil, Failure.new("json: " .. err) end
  return true
end

-- Json.format, its failure in words.
local function format_text(text: string, opts?: Json.FormatOptions): string?, string
  local o: Json.FormatOptions = opts or {}
  local out, err = raw.format(text, o.max_depth, o.json5, o.lone_surrogates, o.hash_comments,
    o.duplicate_keys, o.layout, false, o.width)
  if out == nil then return refuse(err) end
  return out, ""
end

--- The JSON value `text` holds, written again as RFC 8259 text:
--- with no space, or laid out as `layout` says, as `encode` lays a value
--- out.
--- What `decode` would refuse is refused, with its message. Nothing
--- else changes: members keep their order, strings their characters
--- (escaped only where JSON must escape them) and numbers their text,
--- `1.50` and thirty digits too -- but for JSON5's own forms, written as
--- RFC 8259 writes the same number: `+1` as `1`, `.5` as `0.5`, `5.` as
--- `5.0`, `0x1F` as `31`.
--- nil and a [`Failure`], naming where, for NaN or an infinity, which JSON
--- has no text for.
function Json.format(text: string, opts?: Json.FormatOptions): (string) | (nil, Failure)
  local got, why = format_text(text, opts)
  if got == nil then return nil, Failure.new(why) end
  return got
end

-- Json.canonical, its failure in words.
local function canonical_text(text: string, opts?: Json.CanonicalOptions): string?, string
  local o: Json.CanonicalOptions = opts or {}
  local out, err = raw.format(text, o.max_depth, o.json5, o.lone_surrogates, o.hash_comments,
    false, nil, true)
  if out == nil then return refuse(err) end
  return out, ""
end

--- The JSON value `text` holds in the canonical form of RFC 8785 (the
--- JSON Canonicalization Scheme): no space, members sorted by
--- their keys' UTF-16 code units, strings escaped only where JSON must,
--- and every number the double it reads as, written as ECMAScript
--- writes one -- so `1.0`, `1` and `1e0` are all `1`. Two texts of one
--- value give the same bytes, for a digest or a signature. An integer
--- past 2^53 becomes the double nearest it, as the scheme says: keep an
--- identifier that large in a string. nil and a [`Failure`] when `decode`
--- would refuse the text, it holds a key twice, or a number is NaN or
--- an infinity, or past a double's range.
---
---     local text = '{"b": [1.0, 2e2], "a": "\\u00e9"}'
---     assert(Json.canonical(text) == '{"a":"\u{e9}","b":[1,200]}')
function Json.canonical(text: string, opts?: Json.CanonicalOptions): (string) | (nil, Failure)
  local got, why = canonical_text(text, opts)
  if got == nil then return nil, Failure.new(why) end
  return got
end

-- The selection `opts.only` makes, or nil when it is none, and why it
-- is refused, or "".
local function lines_selection(opts: Json.DecodeOptions): Selection?, string
  if opts.only == nil then return nil, "" end
  return selection(opts.only)
end

-- Some lines' values, and the byte and line the next read starts at
-- (nil where the text is done).
local record Batch
  values: {Json.Value}
  at: integer?
  line: integer?
end

-- The values of `text` from byte `at`, which begins line `line`, `most`
-- of them at most; nil and why one line does not decode.
local function lines_from(text: string, opts: Json.DecodeOptions, chosen: Selection?, at: integer,
                          line: integer, most?: integer): Batch?, string
  -- One C call cuts the lines and decodes each, with no Lua call a line.
  -- The record's own number names a failure's line: the decoder would
  -- otherwise count a lone \r (or, in JSON5, U+2028 or U+2029) inside
  -- it as a line end, which no record boundary is.
  local values, err, next_at, next_line = raw.decode_lines(text, opts.null_value, opts.max_depth,
    opts.json5, opts.big_numbers_as_strings, opts.lone_surrogates, opts.hash_comments,
    opts.duplicate_keys, chosen, at, line, most)
  -- What [`decode_lines`] built is an array of what `decode` builds.
  local items = items_of(values)
  if items == nil then return refuse(err) end
  return { values = items, at = next_at, line = next_line }, ""
end

-- Json.decode_lines, its failure in words.
local function decode_lines_text(text: string, opts?: Json.DecodeOptions): {Json.Value}?, string
  local line_opts: Json.DecodeOptions = opts or {}
  local chosen, why = lines_selection(line_opts)
  if why ~= "" then return refuse(why) end
  local batch, err = lines_from(text, line_opts, chosen, 1, 1)
  if batch == nil then return nil, err end
  return batch.values, ""
end

--- The values of JSON Lines text (NDJSON): one JSON value to a line,
--- in a marked array. A blank line is skipped, and a line may
--- end in `\r\n`. nil and a [`Failure`] naming the line when one is not
--- JSON. `opts` applies to every line; a `null` line leaves a hole
--- unless `null_value` is given.
function Json.decode_lines(text: string, opts?: Json.DecodeOptions): ({Json.Value}) | (nil, Failure)
  local got, why = decode_lines_text(text, opts)
  if got == nil then return nil, Failure.new(why) end
  return got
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

  function read(self, most: integer): ({Json.Value} | false) | (nil, Failure)
    if most < 1 then error(("json: read(%d): read at least one value"):format(most), 2) end
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    local at = self.at
    if at == nil then return false end
    local batch, why = lines_from(self.text, self.opts, self.chosen, at, self.line, most)
    if batch == nil then
      local failure = Failure.new(why)
      self.failed = failure
      return nil, failure
    end
    self.at = batch.at
    local next_line = batch.line
    if next_line ~= nil then self.line = next_line end
    return batch.values
  end
end

--- A reader of the JSON Lines text `text`, which decodes as
--- [`Json.decode_lines`] does, some lines at each read: a filter over a
--- large text holds only the values of the lines it reads, and stops
--- at the first line it wants without reading the rest. nil and a
--- [`Failure`] when `opts` is refused.
---
---     local lines = assert(Json.line_reader('{"n": 1}\n{"n": 2}\n'))
---     local values = assert(lines:read(100))
---     assert(values ~= false and #values == 2 and lines:read(100) == false)
function Json.line_reader(text: string, opts?: Json.DecodeOptions): (Json.LineReader) | (nil, Failure)
  local line_opts: Json.DecodeOptions = opts or {}
  local chosen, why = lines_selection(line_opts)
  if why ~= "" then return nil, Failure.new("json: " .. why) end
  local reader: LinesOfText = { text = text, opts = line_opts, chosen = chosen, at = 1, line = 1,
    failed = nil }
  return reader
end

-- TODO: give [`Json.array`] a type parameter (`{T}` in, `{T}` out), so that an array of records or of decoded values is marked
-- under its own type, once a call that passes nothing can take the parameter from the type its result is expected to have
-- ([`Json.array()`] as an argument or in a literal is `cannot_infer` as a generic): the new checker reads `{Json.Value}` today
-- (`build.new_declarations`), so the arrays of `any` and of records given to it are held by markers.

--- Marks `t` as a JSON array, so it encodes as `[]` even when empty,
--- and returns it; with no argument, a new empty one. Raises when `t`
--- already has a metatable of its own.
function Json.array(t?: {Json.Value}): {Json.Value}
  if t == nil then
    return raw.array() -- checked: any_use
  end
  return raw.array(t)
end

--- Whether `v` is a table marked as a JSON array: one `decode` built,
--- or one [`Json.array`] marked.
function Json.is_array(v: any): boolean
  return raw.is_array(v)
end

--- Marks `items` itself, not a copy, as an array, and returns it. When
--- `items` has a hole, a position below its highest key that it holds
--- nothing at, the array may have holes: [`Json.encode`] and
--- [`Json.encode_any`] write it as long as its highest key, and each
--- position it holds nothing at as `null`, at any depth, so a later
--- change to `items` changes what it encodes as. `{ [1] = "a", [3] = "c" }`
--- marked encodes as `["a",null,"c"]`, and with its last item removed as
--- `["a"]`. When `items` has no hole it is marked as [`Json.array`]
--- marks it, so a hole made later is still an error to encode, as it is
--- for any other table. [`Json.decode`] never returns an array that may
--- have holes.
---
--- Returns nil and a message when `items` has a key below 1, naming it,
--- or has a metatable already. Encoding refuses an array with more than
--- 1048576 holes, since its highest key is no cost to make; use an
--- object for data that sparse. [`Json.to_value`] and [`Json.to_array`]
--- refuse an array that has a hole, naming where; fill each with
--- [`Json.null`] first.
---
---     local row = assert(Json.with_holes({ [1] = "a", [3] = "c" }))
---     assert(Json.encode_any(row) == '["a",null,"c"]')
function Json.with_holes<T>(items: {integer: T}): {integer: T}?, string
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
  return raw.with_holes(items, top > count), ""
end

--- Classifies `t` as [`Json.layout`] says and, when `members` is true,
--- lists them as [`Json.members`] says, by the walk `pairs` makes of it,
--- for a table with a `__pairs` that the core's raw scan leaves to it;
--- else the keys are empty and the extent 0, and a marked array is
--- classified with no scan of it. `gaps` asks for a marked array's
--- integer keys when it has a gap.
local function classify_by_pairs(t: {any:any}, members: boolean, gaps: boolean): Json.TableLayout, {string | integer}, integer -- declared: key_type
  if raw.is_array(t) then
    local extent = 0
    local keys: mut {string | integer} = {}
    if members and gaps then
      local count = 0
      for key in pairs(t) do
        local k: any = key
        if not (k is integer and k >= 1) then return "mixed", {}, 0 end
        count = count + 1
        if k > extent then extent = k end
      end
      if count ~= extent then
        for key in pairs(t) do
          local k: any = key
          if k is integer then keys[#keys + 1] = k end
        end
        table.sort(keys) -- checked: overload_none -- untyped: call
      end
    elseif members then
      for key in pairs(t) do
        local k: any = key
        if not (k is integer and k >= 1) then return "mixed", {}, 0 end
        if k > extent then extent = k end
      end
    end
    return "array", keys, extent
  end
  local keys: mut {string | integer} = {}
  local strings, numbers, top = 0, 0, 0
  for key in pairs(t) do
    local k: any = key
    if k is string then
      strings = strings + 1
      if members then keys[#keys + 1] = k end
    elseif k is integer and k >= 1 then
      numbers = numbers + 1
      if k > top then top = k end
      if members then keys[#keys + 1] = k end
    else
      return "mixed", {}, 0
    end
  end
  if strings > 0 and numbers > 0 then return "mixed", {}, 0 end
  -- `rawlen` is only some border, so as many keys as it says are the
  -- integers 1 to it only when none lies past it.
  if numbers > 0 and numbers == rawlen(t) and top == numbers then return "array", {}, numbers end
  if members then table.sort(keys) end -- checked: overload_none -- untyped: call
  return if numbers > 0 then "hole" else "object" end, keys, 0
end

--- How the table `t` encodes, by the rules `encode` applies: "array"
--- for a marked array ([`Json.is_array`]) and for one whose keys are
--- exactly the integers 1 to its length, "object" for string keys alone
--- (an empty table too), "hole" for integer keys from 1 up with a gap,
--- and "mixed" for anything else. A marked array is classified with no
--- scan of it.
---
---     assert(Json.layout({ 1, 2 }) == "array")
---     assert(Json.layout({ a = 1 }) == "object")
---     assert(Json.layout({ [1] = 1, [3] = 3 }) == "hole")
---     assert(Json.layout({ 1, a = 2 }) == "mixed")
function Json.layout(t: {any:any}): Json.TableLayout -- declared: key_type
  local layout = raw.classify(t)
  if layout == nil then layout = classify_by_pairs(t, false, false) end
  return layout
end

--- `t`'s [`Json.layout`] with what a walk over it visits. The keys are
--- an object's string keys, or a hole's integer keys, sorted, so the
--- elements around a gap keep their indexes; an array has none, unless
--- `gaps` is true and it is a marked one with a gap, which then lists
--- its integer keys, so a walk need not count up to an extent a stray
--- index set. The extent is an array's highest index, where `rawlen` is
--- only a border of a decoded array that dropped a `null`; 0 for any
--- other layout. Unlike [`Json.layout`], it scans a marked array, to
--- find that extent and to report "mixed" for one that holds a key
--- other than a positive integer.
function Json.members(t: {any:any}, gaps?: boolean): Json.Members -- declared: key_type
  local layout, keys, extent = raw.classify(t, true, gaps == true)
  if layout == nil then layout, keys, extent = classify_by_pairs(t, true, gaps == true) end
  return { layout = layout, keys = keys, extent = extent }
end

--- The escape `quote` writes for the one character `c` it escapes.
local function escape(c: string): string
  if c == '"' or c == "\\" then return "\\" .. c end
  return ("\\u%04x"):format(String.byte_at(c, 1))
end

--- The integer `digits` spells in `base`, 10 or 16. Every byte must be a
--- digit of the base, and the callers bound the length so that the
--- value fits: it does not check either.
local function integer_of(digits: string, base: integer): integer
  local value = 0
  for i = 1, #digits do
    local b = String.byte_at(digits, i)
    local digit = if b <= 57 then b - 48 elseif b <= 70 then b - 55 else b - 87 end
    value = value * base + digit
  end
  return value
end

--- `s` as a JSON string literal, for a message: `"` and `\\` escaped and
--- every control character a `\u` escape, so a key or a value reads in
--- a message as it did in the text. It is for messages and is not a
--- JSON encoder: it handles any bytes, UTF-8 or not, where `encode`
--- refuses what is not UTF-8. Use [`Json.encode`] to write JSON.
function Json.quote(s: string): string
  return '"' .. s:gsub('[%c"\\]', escape) .. '"'
end

-- ---- paths ---------------------------------------------------------

--- A JSON Pointer's segment for the member `name`: `~` written `~0` and
--- `/` written `~1`.
local function pointer_segment(name: string): string
  return (name:gsub("~", "~0"):gsub("/", "~1"))
end

--- Where `pointer` is, for a message: `pointer "/users/2"`.
--- Where `pointer` is, for a message, as the core's messages name a
--- place: `pointer "/users/2"`; when it runs past 199 bytes, as many of
--- its innermost segments as fit, `pointer ending "..."`, the innermost
--- alone cut to its first 40 bytes or fewer and `...` when even it does
--- not fit.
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
local function table_of(v: any): {any: any}? -- declared: key_type
  if v is {any: any} then return v end -- declared: key_type
  return nil
end

--- The JSON Pointer for steps that all count from 1, as a match's do.
local function pointer_of(steps: Json.Steps): string
  local parts: mut {string} = {}
  for _, step in ipairs(steps) do
    if step is string then
      parts[#parts + 1] = "/" .. pointer_segment(step)
    else
      parts[#parts + 1] = "/" .. tostring(step - 1)
    end
  end
  return table.concat(parts)
end

--- The checks [`Json.to_value`] makes, which call each other.
local record Check
end

--- How many levels of tables `v` holds, as `heights` has it: 0 for what is no table.
local function height_of(v: any, heights: {string: integer}): integer
  if type(v) ~= "table" then return 0 end
  return heights[("%p"):format(v)] or 0
end

--- The elements of the array `v`, whose members are `m`, checked, and "".
function Check.items(v: any, m: Json.Members, pointer: string, depth: integer, active: mut {string: boolean},
                     done: mut {string: Json.Value}, heights: mut {string: integer}): {Json.Value}?, string
  local t = table_of(v)
  if t == nil then return refuse("the value at " .. at_pointer(pointer) .. " is not a table") end
  local items: mut {Json.Value} = {}
  local below = 0
  for i = 1, m.extent do
    local item, why = Check.value(t[i], pointer .. "/" .. tostring(i - 1), depth + 1, active, done, heights)
    if item == nil then return nil, why end
    items[i] = item
    below = math.max(below, height_of(t[i], heights))
  end
  heights[("%p"):format(t)] = below + 1
  return Json.array(items), ""
end

--- The object `v`, whose members are `m`, checked, and "".
function Check.members(v: any, m: Json.Members, pointer: string, depth: integer, active: mut {string: boolean},
                       done: mut {string: Json.Value}, heights: mut {string: integer}): {string: Json.Value}?, string
  local t = table_of(v)
  if t == nil then return refuse("the value at " .. at_pointer(pointer) .. " is not a table") end
  local members: mut {string: Json.Value} = {}
  local below = 0
  for _, key in ipairs(m.keys) do
    if key is string then
      if utf8.len(key) == nil then
        return refuse("a name at " .. at_pointer(pointer) .. " is not UTF-8")
      end
      local member, why = Check.value(t[key], pointer .. "/" .. pointer_segment(key), depth + 1, active, done, heights)
      if member == nil then return nil, why end
      members[key] = member
      below = math.max(below, height_of(t[key], heights))
    end
  end
  heights[("%p"):format(t)] = below + 1
  return members, ""
end

--- Why the table `t`, whose members are `m`, is not an array or an object
--- JSON can say, or "" when it is one; nesting past the limit is refused too.
local function table_why(m: Json.Members, pointer: string, depth: integer): string
  if depth > Json.depth_limit then
    return ("nesting at %s is deeper than %d"):format(at_pointer(pointer), Json.depth_limit)
  end
  if m.layout == "mixed" then
    return "the table at " .. at_pointer(pointer) .. " has keys that are neither all names nor all positions from 1"
  end
  if m.layout == "hole" or (m.layout == "array" and #m.keys > 0) then
    return "the array at " .. at_pointer(pointer) .. " has a hole; fill it with Json.null (decode with null_value = Json.null keeps a null)"
  end
  return ""
end

--- `v` as a [`Json.Value`] with its parts checked, and "". nil and a
--- message naming the first part that is none, by its JSON Pointer.
function Check.value(v: any, pointer: string, depth: integer, active: mut {string: boolean},
                     done: mut {string: Json.Value}, heights: mut {string: integer}): Json.Value?, string
  if v is string then
    if utf8.len(v) == nil then
      return refuse("the string at " .. at_pointer(pointer) .. " is not UTF-8")
    end
    return v, ""
  end
  if v is number then
    if v ~= v or v == math.huge or v == -math.huge then
      return refuse("the number at " .. at_pointer(pointer) .. " is NaN or an infinity")
    end
    return v, ""
  end
  if v is boolean then return v, "" end
  if rawequal(v, raw.null) then return Json.null, "" end
  local t = table_of(v)
  if t == nil then
    if v == nil then return refuse("no value at " .. at_pointer(pointer)) end
    return refuse(("the value at %s is a %s, which JSON cannot say"):format(at_pointer(pointer), type(v)))
  end
  -- A table is told apart by its address: a map cannot be keyed by a table.
  local id = ("%p"):format(t)
  local converted = done[id]
  if converted ~= nil then
    -- A copy already made stands wherever the tables below it still nest within the limit from here.
    local height = heights[id] or 1
    if depth + height - 1 > Json.depth_limit then
      return refuse(("nesting at %s is deeper than %d"):format(at_pointer(pointer), Json.depth_limit))
    end
    return converted, ""
  end
  if active[id] == true then
    return refuse("the table at " .. at_pointer(pointer) .. " contains itself")
  end
  local m = Json.members(t, true)
  local why = table_why(m, pointer, depth)
  if why ~= "" then return refuse(why) end
  active[id] = true
  local result: Json.Value?
  if m.layout == "array" then
    result, why = Check.items(v, m, pointer, depth, active, done, heights)
  else
    result, why = Check.members(v, m, pointer, depth, active, done, heights)
  end
  if result == nil then return nil, why end
  active[id] = nil
  done[id] = result
  return result, ""
end

-- Json.to_value, its failure in words.
local function to_value_text(value: any): Json.Value?, string
  return Check.value(value, "", 1, {}, {}, {})
end

--- `value`, a decoded value or any other, as a [`Json.Value`]: the
--- way to read what [`Json.decode`] returned as typed data without a cast.
--- Every part is checked as it is copied -- a string is UTF-8, a number is
--- finite, a table is an array or an object by [`Json.layout`] -- so what comes
--- back is what [`Json.encode`] writes: an array, a Teal array literal among them, is marked as one, so
--- [`Json.is_array`] returns true for it, and a table with no keys is an object unless [`is_array`] marks it. nil and
--- a [`Failure`] naming the first part that is none, by its JSON Pointer, when
--- `value` is a nil (a decoded `null`, unless `null_value` kept it), a
--- function, userdata other than [`Json.null`], a table with mixed keys or
--- a hole, a string that is not UTF-8, or nesting past [`Json.depth_limit`].
--- A table that holds itself, however deep, is refused, naming the place it
--- came back to; a table reached by two ways is copied once and the copy is
--- shared, so a value of 40 levels that holds the one below it twice takes 40
--- steps, not 2^40; each place it is reached is held to the limit by the
--- height of the table there, so one reached again deeper is refused naming that
--- place. It copies the value; a Value read from it never changes `value`. A
--- `null` that `decode` dropped from the end of an array is already gone from
--- `value`, so it is not found here; one inside an array is a hole and is
--- refused. The result may nest as deep as [`Json.depth_limit`], deeper than
--- [`Json.encode`] writes by default: pass `max_depth` to that.
---
---     local decoded = assert(Json.decode('{"tools": ["a", "b"]}'))
---     local value = assert(Json.to_value(decoded))
function Json.to_value(value: any): (Json.Value) | (nil, Failure)
  local got, why = to_value_text(value)
  if got == nil and why == "" then return Json.null end
  if got == nil then return nil, Failure.new(why) end
  return got
end

-- Json.to_object, its failure in words.
local function to_object_text(value: any): {string: Json.Value}?, string
  local t = table_of(value)
  if t == nil then return refuse("expected a JSON object, got " .. kind(value)) end
  local m = Json.members(t, true)
  local why = table_why(m, "", 1)
  if why ~= "" then return refuse(why) end
  if m.layout ~= "object" then return refuse("expected a JSON object, got " .. kind(value)) end
  return Check.members(value, m, "", 1, { [("%p"):format(t)] = true }, {}, {})
end

--- `v` as an object where it is one, nil where it is not: missing, a scalar, [`Json.null`] or an array. It looks at `v`
--- alone, not at its members, which as a [`Json.Value`]'s are values already, so a walk over a value narrows each
--- level at no cost; [`Json.to_object`] is for a value of any type. A table with no keys is an object unless
--- [`Json.is_array`] marks it.
function Json.object_of(v?: Json.Value): {string: Json.Value}?
  local t = table_of(v)
  if t == nil or raw.is_array(t) or Json.layout(t) ~= "object" then return nil end
  return members_of(v)
end

--- `v` as an array where it is one, nil where it is not, as [`Json.object_of`] tells an object.
function Json.array_of(v?: Json.Value): {Json.Value}?
  local t = table_of(v)
  if t == nil then return nil end
  if not raw.is_array(t) and Json.layout(t) ~= "array" then return nil end
  return items_of(v)
end

--- `v` as a string where it is one, nil where it is not, as [`Json.object_of`] tells an object:
--- `local name = Json.string_of(row["name"]) or ""`.
function Json.string_of(v?: Json.Value): string?
  if v is string then return v end
  return nil
end

--- The number `v` holds, an integer or a float; nil for a value of any other kind, so the string `"1"` is none here.
function Json.number_of(v?: Json.Value): number?
  if v is number then return v end
  return nil
end

--- The whole number `v` holds, an integer even where the text wrote `3.0`; nil for a fraction or for a value
--- that is no number.
function Json.integer_of(v?: Json.Value): integer?
  if v is number then return math.tointeger(v) end
  return nil
end

--- `true` or `false` where `v` is a JSON boolean, nil for anything else, [`Json.null`] among them: it keeps a `false`
--- that `v or default` would drop.
function Json.boolean_of(v?: Json.Value): boolean?
  if v is boolean then return v end
  return nil
end

-- Json.read, its failure: the file `path` decoded, at `steps` where given.
local function read_value(path: string, steps?: Json.Steps): Json.Value?, Failure?
  local text, why = Fs.read(path)
  if text == nil then return nil, why end
  local value, bad = Json.decode(text)
  if value == nil then return nil, Failure.within(bad, path) end
  if steps == nil then return value, nil end
  local got, missing = Json.get(value, steps)
  if got == nil then return nil, Failure.within(missing, path) end
  return got, nil
end

--- The JSON file `path` as a value, or the value at `steps` inside it, as [`Json.get`] reaches it: one call in place of
--- [`Fs.read`], [`Json.decode`] and [`Json.get`]. nil and a [`Failure`] where the file cannot be read, is not JSON or
--- has nothing at `steps`; its message names the file. [`Json.read_object`] and [`Json.read_array`] narrow what it
--- reads, and each takes `!` (`Json.read_object(path)!`); a value that may be `false` does not, so bind this one's
--- values: `local name, why = Json.read("package.json", { "name" })`.
function Json.read(path: string, steps?: Json.Steps): (Json.Value) | (nil, Failure)
  local got, why = read_value(path, steps)
  if got == nil then return nil, why! end
  return got
end

--- [`Json.read`] where the value must be an object: its members. nil and a [`Failure`] where it is not one.
---
---     for name, leg in pairs(Json.read_object("trip.json", { "legs" })!) do print(name) end
function Json.read_object(path: string, steps?: Json.Steps): ({string: Json.Value}) | (nil, Failure)
  local got, why = read_value(path, steps)
  if got == nil then return nil, why! end
  local object = Json.object_of(got)
  if object == nil then
    return nil, Failure.mismatch("expected a JSON object, got " .. kind(got), path)
  end
  return object
end

--- [`Json.read`] where the value must be an array: its items. nil and a [`Failure`] where it is not one.
function Json.read_array(path: string, steps?: Json.Steps): ({Json.Value}) | (nil, Failure)
  local got, why = read_value(path, steps)
  if got == nil then return nil, why! end
  local array = Json.array_of(got)
  if array == nil then
    return nil, Failure.mismatch("expected a JSON array, got " .. kind(got), path)
  end
  return array
end

--- `value` as an object, a map of [`Json.Value`]: [`Json.to_value`]
--- for what must be an object. nil and a [`Failure`] when it is not one -- an
--- array, a scalar, a nil -- or when a part of it is none, as [`to_value`]
--- says.
function Json.to_object(value: any): ({string: Json.Value}) | (nil, Failure)
  local got, why = to_object_text(value)
  if got == nil then return nil, Failure.new(why) end
  return got
end

-- Json.to_array, its failure in words.
local function to_array_text(value: any): {Json.Value}?, string
  local t = table_of(value)
  if t == nil then return refuse("expected a JSON array, got " .. kind(value)) end
  local m = Json.members(t, true)
  local why = table_why(m, "", 1)
  if why ~= "" then return refuse(why) end
  if m.layout ~= "array" then return refuse("expected a JSON array, got " .. kind(value)) end
  return Check.items(value, m, "", 1, { [("%p"):format(t)] = true }, {}, {})
end

--- `value` as an array, a list of [`Json.Value`]: [`Json.to_value`]
--- for what must be an array. nil and a [`Failure`] when it is not one -- an
--- object, a scalar, a nil -- or when a part of it is none, as [`to_value`]
--- says. A table with no keys is an array only where [`Json.is_array`]
--- marks it, as `decode` does for `[]`.
function Json.to_array(value: any): ({Json.Value}) | (nil, Failure)
  local got, why = to_array_text(value)
  if got == nil then return nil, Failure.new(why) end
  return got
end

--- The highest position of the array `t`, holes and all.
local function last_position(t: {any: any}): integer -- declared: key_type
  local m = Json.members(t, true)
  local last = m.keys[#m.keys]
  if m.layout == "hole" and last is integer then return last end
  return m.extent
end

--- Whether `t` holds an array's elements, as `encode` would write it:
--- one marked, or keyed 1 up with or without gaps; "mixed" when it is
--- neither an array nor an object.
local function container(t: {any: any}): string -- declared: key_type
  local layout = Json.layout(t)
  if layout == "hole" then return "array" end
  return layout
end

-- Json.pointer, its failure in words.
local function pointer_text(steps: Json.Steps): string?, string
  local parts: mut {string} = {}
  for i, step in ipairs(steps) do
    local bad = bad_step(i, step)
    if bad ~= nil then return refuse(bad) end
    if step is string then
      parts[#parts + 1] = "/" .. pointer_segment(step)
    elseif step >= 1 then
      parts[#parts + 1] = "/" .. tostring(step - 1)
    else
      return refuse(("step %d is %d, from the end, which a JSON Pointer cannot say"):format(i, step))
    end
  end
  return table.concat(parts), ""
end

--- `steps` as a JSON Pointer (RFC 6901): `/users/2/name`, each
--- position counted from 0. nil and a [`Failure`] for a step a pointer
--- cannot say, one counted from the end, or for one that is no step: 0,
--- or a name that is not UTF-8.
---
---     assert(Json.pointer({ "users", 3, "a/b" }) == "/users/2/a~1b")
function Json.pointer(steps: Json.Steps): (string) | (nil, Failure)
  local got, why = pointer_text(steps)
  if got == nil then return nil, Failure.new(why) end
  return got
end

--- Which kind of JSON value `v` is, for [`Json.diff`]: "array" for one
--- [`Json.layout`] calls an array or has holes, "object", "string",
--- "number", "boolean" or "null". Raises on a table of mixed keys or a
--- value that is none of them.
local function diff_kind(v: any): string
  if v is string then return "string" end
  if v is number then return "number" end
  if v is boolean then return "boolean" end
  if rawequal(v, raw.null) then return "null" end
  local t = table_of(v)
  if t == nil then error("json: diff: a " .. type(v) .. " is not a JSON value", 0) end
  local layout = Json.layout(t)
  if layout == "mixed" then error("json: diff: a table with mixed keys is not a JSON value", 0) end
  return if layout == "object" then "object" else "array" end
end

--- Raises for a table at `level` (the tables from the root down to it,
--- itself included) past [`Json.depth_limit`], as `decode` and [`to_value`]
--- count nesting, or one that contains itself.
local function diff_level(level: integer, pointer: string)
  if level > Json.depth_limit then
    error(("json: diff: nesting at %s is deeper than %d, or a table contains itself"):format(
      at_pointer(pointer), Json.depth_limit), 0)
  end
end

--- `v`, a part of a value [`Json.diff`] walked, copied as a [`Json.Value`]
--- for a [`Json.Difference`]; nil for nil. A number is kept whatever it is
--- (NaN and the infinities are values here), which [`Json.to_value`] would
--- refuse, so the copy is made here, and strings are not checked.
local function diff_value(v: any, pointer: string, level: integer): Json.Value?
  if v == nil then return nil end
  if v is string then return v end
  if v is number then return v end
  if v is boolean then return v end
  if rawequal(v, raw.null) then return Json.null end
  local t = table_of(v)
  if diff_kind(v) == "array" and t ~= nil then
    diff_level(level + 1, pointer)
    local items: mut {Json.Value} = {}
    for i = 1, last_position(t) do
      local item = diff_value(t[i], pointer .. "/" .. tostring(i - 1), level + 1)
      items[#items + 1] = if item == nil then Json.null else item end
    end
    return Json.array(items)
  end
  local members: mut {string: Json.Value} = {}
  if t == nil then return members end
  diff_level(level + 1, pointer)
  for _, key in ipairs(Json.members(t, true).keys) do
    if key is string then
      local member = diff_value(t[key], pointer .. "/" .. pointer_segment(key), level + 1)
      if member ~= nil then members[key] = member end
    end
  end
  return members
end

--- Appends to `out` each place `want` and `got`, either of which may be nil
--- for nothing, differ, in the order [`Json.diff`] documents.
local function diff_walk(want: any, got: any, pointer: string, level: integer, out: mut {Json.Difference})
  if want == nil and got == nil then return end
  local same: boolean
  local want_kind = if want == nil then "" else diff_kind(want) end
  local got_kind = if got == nil then "" else diff_kind(got) end
  if want_kind ~= got_kind then
    local wanted, found = diff_value(want, pointer, level), diff_value(got, pointer, level)
    out[#out + 1] = { path = pointer, want = wanted, got = found }
    return
  end
  if want_kind == "array" then
    local a, b = table_of(want), table_of(got)
    if a == nil or b == nil then return end
    diff_level(level + 1, pointer)
    local last = math.max(last_position(a), last_position(b))
    for i = 1, last do
      diff_walk(a[i], b[i], pointer .. "/" .. tostring(i - 1), level + 1, out)
    end
    return
  end
  if want_kind == "object" then
    local a, b = table_of(want), table_of(got)
    if a == nil or b == nil then return end
    diff_level(level + 1, pointer)
    local names: mut {string} = {}
    local seen: mut {string: boolean} = {}
    for _, table_ in ipairs({ a, b }) do
      for _, key in ipairs(Json.members(table_, true).keys) do
        if key is string and seen[key] == nil then
          seen[key] = true
          names[#names + 1] = key
        end
      end
    end
    table.sort(names)
    for _, name in ipairs(names) do
      diff_walk(a[name], b[name], pointer .. "/" .. pointer_segment(name), level + 1, out)
    end
    return
  end
  if want is number and got is number then
    -- RFC 8785 reads every number as a double, so 1 and 1.0 are one value,
    -- and so are two integers past 2^53 that share a double. NaN equals
    -- NaN, so a value never differs from itself.
    local x, y = want + 0.0, got + 0.0
    same = x == y or (x ~= x and y ~= y)
  else
    same = rawequal(want, got)
  end
  if not same then
    local wanted, found = diff_value(want, pointer, level), diff_value(got, pointer, level)
    out[#out + 1] = { path = pointer, want = wanted, got = found }
  end
end

--- Where the JSON value `got` differs from `want`, as a list of
--- [`Json.Difference`], in a walk down both: an array's elements by position,
--- an object's members by name in byte order. The list is empty when they are
--- equal. A member or element one value has and the other lacks is a
--- difference with that side's `want` or `got` nil; values of different kinds
--- (an object and an array, a string and a number) are one difference at their
--- place, without a walk into them. An object is its members whatever their
--- order. Numbers are compared as the doubles [`Json.canonical`] reads them
--- as: `1`, `1.0` and `1e0` are one number, and an integer past 2^53 is the
--- double nearest it. NaN equals NaN and each infinity equals itself, so a
--- value never differs from itself. A table is an object or an array as
--- [`Json.layout`] says, so an empty table is an object unless
--- [`Json.array`] marks it.
---
--- A [`Json.Value`] is JSON, so the walk does not fail. Raises on a value that
--- is not one: a table of mixed keys, nesting past [`Json.depth_limit`] (as
--- `decode` counts it) or a table that contains itself. To diff a decoded
--- value, check it with [`Json.to_value`] first.
---
---     local want: Json.Value = { name = "cosmic", tags = Json.array({ "lua" }), n = 1 }
---     local got: Json.Value = { name = "cosmic", tags = Json.array({ "lua", "teal" }), n = 1.0 }
---     local differences = Json.diff(want, got)
---     assert(#differences == 1 and differences[1].path == "/tags/1" and differences[1].got == "teal")
function Json.diff(want: Json.Value, got: Json.Value): {Json.Difference}
  local out: mut {Json.Difference} = {}
  diff_walk(want, got, "", 0, out)
  return out
end

-- Json.from_pointer, its failure in words.
local function from_pointer_text(value: any, text: string): Json.Steps?, string
  local steps: mut {string | integer} = {}
  if text == "" then return steps, "" end
  if text:sub(1, 1) ~= "/" then
    return refuse(at_pointer(text) .. ": a JSON Pointer is empty or starts with `/`")
  end
  local at = value
  local start = 2
  while true do
    local stop = text:find("/", start, true) or #text + 1
    local segment = text:sub(start, stop - 1)
    local tilde = segment:find("~[^01]") or (if segment:sub(-1) == "~" then #segment else nil end)
    if tilde ~= nil then
      return refuse(("%s: the `~` at byte %d is neither `~0` nor `~1`"):format(at_pointer(text), start + tilde - 1))
    end
    local name = segment:gsub("~1", "/"):gsub("~0", "~")
    local reached = text:sub(1, stop - 1)
    local before = text:sub(1, start - 2)
    local t = table_of(at)
    if t == nil then
      return refuse(("no value at %s: the value at %s is %s"):format(at_pointer(reached), at_pointer(before), kind(at)))
    end
    local shape = container(t)
    if shape == "array" then
      if name == "-" then
        return refuse(("no value at %s: `-` names the place past the last element"):format(at_pointer(reached)))
      end
      if not (name == "0" or name:match("^[1-9]%d*$") ~= nil) or #name > 15 then
        return refuse(("no value at %s: the value at %s is an array, and %s is no index"):
            format(at_pointer(reached), at_pointer(before), Json.quote(name)))
      end
      local index = integer_of(name, 10) + 1
      steps[#steps + 1] = index
      at = t[index]
    elseif shape == "object" then
      steps[#steps + 1] = name
      at = t[name]
    else
      return refuse(("no value at %s: the value at %s is a table with mixed keys"):
          format(at_pointer(reached), at_pointer(before)))
    end
    if at == nil then return refuse("no value at " .. at_pointer(reached)) end
    if stop > #text then return steps, "" end
    start = stop + 1
  end
end

--- The steps the JSON Pointer `text` (RFC 6901) takes through `value`.
--- A pointer does not say whether `/2` is a member named "2" or
--- an array's third element, so it is read against the value: a
--- segment into an array is an index, `0` or a number with no leading
--- zero, and one into an object is a member's name. nil and a [`Failure`]
--- when the text is no pointer -- not empty and not starting with `/`,
--- or holding a `~` that is not `~0` or `~1` -- or names no value in
--- `value`, `-` (past the last element) included.
---
---     local doc = assert(Json.decode('{"users": [{"name": "ada"}]}'))
---     local steps = assert(Json.from_pointer(doc, "/users/0/name"))
---     assert(steps[1] == "users" and steps[2] == 1 and Json.get(doc, steps) == "ada")
function Json.from_pointer(value: any, text: string): (Json.Steps) | (nil, Failure)
  local got, why = from_pointer_text(value, text)
  if got == nil then return nil, Failure.new(why) end
  return got
end

-- Json.get, its failure in words.
local function get_text(value: any, steps: Json.Steps): Json.Value?, string
  local at = value
  local reached = ""
  for i, step in ipairs(steps) do
    local bad = bad_step(i, step)
    if bad ~= nil then return refuse(bad) end
    local t = table_of(at)
    if t == nil then
      return refuse(("the value at %s is %s, not an array or object"):format(at_pointer(reached), kind(at)))
    end
    local shape = container(t)
    if step is string then
      if shape ~= "object" then
        return refuse(("the value at %s is %s, not an object"):format(at_pointer(reached),
          if shape == "array" then "an array" else "a table with mixed keys" end))
      end
      reached = reached .. "/" .. pointer_segment(step)
      at = t[step]
    else
      if shape ~= "array" then
        return refuse(("the value at %s is %s, not an array"):format(at_pointer(reached),
          if shape == "object" then "an object" else "a table with mixed keys" end))
      end
      local position = step
      if position < 0 then position = last_position(t) + 1 + position end
      if position < 1 then
        return refuse(("no element %d from the end at %s"):format(-step, at_pointer(reached)))
      end
      reached = reached .. "/" .. tostring(position - 1)
      at = t[position]
    end
    if at == nil then return refuse("no value at " .. at_pointer(reached)) end
  end
  local found = value_of(at)
  if found == nil and at ~= nil then
    return refuse(("the value at %s is none JSON can hold"):format(at_pointer(reached)))
  end
  return found, ""
end

--- The value `steps` reach in `value`. A negative position
--- counts from the end. nil and a [`Failure`] naming, by its JSON Pointer,
--- the first step that reaches nothing: a member or element not there,
--- or a step into a value that is not an array or object, or a name
--- into an array, or a position into an object. A member read as nil
--- (a JSON `null` decoded without `null_value`) is not there. The value is
--- a [`Json.Value`]: a value `steps` reach that is none (a function, or a table with mixed keys) is refused.
function Json.get(value: any, steps: Json.Steps): (Json.Value) | (nil, Failure)
  local got, why = get_text(value, steps)
  if got == nil and why == "" then return Json.null end
  if got == nil then return nil, Failure.new(why) end
  return got
end

--- A new object with the members of the object `t`, and `v` as its member
--- `name`; without that member when `v` is nil.
local function members_with(t: any, name: string, v?: Json.Value): {string: Json.Value}
  local members: mut {string: Json.Value} = {}
  local from = members_of(t)
  if from ~= nil then
    for key, member in pairs(from) do
      if key ~= name then members[key] = member end
    end
  end
  if v ~= nil then members[name] = v end
  return members
end

-- TODO: mark the copy of an array [`Json.with_holes`] marked as one that may have holes, once cosmic.internal.json says
-- which of the two marks a table carries ([`is_array`] is true for either): the copy is marked as a plain array today, so
-- its holes are an error to encode until the caller marks it again.

--- A new marked array with the elements of the array `t`, and `v` at
--- `position`; when `v` is nil, without the element there, each one after
--- it a position lower. A hole of `t` is a hole of the copy.
local function items_with(t: any, position: integer, v?: Json.Value): {Json.Value}
  local items: mut {integer: Json.Value} = {}
  local held, from = table_of(t), items_of(t)
  if held ~= nil and from ~= nil then
    -- By the keys it holds, not 1 to its highest: a stray key may be far past the rest.
    for k in pairs(held) do
      local key: any = k
      if key is integer then
        local item = from[key]
        if item ~= nil then
          if v ~= nil or key < position then
            items[key] = item
          elseif key > position then
            items[key - 1] = item
          end
        end
      end
    end
  end
  if v ~= nil then items[position] = v end
  return raw.array(items)
end

--- A copy of `at`, the value `reached` names, changed where `steps` lead
--- from step `i` on, and "": `v` put there, or what is there removed when
--- `v` is nil. Each table on the way is copied and every other one is the
--- copy's too. nil and a message for a step that leads nowhere.
local function changed(at: any, steps: Json.Steps, i: integer, reached: string, v?: Json.Value): Json.Value?, string
  local step = Array.at(steps, i)
  local bad = bad_step(i, step)
  if bad ~= nil then return refuse(bad) end
  local t = table_of(at)
  if t == nil then
    return refuse(("the value at %s is %s, not an array or object"):format(at_pointer(reached), kind(at)))
  end
  local shape = container(t)
  local last = i == #steps
  -- What a set says of a place on the way that holds nothing: it would have to guess an object or an array.
  local make_first = if v == nil then "" else ": set makes the last step only, so set an object or an array there first" end
  if step is string then
    if shape ~= "object" then
      return refuse(("the value at %s is %s, not an object"):format(at_pointer(reached),
        if shape == "array" then "an array" else "a table with mixed keys" end))
    end
    local here = reached .. "/" .. pointer_segment(step)
    local child = t[step]
    if last then
      if v == nil and child == nil then return refuse("no value at " .. at_pointer(here)) end
      return members_with(t, step, v), ""
    end
    if child == nil then return refuse("no value at " .. at_pointer(here) .. make_first) end
    local below, why = changed(child, steps, i + 1, here, v)
    if below == nil then return nil, why end
    return members_with(t, step, below), ""
  end
  if shape ~= "array" then
    return refuse(("the value at %s is %s, not an array"):format(at_pointer(reached),
      if shape == "object" then "an object" else "a table with mixed keys" end))
  end
  local count = last_position(t)
  local position = step
  if position < 0 then position = count + 1 + position end
  if position < 1 then
    return refuse(("no element %d from the end at %s"):format(-step, at_pointer(reached)))
  end
  local here = reached .. "/" .. tostring(position - 1)
  local child = t[position]
  if last then
    if v == nil and child == nil then return refuse("no value at " .. at_pointer(here)) end
    if position > count + 1 then
      return refuse(("no value at %s: the array at %s holds %d, and set appends at position %d, leaving no hole"):format(
        at_pointer(here), at_pointer(reached), count, count + 1))
    end
    return items_with(t, position, v), ""
  end
  if child == nil then return refuse("no value at " .. at_pointer(here) .. make_first) end
  local below, why = changed(child, steps, i + 1, here, v)
  if below == nil then return nil, why end
  return items_with(t, position, below), ""
end

--- Why [`Json.set`] and [`Json.remove`] refuse more steps than a value may nest: `changed` calls itself once a step.
local function too_long(): string
  return ("the path is longer than a value may nest (depth %d)"):format(Json.depth_limit)
end

-- Json.set, its failure in words.
local function set_text(value: any, steps: Json.Steps, v: Json.Value): Json.Value?, string
  if #steps == 0 then return v, "" end
  if #steps > Json.depth_limit then return refuse(too_long()) end
  return changed(value, steps, 1, "", v)
end

--- A new value like `value` with `v` where `steps` lead: the way to
--- change a decoded value, which is never changed in place. `value` is left
--- as it is. Each array and object on the way is copied, that level alone,
--- and every part off the way is the same table in both, not a copy, so a
--- set costs the tables on its way and no more. No part off the way is
--- checked, which [`Json.to_value`] does as it copies a whole value. An
--- array's copy is marked as [`Json.array`] marks it and keeps its holes, so
--- one [`Json.with_holes`] marked is marked again by the caller. `v` is put
--- there as it is, not copied. With no steps it returns `v`.
---
--- The last step names the place: a member of an object, there or not, or an
--- array's position, a negative one counted from the end as [`Json.get`]
--- counts. The position one past the last element appends. nil and a
--- [`Failure`] naming the place by its JSON Pointer for a position further
--- past the end, which would leave a hole; for a step before the last that
--- reaches nothing, since nothing says whether an object or an array belongs
--- there (set one first); and for a step [`Json.get`] refuses: into a value
--- that is not an array or object, a name into an array, a position into an
--- object. More steps than [`Json.depth_limit`] are refused, as no value
--- nests deeper.
---
---     local config = assert(Json.decode('{"server": {"port": 80}, "tags": ["a"]}'))
---     local port = assert(Json.set(config, { "server", "port" }, 8080))
---     local both = assert(Json.set(port, { "tags", 2 }, "b"))
---     assert(assert(Json.encode(both)) == '{"server":{"port":8080},"tags":["a","b"]}')
---     assert(assert(Json.get(config, { "server", "port" })) == 80)
function Json.set(value: any, steps: Json.Steps, v: Json.Value): (Json.Value) | (nil, Failure)
  local got, why = set_text(value, steps, v)
  if got == nil then return nil, Failure.new(why) end
  return got
end

-- Json.remove, its failure in words.
local function remove_text(value: any, steps: Json.Steps): Json.Value?, string
  if #steps == 0 then
    return refuse("remove takes a step or more: the whole value is in nothing it could be removed from")
  end
  if #steps > Json.depth_limit then return refuse(too_long()) end
  return changed(value, steps, 1, "", nil)
end

--- A new value like `value` without what `steps` lead to: an
--- object without that member, or an array without that element, each one
--- after it a position lower. `value` is left as it is, and what is copied
--- and what is shared is as [`Json.set`] says. nil and a [`Failure`] naming the
--- place by its JSON Pointer when nothing is there, as [`Json.get`] refuses
--- it, and when `steps` is empty: the whole value is in nothing it could be
--- removed from.
---
---     local config = assert(Json.decode('{"debug": true, "tags": ["a", "b", "c"]}'))
---     local quiet = assert(Json.remove(config, { "debug" }))
---     local fewer = assert(Json.remove(quiet, { "tags", 2 }))
---     assert(assert(Json.encode(fewer)) == '{"tags":["a","c"]}')
function Json.remove(value: any, steps: Json.Steps): (Json.Value) | (nil, Failure)
  local got, why = remove_text(value, steps)
  if got == nil then return nil, Failure.new(why) end
  return got
end

--- The control characters a normalized path writes by a short escape.
local SHORT_ESCAPES <const>: {string: string} = {
  ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

--- `name` in a normalized path's single quotes (RFC 9535, 2.7): `'` and
--- `\` escaped, and each control character as JSON escapes it, by its
--- short escape where it has one.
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

-- Json.path, its failure in words.
local function path_text(steps: Json.Steps): string?, string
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
  return table.concat(parts), ""
end

--- `steps` as a JSONPath query (RFC 9535): the normalized path
--- `$['users'][2]['name']`, each position counted from 0, a member's
--- name always in single quotes. A step counted from the end is written
--- `[-1]`, which a query reads as the same element but no normalized
--- path holds. nil and a [`Failure`] for a step that is no step: 0,
--- or a name that is not UTF-8.
---
---     assert(Json.path({ "users", 3, "it's" }) == "$['users'][2]['it\\'s']")
function Json.path(steps: Json.Steps): (string) | (nil, Failure)
  local got, why = path_text(steps)
  if got == nil then return nil, Failure.new(why) end
  return got
end

--- Why a JSONPath query cannot be read, at byte `at` of it.
local function query_why(at: integer, why: string): string
  return ("json: JSONPath byte %d: %s"):format(at, why)
end

--- A failure to read a JSONPath query at byte `at` of it.
local function query_error(at: integer, why: string): nil, string
  return nil, query_why(at, why)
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

--- What each escape a JSONPath string may hold (but `\u` and its
--- quote) stands for.
local STRING_ESCAPES <const>: {string: string} = {
  b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", ["/"] = "/", ["\\"] = "\\",
}

--- The largest index RFC 9535 reads: I-JSON's integers, 2^53 - 1.
local MAX_INDEX <const> = (1 << 53) - 1

--- Whether byte `b` may start a member name written without quotes.
local function name_first(b: integer?): boolean
  return b ~= nil and ((b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 or b >= 128)
end

--- The string literal at byte `at` of `text`, quoted by the byte there,
--- as a piece's name, and ""; or nil and why.
local function query_string(text: string, at: integer): Piece?, string
  local quote = text:sub(at, at)
  local out: mut {string} = {}
  local i = at + 1
  while true do
    local b = text:byte(i)
    if b == nil then return query_error(at, "a string the query ends inside") end
    local c = text:sub(i, i)
    if c == quote then return { name = table.concat(out), after = i + 1 }, "" end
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
        return query_error(i, "`\\" .. e .. "` is no escape a JSONPath string has")
      end
    else
      out[#out + 1] = c
      i = i + 1
    end
  end
end

--- The last byte of the run that `pattern` (anchored, ending in `+`)
--- matches in `text` from byte `at`; `at - 1` when it matches none.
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
--- piece's segment, and ""; or nil and why.
local function bracketed(text: string, at: integer, descendant: boolean): Bracket?, string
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
  return { segment = seg, after = i + 1 }, ""
end

--- The member name written without quotes at byte `at`, and the byte
--- after it.
local function shorthand(text: string, at: integer): string, integer
  local i = at
  while true do
    local b = text:byte(i)
    if b == nil or not (name_first(b) or (b >= 48 and b <= 57)) then break end
    i = i + 1
  end
  return text:sub(at, i - 1), i
end

-- Json.query, its failure in words.
local function query_text(text: string): Json.Query?, string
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
  return { text = text, segments = segments }, ""
end

--- Reads the JSONPath query `text` (RFC 9535) in the subset cosmic
--- reads: the root `$`, then segments, each a member's name (`.name`,
--- `['name']` or `["name"]`), an element's index (`[2]`, or `[-1]` from
--- the end), or `*` (`.*` or `[*]`) for every member or element, and
--- any of them after `..` for the same at every depth below. Each is
--- read exactly as the RFC's grammar reads it, blank space and string
--- escapes included. Filters (`?`), slices (`1:3`), unions (`[0, 1]`)
--- and functions are refused, naming what was meant, rather than read
--- as anything else. nil and a [`Failure`] naming the byte where it stops being one.
---
---     local q = assert(Json.query("$.users[*]['name']"))
---     assert(#q.segments == 3 and q.segments[2].kind == "wildcard")
function Json.query(text: string): (Json.Query) | (nil, Failure)
  local got, why = query_text(text)
  if got == nil then return nil, Failure.new(why) end
  return got
end

-- Json.from_path, its failure in words.
local function from_path_text(text: string): Json.Steps?, string
  local q, err = query_text(text)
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
  return steps, ""
end

--- The steps the JSONPath query `text` names: a singular query,
--- `$` and names and indices alone, as [`Json.query`] reads one, each
--- index counted from 1 (or from the end, when negative). nil and a
--- [`Failure`] when it is no query or can select more than one value
--- (`*`, `..`): [`Json.select`] reads those.
---
---     local steps = assert(Json.from_path("$.users[0]['a key']"))
---     assert(steps[1] == "users" and steps[2] == 1 and steps[3] == "a key")
function Json.from_path(text: string): (Json.Steps) | (nil, Failure)
  local got, why = from_path_text(text)
  if got == nil then return nil, Failure.new(why) end
  return got
end

--- The children of the table `t`, in order, each with its step: an
--- array's elements by position, an object's members by name in byte
--- order; nil and why for a table with mixed keys.
local function children(t: {any: any}): {Json.Match}?, string -- declared: key_type
  local m = Json.members(t, true)
  local out: mut {Json.Match} = {}
  if m.layout == "array" or m.layout == "hole" then
    if #m.keys > 0 then
      for _, k in ipairs(m.keys) do
        out[#out + 1] = { steps = { k }, value = t[k] }
      end
    else
      for i = 1, m.extent do
        if t[i] ~= nil then out[#out + 1] = { steps = { i }, value = t[i] } end
      end
    end
  elseif m.layout == "object" then
    for _, k in ipairs(m.keys) do
      out[#out + 1] = { steps = { k }, value = t[k] }
    end
  else
    return nil, "a table with mixed keys"
  end
  return out, ""
end

--- `steps` and one step more, a new list.
local function extended(steps: Json.Steps, step: string | integer): Json.Steps
  local out: mut {string | integer} = table.move(steps, 1, #steps, 1, {})
  out[#out + 1] = step
  return out
end

--- Appends to `out` what `seg`'s selector selects in `node`.
local function apply(seg: Json.Segment, node: Json.Match, out: mut {Json.Match}): boolean, string
  local t = table_of(node.value)
  if t == nil then return true, "" end
  local shape = container(t)
  if shape == "mixed" then
    return false, "json: the value at " .. at_pointer(pointer_of(node.steps)) .. " is a table with mixed keys"
  end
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
    local kids, mixed = children(t)
    if kids == nil then return false, "json: " .. mixed end
    for _, kid in ipairs(kids) do
      table.insert(out, { steps = extended(node.steps, Array.at(kid.steps, 1)), value = kid.value })
    end
  end
  return true, ""
end

--- Applies `seg` to `node` and to every value beneath it, the node
--- before its children and an array's in order, as RFC 9535 visits
--- them; `depth` counts the levels walked, up to `limit`.
local function descend(seg: Json.Segment, node: Json.Match, out: mut {Json.Match}, depth: integer,
                       limit: integer): boolean, string
  local ok, why = apply(seg, node, out)
  if not ok then return false, why end
  local t = table_of(node.value)
  if t == nil then return true, "" end
  if depth >= limit then
    return false, "json: a value nests deeper than " .. String.counted(limit, "level") ..
      " at " .. at_pointer(pointer_of(node.steps)) .. " (does it contain itself?)"
  end
  local kids, mixed = children(t)
  if kids == nil then
    return false, "json: the value at " .. at_pointer(pointer_of(node.steps)) .. " is " .. mixed
  end
  for _, kid in ipairs(kids) do
    ok, why = descend(seg, { steps = extended(node.steps, Array.at(kid.steps, 1)), value = kid.value }, out,
      depth + 1, limit)
    if not ok then return false, why end
  end
  return true, ""
end

-- Json.select, its failure in words.
local function select_text(value: any, query: Json.Query, opts?: Json.SelectOptions): {Json.Match}?, string
  local limit = (opts or {}).max_depth or Json.depth_limit
  if math.type(limit) ~= "integer" or limit < 1 or limit > Json.depth_limit then
    error(("json: max_depth must be an integer from 1 to %d"):format(Json.depth_limit), 2)
  end
  local nodes: {Json.Match} = { { steps = {}, value = value } }
  for _, seg in ipairs(query.segments) do
    local out: mut {Json.Match} = {}
    for _, node in ipairs(nodes) do
      local ok, why: boolean, string
      if seg.descendant then
        ok, why = descend(seg, node, out, 0, limit)
      else
        ok, why = apply(seg, node, out)
      end
      if not ok then return nil, why end
    end
    nodes = out
  end
  return nodes, ""
end

--- The values `query` selects in `value`, in the order RFC 9535 gives
--- them, each with its steps: a member or element a name or an
--- index does not find selects nothing, and an object's members are
--- taken in byte order of their names, as `encode` writes them. nil and
--- a [`Failure`] for a table with mixed keys on the way, or a descendant
--- segment walking past `max_depth`.
---
---     local doc = assert(Json.decode('{"a": {"id": 1}, "b": [{"id": 2}]}'))
---     local found = assert(Json.select(doc, assert(Json.query("$..id"))))
---     assert(#found == 2 and found[1].value == 1 and found[2].value == 2)
---     assert(Json.pointer(found[2].steps) == "/b/0/id")
function Json.select(value: any, query: Json.Query, opts?: Json.SelectOptions): ({Json.Match}) | (nil, Failure)
  local got, why = select_text(value, query, opts)
  if got == nil then return nil, Failure.new(why) end
  return got
end

-- ---- reading a token at a time ------------------------------------

--- An array or object the reader is inside.
local record Frame
  object: boolean
  --- What it takes next: "first" just after it opened (a value, or a
  --- key, or its close), "key" after an object's `,`, "colon" after a
  --- key, "value" where a value must come, "after" once one has.
  mut state: string
  --- An array's elements, or an object's members, begun so far.
  mut count: integer
  --- An object's last key.
  mut key?: string
  --- An object's keys, unless duplicate keys are read.
  seen?: mut {string: boolean}
end

--- Where the reader is, for a message, as every message of this module
--- names a place.
local function here(self: TokenReader): string
  return at_pointer(pointer_of(self:steps()))
end

--- Ends the reading with `why`, which every later call returns too; the
--- offset stays where it stopped.
local function stop(self: TokenReader, why: string): nil, string
  self.failed = why
  self.before = self.before + self.at - 1
  self.buf, self.at = "", 1
  return nil, why
end

--- Fails at byte `at` of `buf` with `what`, naming the line, the column
--- and where the reader is.
local function fail_at(self: TokenReader, at: integer, what: string): nil, string
  return stop(self, ("json: %s at line %d, column %d (%s)"):format(what, self.line,
    self.before + at - self.line_start, here(self)))
end

--- Fails at `column` of the line the reader is on, as [`fail_at`] does.
local function fail_on_line(self: TokenReader, column: integer, what: string): nil, string
  return stop(self, ("json: %s at line %d, column %d (%s)"):format(what, self.line, column, here(self)))
end

--- Moves the line count past `text`, which starts at `offset`. A line
--- ends at \n, \r or \r\n, and under `json5` at U+2028 and U+2029 too,
--- as `decode` counts them; `text` may begin or end inside one of those.
local function pass_lines(self: TokenReader, text: string, offset: integer)
  local n = #text
  local i = 1
  while self.lsep > 0 and i <= n do
    local b = text:byte(i)
    if self.lsep == 1 and b == 0x80 then
      self.lsep = 2
      i = i + 1
    elseif self.lsep == 2 and (b == 0xA8 or b == 0xA9) then
      self.lsep = 0
      self.line = self.line + 1
      self.line_start = offset + i
      i = i + 1
    else
      self.lsep = 0
    end
  end
  local pattern = if self.json5 then "[\r\n\226]" else "[\r\n]" end
  local from = i
  while true do
    local j = text:find(pattern, from)
    if j == nil then break end
    local b = text:byte(j)
    if b == 226 then
      if j + 2 <= n then
        local b2, b3 = text:byte(j + 1, j + 2)
        if b2 == 0x80 and (b3 == 0xA8 or b3 == 0xA9) then
          self.line = self.line + 1
          self.line_start = offset + j + 2
          from = j + 3
        else
          from = j + 1
        end
      else
        if j == n then
          self.lsep = 1
        elseif text:byte(j + 1) == 0x80 then
          self.lsep = 2
        end
        break
      end
    else
      local joined = b == 10 and (j > 1 and text:byte(j - 1) == 13 or j == 1 and self.cr)
      if not joined then self.line = self.line + 1 end
      self.line_start = offset + j
      from = j + 1
    end
  end
  if n > 0 then self.cr = text:byte(n) == 13 end
end

--- Passes `n` bytes that end no line: a \n after them starts one of
--- its own, whatever came before them.
local function pass(self: TokenReader, n: integer)
  self.at = self.at + n
  self.cr = false
  self.lsep = 0
end

--- Reads another chunk onto the bytes not yet passed. false and why
--- when the stream failed; true at its end too, `ended` then set. A
--- caller reading a token keeps what it has read of it and passes it
--- first, so only the bytes after `at` are copied.
local function fill(self: TokenReader): boolean, string
  if self.ended then return true, "" end
  local chunk, trouble = self.source:read()
  if chunk == nil then
    self.source_failure = trouble
    local _, why = stop(self, "json: " .. tostring(trouble))
    return false, why
  end
  if chunk == false then
    self.ended = true
    return true, ""
  end
  self.before = self.before + self.at - 1
  self.buf = self.buf:sub(self.at) .. chunk
  self.at = 1
  return true, ""
end

--- The length of the whitespace JSON5 adds to JSON's, other than the
--- ASCII ones, at byte `i` of `s`: the same set `decode` reads; 0 when
--- none starts there.
local function ext_space_len(s: string, i: integer): integer
  local a, b, c = s:byte(i, i + 2)
  if a == 0xC2 then return if b == 0xA0 then 2 else 0 end end
  if a == 0xE2 then
    if b == 0x80 and c ~= nil and ((c >= 0x80 and c <= 0x8A) or c == 0xA8 or c == 0xA9 or c == 0xAF) then
      return 3
    end
    return if (b == 0x81 and c == 0x9F) then 3 else 0 end
  end
  if a == 0xE1 then return if (b == 0x9A and c == 0x80) then 3 else 0 end end
  if a == 0xE3 then return if (b == 0x80 and c == 0x80) then 3 else 0 end end
  if a == 0xEF then return if (b == 0xBB and c == 0xBF) then 3 else 0 end end
  return 0
end

--- Passes the comment at `self.at` -- `//` or `#` to the end of the
--- line, `/*` to `*/` -- reading across chunks, its lines counted, and
--- adds its bytes to `parts` when given. A line comment stops before
--- the line end, which is whitespace; a block comment has its `*/`.
--- Bytes it must see more of to end -- a `*` that may begin `*/`, an
--- E2 or E2 80 that may begin U+2028 -- stay unpassed until the next
--- chunk. false and why when the stream failed or a block comment is
--- unterminated.
local function pass_comment(self: TokenReader, parts?: mut {string}): boolean, string
  --- Passes `n` bytes of the comment.
  local function take(n: integer)
    if n <= 0 then return end
    local text = self.buf:sub(self.at, self.at + n - 1)
    pass_lines(self, text, self.before + self.at - 1)
    self.at = self.at + n
    if parts ~= nil then parts[#parts + 1] = text end
  end
  local block = self.buf:byte(self.at) == 47 and self.buf:byte(self.at + 1) == 42
  take(if self.buf:byte(self.at) == 47 then 2 else 1 end)
  while true do
    local buf, at = self.buf, self.at
    local last = #buf
    local hold = 0
    if block then
      local i = buf:find("*/", at, true)
      if i ~= nil then
        take(i + 2 - at)
        return true, ""
      end
      if not self.ended and last >= at and buf:byte(last) == 42 then hold = 1 end
    else
      -- One pass finds the line end: a U+2028 or U+2029 is searched for
      -- only from where a byte E2 is, so no scan reaches past the end.
      local i: integer?
      local from = at
      while true do
        local k = buf:find(if self.json5 then "[\r\n\226]" else "[\r\n]" end, from)
        if k == nil then break end
        if buf:byte(k) ~= 226 then
          i = k
          break
        end
        local b2, b3 = buf:byte(k + 1, k + 2)
        if b2 == 0x80 and (b3 == 0xA8 or b3 == 0xA9) then
          i = k
          break
        end
        -- The bytes of a U+2028 the buffer ends in are held, below.
        if k == last or (k + 1 == last and b2 == 0x80) then break end
        from = k + 1
      end
      if i ~= nil then
        take(i - at)
        return true, ""
      end
      if self.json5 and not self.ended and last >= at then
        if buf:byte(last) == 0xE2 then
          hold = 1
        elseif last > at and buf:byte(last - 1) == 0xE2 and buf:byte(last) == 0x80 then
          hold = 2
        end
      end
    end
    take(last + 1 - at - hold)
    if self.ended then
      if block then
        local _, why = fail_at(self, self.at, "the text ends inside a comment")
        return false, why
      end
      return true, ""
    end
    local ok, why = fill(self)
    if not ok then return false, why end
  end
end

--- Passes whitespace and, as `json5` and `hash_comments` allow, comments,
--- reading as it must. false and why when the stream failed. At an
--- object's key (`key_start`) JSON5's extra whitespace is not passed
--- unless a comment came before it in the run: yyjson reads it there as
--- the start of an unquoted key.
-- TODO: pass JSON5's whitespace at an object's key too, once yyjson's
-- JSON5 reader accepts it there (a patch under patch/ would do it); the
-- reader refuses it as `decode` does, as an empty key with no `:` after.
local function skip_space(self: TokenReader, key_start: boolean): boolean, string
  local ext_ok = not key_start
  local plain = if self.json5 then "^[ \t\r\n\v\f]+" else "^[ \t\r\n]+" end
  while true do
    local last = run_end(self.buf, plain, self.at)
    if last >= self.at then
      pass_lines(self, self.buf:sub(self.at, last), self.before + self.at - 1)
      self.at = last + 1
    end
    local c = self.buf:byte(self.at)
    -- How many bytes tell whether `c` starts whitespace or a comment.
    local need = 1
    if c ~= nil and self.json5 then
      if c == 47 or c == 0xC2 then
        need = 2
      elseif c == 0xE1 or c == 0xE2 or c == 0xE3 or c == 0xEF then
        need = 3
      end
    end
    if #self.buf - self.at + 1 < need and not self.ended then
      local ok, why = fill(self)
      if not ok then return false, why end
    elseif c == nil then
      return true, ""
    elseif self.json5 and c >= 0x80 then
      local n = ext_space_len(self.buf, self.at)
      if n == 0 or not ext_ok then return true, "" end
      pass_lines(self, self.buf:sub(self.at, self.at + n - 1), self.before + self.at - 1)
      self.at = self.at + n
    elseif (self.json5 and c == 47 and (self.buf:byte(self.at + 1) == 47 or self.buf:byte(self.at + 1) == 42)) or
        (self.hash and c == 35) then
      local ok, why = pass_comment(self)
      if not ok then return false, why end
      ext_ok = true
    else
      return true, ""
    end
  end
end

--- The byte the reader is at, after whitespace and the `,` or `:` its
--- place takes, or nil at the end of the stream; or nil and why.
local function arrive(self: TokenReader): integer?, string
  if self.failed ~= "" then return nil, self.failed end
  local f = self.frames[#self.frames]
  local ok, why = skip_space(self, f ~= nil and f.object and (f.state == "first" or f.state == "key"))
  if not ok then return nil, why end
  if f ~= nil and (f.state == "after" or f.state == "colon") then
    local c = self.buf:byte(self.at)
    local close = if f.object then 125 else 93 end
    if f.state == "colon" then
      if c ~= 58 then
        return fail_at(self, self.at, if c == nil then "the text ends before a key's `:`" else
          "expected `:` after a key" end)
      end
      f.state = "value"
    elseif c == 44 then
      f.state = if f.object then "key" else "value" end
    elseif c == close then
      return c, ""
    else
      local closer = if f.object then "`}`" else "`]`" end
      return fail_at(self, self.at, if c == nil then "the text ends inside an " ..
          (if f.object then "object" else "array" end) else "expected `,` or " .. closer end)
    end
    pass(self, 1)
    ok, why = skip_space(self, f.object and f.state == "key")
    if not ok then return nil, why end
  end
  local c = self.buf:byte(self.at)
  if c == nil and #self.frames > 0 then
    return fail_at(self, self.at, "the text ends inside an " ..
        (if self.frames[#self.frames].object then "object" else "array" end))
  end
  return c, ""
end

--- Whether byte `c` can start an identifier, which JSON5 lets a key be:
--- a letter, `_`, `$`, a `\` that begins an escape, or a byte of a
--- character past ASCII.
local function starts_identifier(c: integer): boolean
  return (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or c == 95 or c == 36 or c == 92 or c >= 128
end

--- The kind of token byte `c` starts where `f` is (nil at the top), or
--- nil when no token starts so. Under `json5`, `n` starting `nan` is a
--- number, which the byte after it, at `self.at + 1`, tells.
local function kind_of(self: TokenReader, c: integer, f: Frame?): Json.TokenKind?
  if c == 123 then return "object" end
  if c == 91 then return "array" end
  if c == 125 then return "end_object" end
  if c == 93 then return "end_array" end
  if f ~= nil and f.object and (f.state == "first" or f.state == "key") then
    if c == 34 or (self.json5 and (c == 39 or starts_identifier(c))) then return "key" end
  end
  if c == 34 or (self.json5 and c == 39) then return "string" end
  if c == 45 or (c >= 48 and c <= 57) then return "number" end
  if self.json5 and (c == 43 or c == 46 or c == 73 or c == 78 or c == 105) then return "number" end
  if c == 116 or c == 102 then return "boolean" end
  if c == 110 then
    local after = self.buf:byte(self.at + 1)
    if self.json5 and (after == 97 or after == 65) then return "number" end
    return "null"
  end
  return nil
end

--- Why a token of `token`'s kind, or one no byte starts (nil), cannot
--- come where `f` is; nil when it can. `json5` lets a close follow a
--- `,`.
local function misplaced(token: Json.TokenKind?, f: Frame?, json5: boolean): string?
  if f == nil then
    if token == nil then return "a byte no JSON token starts with" end
    if token == "end_object" or token == "end_array" then return "a close with nothing open" end
    return nil
  end
  if token == "end_object" or token == "end_array" then
    if (token == "end_object") ~= f.object then return "a close that does not match its open" end
    if f.state == "value" and f.object then return "expected a value" end
    if f.state ~= "first" and f.state ~= "after" and
        not (json5 and (f.state == "key" or f.state == "value")) then
      return "a trailing `,`"
    end
    return nil
  end
  if f.object and (f.state == "first" or f.state == "key") then
    if token ~= "key" then return "expected a key" end
    return nil
  end
  if token == nil then return "expected a value" end
  return nil
end

--- The token at `self.at` made of the bytes `class` matches, read
--- across chunks and passed.
local function token_text(self: TokenReader, class: string): string?, string
  local parts: mut {string} = {}
  local pattern = "^" .. class .. "+"
  while true do
    local last = run_end(self.buf, pattern, self.at)
    parts[#parts + 1] = self.buf:sub(self.at, last)
    pass(self, last + 1 - self.at)
    if self.at <= #self.buf or self.ended then return table.concat(parts), "" end
    local ok, why = fill(self)
    if not ok then return nil, why end
  end
end

--- The string token at `self.at`, quotes and all, read across chunks and
--- passed; a failure is placed at `column`, where it starts.
local function string_text(self: TokenReader, column: integer): string?, string
  local parts: mut {string} = {}
  local start = self.at
  local from = self.at + 1
  local quote = self.buf:byte(self.at)
  local pattern = if quote == 34 then '["\\]' else "['\\]" end
  while true do
    local i = self.buf:find(pattern, from)
    if i ~= nil and self.buf:byte(i) == quote then
      parts[#parts + 1] = self.buf:sub(start, i)
      pass(self, i + 1 - self.at)
      return table.concat(parts), ""
    end
    if i ~= nil and i < #self.buf then
      from = i + 2
    else
      if self.ended then
        self.at = #self.buf + 1
        return fail_on_line(self, column, "a string the text ends inside")
      end
      -- What is read so far is kept, but a `\` the chunk ends with,
      -- which waits for the byte it escapes.
      local kept = if i ~= nil then i - 1 else #self.buf end
      parts[#parts + 1] = self.buf:sub(start, kept)
      self.at = kept + 1
      local ok, why = fill(self)
      if not ok then return nil, why end
      start, from = self.at, self.at
    end
  end
end

--- One scalar token's text, starting at `column`, read as `decode`
--- reads it; a failure is placed where the token is. It names no path:
--- only a key twice or nesting does, which a scalar cannot hold.
local function scalar(self: TokenReader, text: string, column: integer, closer?: string): Json.Value?, string
  local value, err = raw.decode(text, nil, nil, self.json5, self.big, self.lone, nil, false, false,
    self.line, column)
  if err ~= "" and closer ~= nil then
    -- Inside an array or object a token that stops early is followed by
    -- more of the text, not by a second document.
    err = err:gsub("unexpected content after document",
      "unexpected character, expected ',' or '" .. closer .. "'")
  end
  if err ~= "" then return stop(self, "json: " .. err) end
  return value_of(value), ""
end

--- The unquoted key at `self.at`, which JSON5 allows: the bytes of an
--- identifier, to the first that is not one, read across chunks and
--- passed.
local function key_text(self: TokenReader): string?, string
  local parts: mut {string} = {}
  while true do
    local last = run_end(self.buf, "^[%w_$\\]+", self.at)
    if last >= self.at then
      parts[#parts + 1] = self.buf:sub(self.at, last)
      pass(self, last + 1 - self.at)
    end
    local c = self.buf:byte(self.at)
    if c == nil then
      if self.ended then return table.concat(parts), "" end
      local ok, why = fill(self)
      if not ok then return nil, why end
    elseif c >= 0x80 then
      -- Whitespace ends a key, and may be some bytes long.
      local need = if c == 0xC2 then 2 elseif (c == 0xE1 or c == 0xE2 or c == 0xE3 or c == 0xEF) then 3 else 1 end
      if #self.buf - self.at + 1 < need and not self.ended then
        local ok, why = fill(self)
        if not ok then return nil, why end
      elseif ext_space_len(self.buf, self.at) > 0 then
        return table.concat(parts), ""
      else
        parts[#parts + 1] = self.buf:sub(self.at, self.at)
        pass(self, 1)
      end
    else
      return table.concat(parts), ""
    end
  end
end

--- The unquoted key `text`, which starts at `column`, as `decode` reads
--- it: as the one key of an object, whose `{` moves every column
--- one on, so a failure is placed back.
-- TODO: read the key with a binding of its own, once [`raw.decode`] can
-- decode an identifier by itself: this wraps it in an object and moves
-- the column back in the message.
local function key_value(self: TokenReader, text: string, column: integer): Json.Value?, string
  -- JSON5's whitespace where a key starts is an empty key, as yyjson reads it.
  if text == "" then return "", "" end
  local value, err = raw.decode("{" .. text .. ":0}", nil, nil, true, false, self.lone, nil, false,
    false, self.line, column)
  if err ~= "" and self.buf:byte(self.at) == nil then
    -- A key cut short by the text's end (a `\`, an escape, a character)
    -- is refused as the end of the text, not at its own start: read
    -- without the `:0}`.
    local _, cut = raw.decode("{" .. text, nil, nil, true, false, self.lone, nil, false, false,
      self.line, column)
    if cut ~= "" then err = cut end
  end
  if err ~= "" then
    local back = err:gsub("(column )(%d+)", function(label: string, n: string): string
      return label .. tostring(integer_of(n, 10) - 1)
    end, 1)
    return stop(self, "json: " .. back)
  end
  if value is {string: integer} then -- checked: is_on_record
    for key in pairs(value) do
      return key, ""
    end
  end
  return stop(self, "json: an object with no key")
end

--- `v` as a token's value: a string, a number or a boolean, or nil.
local function leaf(v: any): (string | number | boolean)?
  if v is string then return v end
  if v is number then return v end
  if v is boolean then return v end
  return nil
end

--- Opens an array or object, refusing one past the depth limit.
local function open(self: TokenReader, object: boolean): boolean, string
  if #self.frames >= self.max_depth then
    local _, why = fail_at(self, self.at, "JSON nests deeper than " .. String.counted(self.max_depth, "level"))
    return false, why
  end
  self.frames[#self.frames + 1] = { object = object, state = "first", count = 0,
    seen = if (object and not self.duplicate_keys) then {} else nil end }
  pass(self, 1)
  return true, ""
end

--- Whether byte `b`, after a number or a word, ends it: whitespace, `,`,
--- a close, or where a comment or JSON5's whitespace may begin.
local function ends_token(self: TokenReader, b: integer): boolean
  if b == 32 or b == 9 or b == 10 or b == 13 or b == 44 or b == 93 or b == 125 then return true end
  if self.json5 and (b == 11 or b == 12 or b == 47 or b >= 128) then return true end
  return self.hash and b == 35
end

--- Marks a value begun where the reader is.
local function begin_value(self: TokenReader)
  local f = self.frames[#self.frames]
  if f == nil then return end
  if not f.object then f.count = f.count + 1 end
  f.state = "after"
end

--- The text of the array or object at `self.at`, through its close,
--- read across chunks; the reader is past it after, its lines counted.
local function container_text(self: TokenReader): string?, string
  local parts: mut {string} = {}
  local start = self.at
  local from = self.at
  local open_count = 0
  --- Keeps the bytes from `start` up to `last`, counting their lines.
  local function keep(last: integer)
    local piece = self.buf:sub(start, last)
    pass_lines(self, piece, self.before + start - 1)
    parts[#parts + 1] = piece
  end
  local special = "[%[%]{}\"" .. (if self.json5 then "'/" else "" end) .. (if self.hash then "#" else "" end) .. "]"
  while true do
    local i = self.buf:find(special, from)
    if i == nil then
      keep(#self.buf)
      self.at = #self.buf + 1
      if self.ended then
        return fail_at(self, self.at, "the text ends inside an array or object")
      end
      local ok, why = fill(self)
      if not ok then return nil, why end
      start, from = self.at, self.at
    else
      local c = self.buf:byte(i)
      if c == 47 and i == #self.buf and not self.ended then
        -- Whether the `/` begins a comment waits on the byte after it.
        keep(i - 1)
        self.at = i
        local ok, why = fill(self)
        if not ok then return nil, why end
        start, from = self.at, self.at
      elseif (c == 47 and (self.buf:byte(i + 1) == 47 or self.buf:byte(i + 1) == 42)) or c == 35 then
        -- A comment's own brackets and quotes are none of the count.
        keep(i - 1)
        self.at = i
        local ok, why = pass_comment(self, parts)
        if not ok then return nil, why end
        start, from = self.at, self.at
      elseif c == 47 then
        from = i + 1
      elseif c == 34 or c == 39 then
        -- A string's own brackets are none of the count. Reading it
        -- passes it, so the bytes before it are kept first.
        keep(i - 1)
        self.at = i
        local offset = self.before + i - 1
        local text, why = string_text(self, offset - self.line_start + 1)
        if text == nil then return nil, why end
        pass_lines(self, text, offset)
        parts[#parts + 1] = text
        start, from = self.at, self.at
      elseif c == 91 or c == 123 then
        open_count = open_count + 1
        from = i + 1
      else
        open_count = open_count - 1
        from = i + 1
        if open_count == 0 then
          keep(i)
          self.at = i + 1
          return table.concat(parts), ""
        end
      end
    end
  end
end

--- The [`Failure`] for `why`, the reason a reading failed: the source's own
--- when the source failed, else one of the reason. A failure that ends the
--- reading is made once, and every later call returns that one.
local function reading_failure(self: TokenReader, why: string): Failure
  local kept = self.failure
  if kept ~= nil then return kept end
  local made = self.source_failure
  if made == nil then made = Failure.new(why) end
  if self.failed ~= "" then self.failure = made end
  return made
end

local class TokenReader is Json.Reader
  source: Stream.Reader
  max_depth: integer
  duplicate_keys: boolean
  big: boolean
  lone: boolean
  json5: boolean
  hash: boolean
  null_value: Json.Null?
  --- The bytes read and not yet passed, from `at`; `before` is how many
  --- the stream gave ahead of `buf`.
  mut buf: string
  mut at: integer
  mut before: integer
  mut ended: boolean
  mut failed: string
  --- The source's Failure, when it failed.
  mut source_failure: Failure?
  --- The Failure the reader returns for `failed`, once it has made it.
  mut failure: Failure?
  --- The line the reader is on, and the offset its first byte has.
  mut line: integer
  mut line_start: integer
  --- Whether the last byte passed was a \r, which a \n after it joins.
  mut cr: boolean
  --- How much of a U+2028 or U+2029 (E2 80 A8 or A9) the bytes passed
  --- last ended with: 1 after E2, 2 after E2 80, else 0. Under `json5`
  --- a chunk may end inside one.
  mut lsep: integer
  frames: mut {Frame}

  function steps(self): Json.Steps
    local steps: mut {string | integer} = {}
    for _, f in ipairs(self.frames) do
      if f.object then
        local key = f.key
        if key ~= nil then steps[#steps + 1] = key end
      elseif f.count > 0 then
        steps[#steps + 1] = f.count
      end
    end
    return steps
  end

  function offset(self): integer
    return self.before + self.at - 1
  end

  function peek_text(self): Json.TokenKind?, string
    local c, why = arrive(self)
    if c == nil then return nil, why end
    local f = self.frames[#self.frames]
    while self.json5 and c == 110 and self.at == #self.buf and not self.ended do
      -- `n` is `null` or `nan`: the byte after it says which.
      local ok, trouble = fill(self)
      if not ok then return nil, trouble end
    end
    local token = kind_of(self, c, f)
    local wrong = misplaced(token, f, self.json5)
    if wrong ~= nil then return fail_at(self, self.at, wrong) end
    if token == nil then return fail_at(self, self.at, "a byte no JSON token starts with") end
    return token, ""
  end

  function next_text(self): Json.Token?, string
    local token, why = self:peek_text()
    if token == nil then return nil, why end
    local f = self.frames[#self.frames]
    -- Reading the token may read more of the stream, which moves `at`:
    -- where it starts is kept as its column.
    local column = self.before + self.at - self.line_start
    if token == "object" or token == "array" then
      begin_value(self)
      local ok, trouble = open(self, token == "object")
      if not ok then return nil, trouble end
      return { kind = token }, ""
    end
    if token == "end_object" or token == "end_array" then
      self.frames[#self.frames] = nil
      pass(self, 1)
      return { kind = token }, ""
    end
    local start = self.before + self.at - 1
    if token == "key" then
      -- [`kind_of`] returns "key" only inside an object, so a frame is open.
      local frame = Array.at(self.frames, #self.frames)
      local bare = self.buf:byte(self.at) ~= 34 and self.buf:byte(self.at) ~= 39
      local text: string?
      local trouble: string
      if bare then
        text, trouble = key_text(self)
      else
        text, trouble = string_text(self, column)
      end
      if text == nil then return nil, trouble end
      local key: Json.Value?
      local err: string
      if bare then
        key, err = key_value(self, text, column)
      else
        key, err = scalar(self, text, column)
      end
      if err ~= "" then return nil, err end
      if not (key is string) then
        return fail_on_line(self, column, "a key that is not a string")
      end
      frame.key = key
      local seen = frame.seen
      if seen ~= nil then
        if seen[key] == true then return fail_on_line(self, column, "duplicate key") end
        seen[key] = true
      end
      if self.json5 then pass_lines(self, text, start) end
      frame.count = frame.count + 1
      frame.state = "colon"
      return { kind = "key", value = key }, ""
    end
    begin_value(self)
    local text: string?
    local trouble: string
    if token == "string" then
      text, trouble = string_text(self, column)
    else
      local class = "%a"
      if token == "number" then class = if self.json5 then "[%w+%-.]" else "[-+.%deE]" end end
      text, trouble = token_text(self, class)
      if text ~= nil then
        -- A number or a word runs to the next byte that is not one of
        -- its own; the byte must end it, so `1true` is no two values.
        local after = self.buf:byte(self.at)
        if after ~= nil and not ends_token(self, after) then
          return fail_at(self, self.at, "expected whitespace, `,` or a close after a " ..
              (if token == "number" then "number" else "word" end))
        end
      end
    end
    if text == nil then return nil, trouble end
    local value: Json.Value?
    if token == "boolean" or token == "null" then
      if text ~= "true" and text ~= "false" and text ~= "null" then
        return fail_on_line(self, column, "a word JSON has no literal for")
      end
      token = if text == "null" then "null" else "boolean" end
      value = text == "true"
      if token == "null" then value = nil end
    else
      local err: string
      -- A number is read with the byte that ends it, as in the text: a
      -- truncated one is then refused where it starts, as `decode` does,
      -- and at the text's end where the text ends.
      local ended = token == "string" or self.buf:byte(self.at) == nil
      local closer: string?
      if f ~= nil then closer = if f.object then "}" else "]" end end
      value, err = scalar(self, if ended then text else text .. " " end, column, closer)
      if err ~= "" then return nil, err end
      if token == "string" and self.json5 then pass_lines(self, text, start) end
    end
    return { kind = token, value = leaf(value) }, ""
  end

  function value_text(self): Json.Value?, string
    local token, why = self:peek_text()
    if token == nil then
      if why ~= "" then return nil, why end
      return stop(self, "json: no value: the stream has ended")
    end
    if token == "key" or token == "end_object" or token == "end_array" then
      return fail_at(self, self.at, "expected a value")
    end
    if token ~= "object" and token ~= "array" then
      local read, trouble = self:next_text()
      if read == nil then return nil, trouble end
      if token == "null" then return Json.null, "" end
      return read.value, ""
    end
    begin_value(self)
    if #self.frames >= self.max_depth then
      return fail_at(self, self.at, "JSON nests deeper than " .. String.counted(self.max_depth, "level"))
    end
    local path = pointer_of(self:steps())
    local line, column = self.line, self.before + self.at - self.line_start
    local text, trouble = container_text(self)
    if text == nil then return nil, trouble end
    local value, err = raw.decode(text, self.null_value, self.max_depth, self.json5,
      self.big, self.lone, nil, self.hash, self.duplicate_keys, line, column, path, #self.frames)
    if err ~= "" then return stop(self, "json: " .. err) end
    return value_of(value), ""
  end

  function peek(self): (Json.TokenKind | false) | (nil, Failure)
    local token, why = self:peek_text()
    if token ~= nil then return token end
    if why == "" then return false end
    return nil, reading_failure(self, why)
  end

  function next(self): (Json.Token | false) | (nil, Failure)
    local token, why = self:next_text()
    if token ~= nil then return token end
    if why == "" then return false end
    return nil, reading_failure(self, why)
  end

  function value(self): (Json.Value) | (nil, Failure)
    local got, why = self:value_text()
    if got ~= nil then return got end
    return nil, reading_failure(self, why)
  end
end

--- A reader of the JSON text `source` gives, a token at a time, holding
--- the token it is reading -- or, for `value`, the one value -- and,
--- unless `duplicate_keys`, the keys of each object it is inside, to
--- refuse one twice. The text may hold any number of values one after
--- another, as a log of them does; a number or a literal must be ended
--- by whitespace, a `,` or a close, so `1true` is refused rather than
--- read as two. `next` returns false once it has read past the last whole
--- one. A failure of `source` fails the reader; a `source` that raises
--- raises through it. It reads RFC 8259 JSON, or JSON5 under `json5`,
--- with `#` line comments under `hash_comments`, and refuses what
--- `decode` refuses under the same options: a key twice in an object
--- (unless `duplicate_keys`), nesting past `max_depth`. Under `json5` a
--- comment, JSON5's whitespace and a trailing `,` come where `decode`
--- reads them, and a token is what `decode` reads of its text: `'a'`,
--- `\x41`, `0x1F`, `+.5` and `-Infinity` are as they are in a decoded
--- text, and an unquoted key is a "key". A line is counted as `decode`
--- counts it under the options: a U+2028 or U+2029 ends one only in
--- JSON5. A failure names
--- the line, the column and, by its JSON Pointer, the place where the
--- text stopped being JSON.
---
---     local Stream = require("cosmic.stream")
---     local r = Json.reader(Stream.from_string('{"rows": [{"id": 1}, {"id": 2}]}'))
---     local function token(): Json.Token
---       local t, why = r:next()
---       if t == nil then error(tostring(why)) end
---       if t == false then error("the text ended") end
---       return t
---     end
---     assert(token().kind == "object" and token().value == "rows")
---     assert(token().kind == "array")
---     local ids: {integer} = {}
---     while r:peek() == "object" do
---       local row, why = r:value()
---       if row == nil then error(tostring(why)) end
---       ids[#ids + 1] = (row as {string: integer}).id
---     end
---     assert(#ids == 2 and token().kind == "end_array")
function Json.reader(source: Stream.Reader, opts?: Json.ReaderOptions): Json.Reader
  local o: Json.ReaderOptions = opts or {}
  local depth = o.max_depth or Json.default_depth
  if math.type(depth) ~= "integer" or depth < 1 or depth > Json.depth_limit then
    error(("json: max_depth must be an integer from 1 to %d"):format(Json.depth_limit), 2)
  end
  local r: TokenReader = { source = source, max_depth = depth,
    duplicate_keys = o.duplicate_keys == true, big = o.big_numbers_as_strings == true,
    lone = o.lone_surrogates == true, json5 = o.json5 == true, hash = o.hash_comments == true,
    null_value = o.null_value, buf = "", at = 1, before = 0, ended = false, failed = "", source_failure = nil, failure = nil,
    line = 1, line_start = 0, cr = false, lsep = 0, frames = {} }
  return r
end

return Json
