--- Worked examples for `cosmic.json`, shown by `cosmic docs` and run by
--- `cosmic test`.

local Json = require("cosmic.json")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")

local Example = {} -- checked: literal_needs_type

--- Read an object from outside: [`decode_object`] checks the outermost
--- shape, and `is` narrows each field before it is trusted.
function Example.decode_object()
  local config, err = Json.decode_object('{"name": "cosmic", "retries": 3}')
  assert(config ~= nil, err)
  local name = config["name"]
  local retries = config["retries"]
  assert(name is string and name == "cosmic")
  assert(retries is integer and retries == 3)
end

--- Read an object from outside as a record of your own: [`cosmic.shape`]
--- checks the decoded value against the record's declaration once, and
--- every read after it is typed, with no `as`. A field of the wrong type
--- is refused by its path rather than failing later, wherever it is used.
function Example.decode()
  local record Job
    cmd: {string}
    timeout: integer?
  end
  local JOB <const> = Shape.record_of("Job")
  local value, err = Json.decode('{"cmd": ["make", "all"], "timeout": 30}')
  assert(err == nil, err)
  local job, why = JOB:into(value)
  assert(job ~= nil, why)
  print(job.cmd[1], job.timeout)
  assert(job.cmd[2] == "all" and job.timeout == 30)
  local got1, why1 = Json.decode('{"cmd": "make all"}')
  assert(got1 ~= nil, tostring(why1))
  local _, bad = JOB:into(got1)
  print(bad)
  assert(bad == 'Job: $.cmd: want list, got string', bad)
end

--- Test the value: `null` is a document too, and it decodes to
--- [`Json.null`], so nil comes back only for a refusal.
function Example.decode_failure()
  local value, err = Json.decode("null")
  assert(rawequal(value, Json.null) and err == nil)
  local bad, why = Json.decode('{"a": 1,}')
  assert(bad == nil)
  print(why)
end

--- The same value always encodes to the same text: keys in byte order.
function Example.encode()
  local text = assert(Json.encode({ name = "cosmic", tags = { "lua", "teal" } }))
  print(text)
  assert(text == '{"name":"cosmic","tags":["lua","teal"]}')
end

--- Laid out one member to a line.
function Example.encode_expanded()
  local text = assert(Json.encode({ b = { 1, 2 }, a = true }, { layout = "expanded" }))
  print(text)
end

--- Laid out for a person to read, as FracturedJson lays it out: what fits
--- on a line is on one, and rows that are alike line up in columns.
function Example.encode_fractured()
  local points = Json.array({
    { name = "origin", x = 0, y = 0 },
    { name = "far", x = 120.5, y = -3 },
  })
  local text = assert(Json.encode({ points = points, tags = { "a", "b" } }, { layout = "fractured", width = 50 }))
  print(text)
  assert(text == [[
{
  "points": [
    {"name": "origin", "x":   0  , "y":  0},
    {"name": "far",    "x": 120.5, "y": -3}
  ],
  "tags"  : ["a", "b"]
}]])
end

--- ASCII only, for a place that cannot carry UTF-8, such as an HTTP
--- header: every other character becomes a `\uXXXX` escape, and decoding
--- gives the original back.
function Example.encode_ascii()
  local text = assert(Json.encode({ greeting = "caf\xc3\xa9 \xf0\x9f\x98\x80" }, { ascii = true }))
  print(text)
  assert(text == '{"greeting":"caf\\u00e9 \\ud83d\\ude00"}')
  local back = assert(Json.decode_object(text))
  assert(back["greeting"] == "caf\xc3\xa9 \xf0\x9f\x98\x80")
end

--- Keep a document's nulls and empty arrays through a round trip.
function Example.null_value()
  local text = '{"note": null, "tags": []}'
  local value, _ = Json.decode(text, { null_value = Json.null })
  assert(assert(Json.encode_any(value)) == text:gsub(" ", ""))
  local plain, _ = Json.decode_object(text)
  assert(plain ~= nil and plain["note"] == nil)
  assert(assert(Json.encode_any(plain)) == '{"tags":[]}')
end

--- An empty table encodes as an object unless it is marked an array.
function Example.array()
  local empty: {string: string} = {}
  assert(assert(Json.encode(empty)) == "{}")
  assert(assert(Json.encode(Json.array())) == "[]")
end

--- Explore a document whose shape is not known: [`decode_object`] checks
--- the outermost value, and a [`cosmic.shape`] spec checks what a key
--- holds before a loop reads it, so `pairs` and `ipairs` need no cast.
function Example.explore()
  local doc = assert(Json.decode_object('{"rows": [{"id": "a", "n": 1}, {"id": "b"}], "ok": true}'))
  assert(Json.is_array(doc["rows"]))
  local rows, why = Shape.into(doc["rows"], Shape.list(Shape.map(Shape.any)))
  assert(rows ~= nil, why)
  assert(rows[3] == nil)
  for _, row in ipairs(rows) do
    for key in pairs(row) do
      print(key)
    end
  end
end

--- JSON Lines (NDJSON): one value to a line, as logs and CLI tools
--- write it.
function Example.decode_lines()
  local events, err = Json.decode_lines('{"level": "info"}\n{"level": "warn"}\n')
  assert(events ~= nil, err)
  assert(#events == 2)
  for _, event in ipairs(events) do
    print(assert(Json.encode_any(event)))
  end
end

--- JSON Lines read from a stream a value at a time, in bounded memory
--- however long it runs -- here a string, as well as a file
--- (`Stream.open(path)`), a child's output or an HTTP response --
--- and written back a line at a time to any Writer.
function Example.lines()
  local reader = Stream.from_string('{"level":"info"}\n\n{"level":"warn"}\n')
  local lines = Stream.lines(reader)
  local out = Stream.collect()
  for line in lines:each() do
    if line:find("%S") then
      local record = assert(Json.decode_object(line))
      if record["level"] == "warn" then
        assert(out:write(assert(Json.encode_any(record)) .. "\n"))
      end
    end
  end
  assert(lines:failure() == "", lines:failure())
  print(out:result())
  assert(out:result() == '{"level":"warn"}\n')
end

--- A value that cannot be encoded is named by where it is. A function is
--- refused where it is written, but a NaN is a number, so it is found when
--- [`Json.encode`] runs.
function Example.encode_failure()
  local _, why = Json.encode({ users = { { name = "ada", score = 3 }, { name = "bob", score = 0 / 0 } } })
  print(why)
  assert(tostring(why) == "json: cannot encode NaN at pointer \"/users/1/score\"")
end

--- Read a list from outside: [`decode_array`] checks the outermost shape.
function Example.decode_array()
  local tags, err = Json.decode_array('["lua", "teal"]')
  assert(tags ~= nil, err)
  print(#tags, tags[1])
  assert(#tags == 2 and tags[1] == "lua")
  local _, why = Json.decode_array('{"tags": []}')
  print(why)
  assert(tostring(why) == "json: expected a JSON array, got object", why)
end

--- Nesting is bounded: [`max_depth`] is [`Json.default_depth`] unless
--- given, and may be raised as far as [`Json.depth_limit`].
function Example.max_depth()
  local deep = string.rep("[", 100) .. string.rep("]", 100)
  local refused, why = Json.decode(deep)
  print(Json.default_depth, why)
  assert(refused == nil, why)
  local value, err = Json.decode(deep, { max_depth = Json.depth_limit })
  assert(value ~= nil, err)
  print(Json.depth_limit)
end

--- Read YAML without a YAML parser: a GitHub workflow written in YAML's
--- flow style, kept to the subset JSON5 with `#` comments shares with
--- it -- double-quoted strings, a space after each `:` and before each
--- `#`, keys such as `on` that YAML reads as booleans quoted -- reads
--- with `json5` and `hash_comments`, and GitHub reads the same text as
--- YAML. internal/build/workflows_test.tl holds the tree's own workflows to that
--- subset.
function Example.yaml_flow_style()
  local workflow = [[
# Runs on every push.
{
  name: "ci",
  "on": {push: {}},
  jobs: {
    test: {
      "runs-on": "ubuntu-24.04", # a hosted runner
      steps: [
        {run: "make test"},
      ],
    },
  },
}
]]
  local ci, err = Json.decode_object(workflow, { json5 = true, hash_comments = true })
  assert(ci ~= nil, err)
  local jobs, why = Shape.into(ci["jobs"], Shape.map(Shape.map(Shape.any)))
  assert(jobs ~= nil, why)
  local test = assert(jobs["test"])
  print(ci["name"], test["runs-on"])
  assert(ci["name"] == "ci" and test["runs-on"] == "ubuntu-24.04")
end

--- How a table encodes: a marked or consecutive-keyed table is an array,
--- string keys make an object, and a table that is neither is named for
--- what is wrong with it.
function Example.layout()
  assert(Json.layout(Json.array()) == "array")
  assert(Json.layout({ 1, 2, 3 }) == "array")
  assert(Json.layout({ name = "cosmic" }) == "object")
  assert(Json.layout({ [1] = "a", [3] = "c" }) == "hole")
  assert(Json.layout({ 1, name = "cosmic" }) == "mixed")
end

--- Handle text as text: [`Json.check`] says whether it would decode,
--- [`Json.format`] lays it out again keeping its order and its numbers,
--- and [`Json.canonical`] gives the one text RFC 8785 makes of it, to hash.
function Example.text_as_text()
  local text = '{"b": 1.50, "a": [1, 2]}'
  assert(Json.check(text))
  print(assert(Json.format(text, { layout = "expanded" })))
  local canonical = assert(Json.canonical(text))
  assert(canonical == '{"a":[1,2],"b":1.5}')
  assert(assert(Json.canonical('{"a": [1.0, 2e0], "b": 15e-1}')) == canonical, "the same value, the same text")
end

--- One place, three spellings: Lua steps count from 1, a JSON Pointer
--- and a JSONPath query from 0. [`Json.get`] follows steps;
--- [`Json.select`] runs a query that can match many values.
function Example.paths()
  local doc = assert(Json.decode_object('{"users": [{"name": "ada"}, {"name": "bob"}]}'))
  local steps: Json.Steps = { "users", 2, "name" }
  local got2, why2 = Json.get(doc, steps)
  assert(got2 ~= nil, tostring(why2))
  assert(got2 == "bob")
  assert(assert(Json.pointer(steps)) == "/users/1/name")
  assert(assert(Json.path(steps)) == "$['users'][1]['name']")
  local back = assert(Json.from_pointer(doc, "/users/1/name"))
  local got3, why3 = Json.get(doc, back)
  assert(got3 ~= nil, tostring(why3))
  assert(got3 == "bob")
  local last = assert(Json.from_path("$.users[-1].name"))
  local got4, why4 = Json.get(doc, last)
  assert(got4 ~= nil, tostring(why4))
  assert(got4 == "bob", "a negative index counts from the end")
  local names = assert(Json.select(doc, (assert(Json.query("$.users[*].name")))))
  for _, found in ipairs(names) do
    print(assert(Json.pointer(found.steps)), found.value)
  end
end

--- Lay a few settings over configuration read from a file: each
--- [`Json.set`] returns a new value with one place changed, and
--- [`Json.remove`] one without it. Nothing is changed in place, so the
--- defaults stay as they were read.
function Example.set()
  local defaults = assert(Json.decode_object('{"server": {"port": 80, "hosts": ["a"]}, "debug": true}'))
  -- A value that is there may be `false`, which `assert` would raise for: each step says it is not nil.
  local config, trouble = Json.set(defaults, { "server", "port" }, 8080)
  assert(config ~= nil, trouble)
  config, trouble = Json.set(config, { "server", "hosts", 2 }, "b")
  assert(config ~= nil, trouble)
  config, trouble = Json.remove(config, { "debug" })
  assert(config ~= nil, trouble)
  local text = assert(Json.encode(config))
  print(text)
  assert(text == '{"server":{"hosts":["a","b"],"port":8080}}')
  local got5, why5 = Json.get(defaults, { "server", "port" })
  assert(got5 ~= nil, tostring(why5))
  assert(got5 == 80)
  local _, why = Json.set(defaults, { "client", "port" }, 1)
  print(why)
end

--- Compare two documents: [`Json.diff`] lists where they differ, each by
--- JSON Pointer, ignoring member order and the difference between `1` and
--- `1.0`. An empty list means equal, so a test asserts on the list.
function Example.diff()
  local expected = assert(Json.decode_object('{"id": 7, "tags": ["a"], "owner": {"name": "ada"}}'))
  local found = assert(Json.decode_object('{"owner": {"name": "bob"}, "tags": ["a", "b"], "id": 7.0}'))
  local want, want_trouble = Json.to_value(expected)
  local got, got_trouble = Json.to_value(found)
  assert(want ~= nil and got ~= nil, tostring(want_trouble) .. tostring(got_trouble))
  local differences = Json.diff(want, got)
  for _, difference in ipairs(differences) do
    print(difference.path, if difference.want == nil then "nothing" else assert(Json.encode_any(difference.want)) end, assert(Json.encode_any(difference.got)))
  end
  assert(#differences == 2 and differences[1].path == "/owner/name" and differences[2].path == "/tags/1")
  assert(#Json.diff(want, want) == 0)
end

--- Read a document too large to hold whole a token at a time, and
--- decode only the parts wanted: here each row of a long array.
function Example.reader()
  local r = Json.reader(Stream.from_string('{"rows": [{"id": 1}, {"id": 2}], "total": 2}'))
  -- The next token; false at the end, nil and a Failure when the text is no JSON.
  local function token(): Json.Token
    local t, why = r:next()
    if t == nil then error(tostring(why)) end
    if t == false then error("the text ended early") end
    return t
  end
  assert(token().kind == "object")
  local key = token()
  assert(key.kind == "key" and key.value == "rows")
  assert(token().kind == "array")
  local ids: mut {integer} = {}
  local ROW <const> = Shape.map(Shape.any)
  while true do
    local kind, trouble = r:peek()
    if kind == nil then error(tostring(trouble)) end
    if kind ~= "object" then break end
    local value, err = r:value()
    if value == nil then error(tostring(err)) end
    local row, why = Shape.into(value, ROW)
    assert(row ~= nil, why)
    local id = row["id"]
    assert(id is integer)
    ids[#ids + 1] = id
  end
  print(assert(Json.path(r:steps())), #ids)
  assert(#ids == 2)
end

return Example -- checked: export_not_declared
