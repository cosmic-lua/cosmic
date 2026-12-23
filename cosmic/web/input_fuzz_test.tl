--- Fuzz properties for the form binder, which reads text a client chose:
--- binding never raises, and what it returns is either a value the spec
--- accepts or a refusal that lists its errors; a Content-Type header of
--- any bytes parses to something total.

local Fuzz = require("cosmic.fuzz")
local Input = require("cosmic.web.input")
local Shape = require("cosmic.shape")
local Nodes = require("internal.build.shape_nodes")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Types = require("cosmic.web.types")
local Web = require("cosmic.web")
local Url = require("cosmic.url")

local record Inner
  city: string
  zip: integer?
end
--- A record node read as a map of untrusted values, which is all a hand-written record says of its type.
local function dynamic(node: Shape.Node): Shape.Spec<{string:any}>
  return Nodes.loose(node)
end

local SPECS <const>: {Shape.Spec<{string:any}>} = {
  dynamic(Nodes.record({
    name = Nodes.string, age = Nodes.integer, score = Nodes.number, on = Nodes.boolean,
    color = Nodes.one_of("red", "green"), nick = Nodes.optional(Nodes.string),
    limit = Nodes.optional(Nodes.integer), tags = Nodes.list(Nodes.string), nums = Nodes.list(Nodes.integer),
    inner = Nodes.record({ city = Nodes.string, zip = Nodes.optional(Nodes.integer) }),
    maybe = Nodes.optional(Nodes.record({ city = Nodes.string, zip = Nodes.optional(Nodes.integer) })),
  })),
  dynamic(Nodes.strict_record({ a = Nodes.optional(Nodes.boolean), b = Nodes.optional(Nodes.number),
    c = Nodes.optional(Nodes.list(Nodes.one_of(1, 2.5, true, "x"))) })),
  dynamic(Nodes.record({ id = Nodes.integer, kind = Nodes.one_of("a", "b"), live = Nodes.boolean })),
}

local NAMES <const>: {{string}} = {
  { "name", "age", "score", "on", "color", "nick", "limit", "tags", "nums", "inner.city", "inner.zip",
    "maybe.city", "maybe.zip", "inner", "is_admin", "csrf_token", "tags.0", "", ".", "a.b.c.d.e" },
  { "a", "b", "c", "d", "csrf_token", "c.0" },
  { "id", "kind", "live", "other" },
}

local VALUES <const>: {string} = { "", "0", "1", "-1", "42", " 7 ", "+5", "1.5", "1e3", "1e999", ".5", "1.", "x",
  "true", "false", "on", "off", "yes", "no", "TRUE", "red", "green", "a", "b", "2.5",
  "9223372036854775807", "9223372036854775808", "-9223372036854775808", "99999999999999999999",
  "0x10", "inf", "nan", "a\0b", "\xff", "é" }

local function gen_pairs(src: Fuzz.Source): string
  local which = src:int(1, #SPECS)
  local fields: mut {string} = { tostring(which) }
  while Fuzz.more(src, #fields // 2, 12) do
    local candidates = assert(NAMES[which], "NAMES holds a list for each spec")
    local name = if src:int(0, 9) == 0 then Fuzz.bytes(src, 6) else Fuzz.pick(src, candidates) end
    local value = if src:int(0, 5) == 0 then Fuzz.bytes(src, 8) else Fuzz.pick(src, VALUES) end
    fields[#fields + 1] = name
    fields[#fields + 1] = value
  end
  return Fuzz.pack(fields)
end

local KNOWN_CODES <const>: {string:boolean} = { required = true, integer = true, number = true, boolean = true,
  one_of = true, type = true, unknown = true, repeated = true }

local function fuzz_binding_never_raises_and_answers_a_value_or_every_error(): Fuzz.Target
  return Fuzz.target({
    name = "web form binder",
    gen = gen_pairs,
    requires = { "bound", "invalid", "many_errors" },
    shares = { bound = 0.02, invalid = 0.2 },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local which = math.tointeger(tonumber(fields[1])) or 1
      local spec = SPECS[which]
      if spec == nil then return false, "the input names no spec: " .. tostring(which) end
      local q: Url.Query = { pairs = {}, by_name = {} }
      for i = 2, #fields - 1, 2 do
        local name = assert(fields[i], "the loop stays inside the fields")
        local value = assert(fields[i + 1], "the loop stays inside the fields")
        q.pairs[#q.pairs + 1] = { name = name, value = value }
        if q.by_name[name] == nil then q.by_name[name] = {} end
        local list = assert(q.by_name[name])
        list[#list + 1] = value
      end
      local ok, r = pcall(function(): Types.Parsed<{string:any}>
        return Input.bind_strings(q, spec, { secret = { "name" }, repeated = if which == 2 then "error" else nil end })
      end)
      if not ok then return false, "raised: " .. tostring(r) end
      local invalid = r.invalid
      if invalid == nil then
        local r_value = r.value
        if r_value == nil then return false, "neither a value nor a refusal" end
        local again, why = Shape.into(r_value, spec)
        if again == nil then return false, "the value fails its own spec: " .. tostring(why) end
        Fuzz.label("bound")
        return true, ""
      end
      local bad = invalid
      if r.value ~= nil then return false, "both a value and a refusal" end
      if bad.status ~= 422 or #bad.errors == 0 or bad.message == "" then
        return false, ("a refusal of status %d with %d errors"):format(bad.status, #bad.errors)
      end
      for _, e in ipairs(bad.errors) do
        if e.source ~= "form" or e.message == "" or KNOWN_CODES[e.code] ~= true or e.pointer ~= nil then
          return false, ("a bad error: %s/%s/%s"):format(e.source, e.field, e.code)
        end
      end
      if assert(bad.submitted).by_name["name"] ~= nil then return false, "a secret was kept" end
      Fuzz.label("invalid")
      if #bad.errors > 2 then Fuzz.label("many_errors") end
      return true, ""
    end,
  })
end

local function fuzz_a_content_type_of_any_bytes_parses(): Fuzz.Target
  local HEADS <const>: {string} = { "application/json", "multipart/form-data; boundary=", "text/plain;charset=",
    'a/b; c="', "a/b;;;", ";", "", "a/b; c=d; e=\"f\\", "\"", "a/b ; c = d" }
  return Fuzz.target({
    name = "web media type",
    gen = function(src: Fuzz.Source): string
      if src:int(0, 2) == 0 then return Fuzz.bytes(src, 24) end
      return Fuzz.mutate(src, Fuzz.pick(src, HEADS), 4)
    end,
    requires = { "typed", "empty" },
    shares = { typed = 0.1 },
    check = function(input: string): boolean, string
      local req = { headers = { ["content-type"] = input } } as Types.Request -- checked: cast_refused
      local ok, m = pcall(Input.media_type, req)
      if not ok then return false, "raised: " .. tostring(m) end
      if m.essence ~= m.essence:lower() then return false, "essence not lowercase" end -- checked: any_use*2
      for name in pairs(m.params) do -- checked: any_use
        if name ~= name:lower() then return false, "parameter name not lowercase" end
      end
      Fuzz.label(if m.essence:find("/", 1, true) then "typed" else "empty" end) -- checked: any_use
      return true, ""
    end,
  })
end

local record Doc
  title: string
  qty: integer
  tags: {string}?
  address: Inner?
end
local DOC <const> = Shape.record_of("Doc")

local function fuzz_json_refusals_point_at_the_field_they_name(): Fuzz.Target
  local TEXTS <const>: {string} = { '{"title":"t","qty":1}', '{"qty":"x"}', '{"title":null}', "[]", "null", '"s"',
    '{"title":1,"qty":1.5,"tags":[1]}', '{"address":{"city":3}}', "{", "", '{"tags":{"a":1}}',
    '{"title":"t","qty":1,"address":{"city":"c","zip":"z"}}' }
  local last: Types.Parsed<Doc>? = nil
  local app = Web.app{ routes = { Web.post("/x", function(req: Web.Request): Web.Response
    last = Input.json_into(req, DOC)
    return Web.empty()
  end) }, sink = { line = function(_self: Web.Sink, _text: string) end } }
  return Fuzz.target({
    name = "web json pointer",
    gen = function(src: Fuzz.Source): string
      return Fuzz.mutate(src, Fuzz.pick(src, TEXTS), 3)
    end,
    requires = { "bound", "pointed", "unreadable" },
    shares = { pointed = 0.1 },
    check = function(input: string): boolean, string
      last = nil
      local raw: Server.Request = { gone = function(): boolean return false end,
        wait_gone = function(_?: integer): boolean return false end, method = "POST", target = "/x", path = "/x", query = "", version = "HTTP/1.1",
        headers = { host = "x", ["content-type"] = "application/json" }, body = Stream.from_string(input),
        length = #input }
      local res = app.handle(raw)
      if res.status ~= 204 then return false, "the handler faulted: " .. tostring(res.status) end
      local parsed = last
      if parsed == nil then return false, "the handler parsed nothing" end
      local invalid = parsed.invalid
      if invalid == nil then
        if parsed.value == nil then return false, "neither a value nor a refusal" end
        Fuzz.label("bound")
        return true, ""
      end
      local bad = invalid
      if bad.status ~= 400 and bad.status ~= 422 then
        return false, "status " .. tostring(bad.status)
      end
      if #bad.errors == 0 or (bad.status == 400 and #bad.errors ~= 1) then
        return false, "errors"
      end
      for _, e in ipairs(bad.errors) do
        if e.message == "" or e.source ~= "body" then return false, "a bad error" end
        if bad.status == 400 then
          Fuzz.label("unreadable")
          return true, ""
        end
        local pointer = e.pointer
        if pointer == nil then return false, "a JSON refusal without a pointer" end
        if pointer ~= "" and "/" .. e.field:gsub("%.", "/") ~= pointer then
          return false, ("field %q is not pointer %q"):format(e.field, pointer)
        end
        if pointer == "" and e.field ~= "" then return false, "a field beside the root pointer" end
      end
      Fuzz.label("pointed")
      return true, ""
    end,
  })
end
