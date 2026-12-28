--- Typed routes: a route whose path parameters, query and body are named by
--- [`cosmic.shape`] specs, so its handler is given checked records and
--- input that fails them is refused before it runs. The route is erased to
--- the plain [`Web.Route`]: its handler closes over the binding.

local Json = require("cosmic.json")
local Response = require("cosmic.web.response")
local Shape = require("cosmic.shape")
local Types = require("cosmic.web.types")

local record Typed
  --- The spec of an absent slot: see [`Web.NONE`].
  NONE: Shape.Typed<Types.None>
  --- The body slot of a route that reads none: see [`Web.no_body`].
  no_body: Types.Body<Types.None>
end

--- The spec of an absent slot: a record with no fields.
local NONE <const>: Shape.Typed<Types.None> = Shape.record_of("cosmic.web.types.None")

--- The body slot of a route that reads none.
local NO_BODY <const>: Types.Body<Types.None> = { kind = "none", typed = NONE }

Typed.NONE = NONE
Typed.no_body = NO_BODY

--- What a handler is given for a slot the route does not read: the empty
--- [`Web.None`] its spec builds from no fields.
local function absent<T is Some>(spec: Shape.Typed<T>): T
  local empty: {string: string} = {}
  return (must(spec:into(empty)))
end

--- The methods whose request may carry a body.
local BODY_METHODS <const>: {string:boolean} = { POST = true, PUT = true, PATCH = true, DELETE = true }

--- See [`Web.json_body`].
function Typed.json_body<B is Some>(t: Shape.Typed<B>): Types.Body<B>
  return { kind = "json", typed = t }
end

--- See [`Web.form_body`].
function Typed.form_body<B is Some>(t: Shape.Typed<B>): Types.Body<B>
  return { kind = "form", typed = t }
end

--- See [`Web.multipart_body`].
-- TODO: bind a file part into the record, as `Input.upload` in input.md
-- section 4 has it, once cosmic.shape can carry a marker kind a
-- `record_of` field may name; until then a handler reads the files from
-- `Input.multipart(req)`.
function Typed.multipart_body<B is Some>(t: Shape.Typed<B>): Types.Body<B>
  return { kind = "multipart", typed = t }
end

--- See [`Web.input`].
function Typed.input<P is Some, Q is Some, B is Some>(path: Shape.Typed<P>, query: Shape.Typed<Q>, body: Types.Body<B>): Types.Input<P,Q,B>
  return { path = path, query = query, body = body }
end

--- The names of the parameters in `pattern`, in order.
local function param_names(pattern: string): {string}
  local names: mut {string} = {}
  for segment in pattern:gmatch("[^/]+") do
    local name = segment:match("^[:*](.+)$")
    if name ~= nil then names[#names + 1] = name end
  end
  return names
end

--- Raises, naming the pattern, unless the path spec and the pattern
--- agree.
local function check_path(pattern: string, spec: Shape.Node?)
  local names = param_names(pattern)
  local fields: mut {string:boolean} = {}
  if spec ~= nil then
    for name in pairs(assert(spec.fields)) do
      fields[name] = true
    end
  end
  local seen: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    seen[name] = true
    if fields[name] ~= true then
      error(("web: route %s: the parameter %q is not a field of the path spec"):format(pattern, name), 0)
    end
  end
  for name in pairs(fields) do
    if seen[name] ~= true then
      error(("web: route %s: the path spec field %q is not a parameter of the pattern"):format(pattern, name), 0)
    end
  end
end

--- The errors of `inv` as the `errors` member of a problem body.
local function problem_errors(inv: Types.Invalid): Json.Value
  local list: mut {Json.Value} = {}
  for _, e in ipairs(inv.errors) do
    local entry: mut {string: Json.Value} = { source = e.source, field = e.field, message = e.message, code = e.code }
    if e.pointer ~= nil then entry["pointer"] = e.pointer end
    list[#list + 1] = entry
  end
  return Json.array(list)
end

--- The default response for `inv`: a problem body for a client that prefers
--- JSON (a route with a JSON body offers it first, so a client that asks
--- for nothing in particular is given JSON), else the app's error page.
local function answer(req: Types.Request, inv: Types.Invalid, json_first: boolean): Types.Response
  local offers: {string} = if json_first then { "application/json", "text/html" } else { "text/html", "application/json" } end
  if req:accepts(offers) == "application/json" then
    return Response.problem(inv.status, inv.message, { errors = problem_errors(inv) })
  end
  return Response.abort(inv.status, inv.message)
end

--- See [`Web.typed`].
function Typed.typed<P is Some, Q is Some, B is Some>(input: Types.Input<P,Q,B>,
                                                      fn: function(Types.Request, P, Q, B): Types.Response): Types.TypedHandler
  -- The readers of input, and the upload parsers they carry, load where an app makes a typed route.
  local Input = require("cosmic.web.input")
  local has_path = not rawequal(input.path, NONE)
  local has_query = not rawequal(input.query, NONE)
  local kind = input.body.kind
  if kind ~= "json" and kind ~= "form" and kind ~= "multipart" and kind ~= "none" then
    error(("web: typed: the body is a %s, not json, form, multipart or none"):format(tostring(kind)), 2)
  end
  local function bind(verbs: {string}, pattern: string, opts?: Types.RouteOptions): Types.Bound
    if kind ~= "none" then
      for _, verb in ipairs(verbs) do
        if BODY_METHODS[verb] ~= true then
          error(("web: route %s: %s takes no body, so it cannot have a %s body spec"):format(pattern, verb, kind), 0)
        end
      end
    end
    check_path(pattern, if has_path then Input.described(input.path.spec) else nil end)
    if has_path then Input.check_spec(Input.described(input.path.spec), "path") end
    if has_query then Input.check_spec(Input.described(input.query.spec), "query") end
    if kind == "form" or kind == "multipart" then
      Input.check_spec(Input.described(input.body.typed.spec), "form")
    end
    local options = opts and opts.input_options
    local on_invalid = opts and opts.on_invalid
    local json_first = kind == "json"
    local function refuse(req: Types.Request, inv: Types.Invalid): Types.Response
      if on_invalid ~= nil then return on_invalid(req, inv) end
      return answer(req, inv, json_first)
    end
    local handler: Types.Handler = function(req: Types.Request): Types.Response
      -- An absent slot is an empty [`Web.None`]: its record has no field to read.
      local p: P
      local q: Q
      local b: B
      if has_path then
        local read: Types.Parsed<P> = Input.path_into(req, input.path, options)
        local invalid = read.invalid
        if invalid ~= nil then return refuse(req, invalid) end
        p = must(read.value, "web: an input read with no invalid returns its value")
      else
        p = absent(input.path)
      end
      if has_query then
        local read: Types.Parsed<Q> = Input.query_into(req, input.query, options)
        local invalid = read.invalid
        if invalid ~= nil then return refuse(req, invalid) end
        q = must(read.value, "web: an input read with no invalid returns its value")
      else
        q = absent(input.query)
      end
      if kind == "form" then
        local read: Types.Parsed<B> = Input.form_into(req, input.body.typed, options)
        local invalid = read.invalid
        if invalid ~= nil then return refuse(req, invalid) end
        b = must(read.value, "web: an input read with no invalid returns its value")
      elseif kind == "multipart" then
        local read: Types.Parsed<B> = Input.multipart_into(req, input.body.typed, options)
        local invalid = read.invalid
        if invalid ~= nil then return refuse(req, invalid) end
        b = must(read.value, "web: an input read with no invalid returns its value")
      elseif kind == "json" then
        local read: Types.Parsed<B> = Input.json_into(req, input.body.typed, options)
        local invalid = read.invalid
        if invalid ~= nil then return refuse(req, invalid) end
        b = must(read.value, "web: an input read with no invalid returns its value")
      else
        b = absent(input.body.typed)
      end
      return fn(req, p, q, b)
    end
    return { handler = handler, input = {
      path = if has_path then Input.described(input.path.spec) else nil end, query = if has_query then Input.described(input.query.spec) else nil end,
      body_kind = kind, body = if kind ~= "none" then Input.described(input.body.typed.spec) else nil end,
      max_bytes = (options and options.max_bytes) or
        (if kind == "multipart" then Input.DEFAULT_MULTIPART_MAX else Input.DEFAULT_MAX end),
    } }
  end
  return { bind = bind }
end

return Typed
