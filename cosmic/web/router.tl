--- The router: patterns compiled to a trie of segments, a lookup that
--- prefers the most specific route whatever the order they were declared
--- in, canonical paths, and reverse routing.

local Failure = require("cosmic.failure")
local Html = require("cosmic.html")
local Middleware = require("cosmic.web.middleware")
local Types = require("cosmic.web.types")
local Url = require("cosmic.url")

local record Router
  --- A path made canonical: see [`Router.canonical`].
  record Canon
    --- The canonical path, still escaped: it starts with one "/", holds no
    --- empty and no "." segment, and ends in "/" only after a segment.
    path: string
    --- Its decoded segments.
    segments: {string}
    --- Whether it ends in "/" after a segment.
    trailing: boolean
    --- Whether the path sent differs from `path` in more than its
    --- escapes: it held an empty or "." segment.
    changed: boolean
  end

  --- What a constructor of a router is given beyond its routes.
  record Context
    --- The trailing-slash policy.
    policy: Types.TrailingSlash
    --- Handles a request no route takes: the innermost handler of every
    --- miss.
    terminal: Types.Handler
    --- The handler for a request this level cannot route: the terminal
    --- inside the middleware of the mounts around this level.
    miss: Types.Handler
    --- The middleware of the mounts around this level, outermost first.
    chain: {Types.Middleware}
    --- The segments of the mounts' prefixes.
    prefix: {string}
    --- Whether `/_web/` is refused to routes (cosmic.web serves it).
    keep_prefix: boolean
    --- The prefix of the mount that holds this level, as text.
    mount_path: string
    --- What a route's name is prefixed with: "api:".
    name_prefix: string
    --- The names of the whole tree.
    names: mut {string: Types.ReverseEntry}
    --- The methods of the whole tree.
    verbs: mut {string:boolean}
  end
end

--- The prefix under which cosmic.web serves its own assets: no route of
--- an app may be at or under it, by its full path (a mount's prefix and the
--- pattern): `/x/_web/a` inside a mount at `/x` is the app's. A catch-all
--- at the root (`/*p`, `/:x`, a mount of "/") is allowed: [`Web.app`] tries
--- the prefix before the routes.
local RESERVED <const> = "_web"

--- A parameter's name.
local NAME <const> = "^[A-Za-z_][A-Za-z0-9_]*$"

--- A method as a route names it.
local METHOD <const> = "^[A-Z][A-Z0-9_-]*$"

--- The text of the canonical path of `segments`, with a trailing slash
--- where `slash` says and a segment precedes it.
local function path_of(segments: {string}, slash: boolean): string
  if #segments == 0 then return "/" end
  local escaped: mut {string} = {}
  for i, segment in ipairs(segments) do
    escaped[i] = Url.escape(segment)
  end
  return "/" .. table.concat(escaped, "/") .. (if slash then "/" else "" end)
end

--- `path` in its canonical form, or nil and why when it is refused: not an
--- absolute path, a malformed escape, a segment of `..`, and an escaped
--- "/" or NUL ([`Url.segments`]). Empty and "." segments are dropped, which
--- `changed` says; the escapes of a segment are written again as
--- [`Url.escape`] writes them, which `changed` does not count.
--- @param path string The request's path as sent
function Router.canonical(path: string): (Router.Canon) | (nil, Failure)
  -- A path that is canonical as it is, as nearly every one is: of bytes [`Url.escape`] leaves alone, with no segment
  -- empty or starting with ".".
  if path:sub(1, 1) == "/" and not path:find("[^%w%-._~/]") and not path:find("/[./]") then
    local pieces: mut {string} = {}
    for piece in path:gmatch("[^/]+") do
      pieces[#pieces + 1] = piece
    end
    return { path = path, segments = pieces, trailing = #pieces > 0 and path:byte(-1) == 47, changed = false }
  end
  local segments, why = Url.segments(path)
  if segments == nil then return nil, why end
  local rest = path:sub(2)
  local _, slashes = rest:gsub("/", "/")
  local last_empty = rest == "" or rest:sub(-1) == "/"
  local kept = if last_empty then slashes else slashes + 1 end
  local trailing = last_empty and #segments > 0
  return { path = path_of(segments, trailing), segments = segments, trailing = trailing,
    changed = kept ~= #segments }
end

--- A pattern read: its segments, whether it ends in "/", and the names of
--- its parameters in order; or nil and why.
local record Parsed
  segments: mut {Types.Segment}
  mut slash: boolean
  names: mut {string}
  mut wild: boolean
end

--- Reads `pattern`. Literal segments are decoded text; `:name` is one
--- segment, `*name` the rest and last; a segment mixes none of these.
local function parse(pattern: string, mount: boolean): Parsed?, string
  if pattern:sub(1, 1) ~= "/" then return nil, "the pattern must start with '/'" end
  if pattern:find("[%z\1-\31\127]") then return nil, "the pattern holds a control byte" end
  local parsed: Parsed = { segments = {}, slash = false, names = {}, wild = false }
  if pattern == "/" then return parsed, "" end
  local rest = pattern:sub(2)
  if rest:sub(-1) == "/" then
    parsed.slash = true
    rest = rest:sub(1, -2)
  end
  local seen: mut {string:boolean} = {}
  local at = 1
  while at <= #rest + 1 do
    local slash = rest:find("/", at, true) or (#rest + 1)
    local piece = rest:sub(at, slash - 1)
    if piece == "" then return nil, "the pattern holds an empty segment" end
    if parsed.wild then return nil, "'*name' must be the last segment" end
    local first = piece:sub(1, 1)
    if first == ":" or first == "*" then
      local name = piece:sub(2)
      if not name:find(NAME) then
        return nil, ("'%s' is not a parameter name (letters, digits and '_', not starting with a digit)"):
          format(piece)
      end
      if mount then return nil, "a mount's prefix holds no parameter" end
      if seen[name] == true then return nil, ("the parameter '%s' is named twice"):format(name) end
      seen[name] = true
      parsed.names[#parsed.names + 1] = name
      if first == "*" then
        parsed.wild = true
        parsed.segments[#parsed.segments + 1] = { kind = "rest", text = name }
      else
        parsed.segments[#parsed.segments + 1] = { kind = "param", text = name }
      end
    else
      if piece:find(":", 1, true) or piece:find("*", 1, true) then
        return nil, ("the segment '%s' mixes text with a parameter"):format(piece)
      end
      if piece == "." or piece == ".." then
        return nil, ("the segment '%s' can never match a canonical path"):format(piece)
      end
      parsed.segments[#parsed.segments + 1] = { kind = "literal", text = piece }
    end
    at = slash + 1
  end
  if parsed.wild then parsed.slash = false end
  return parsed, ""
end

--- A new node.
local function new_node(): Types.Node
  return { literal = {} }
end

--- Whether `node` holds nothing.
local function empty(node: Types.Node): boolean
  return next(node.literal) == nil and node.param == nil and node.exact == nil and
    node.wild == nil and node.mount == nil
end

--- The text of a pattern's segments: "/items/:id".
local function pattern_text(segments: {Types.Segment}, slash: boolean): string
  local out: mut {string} = {}
  for _, segment in ipairs(segments) do
    local text = if segment.kind == "literal" then segment.text else
      (if segment.kind == "param" then ":" else "*" end) .. segment.text end
    out[#out + 1] = text
  end
  return "/" .. table.concat(out, "/") .. (if slash and #out > 0 then "/" else "" end)
end

--- Raises for a route that cannot be registered, naming `what`.
local function refuse(what: string, why: string)
  error(("web: route %s: %s"):format(what, why), 4)
end

--- The node `segments` lead to from `root`, made on the way. Raises where
--- a mount stands on the way: its routes would never be reached.
local function descend(root: Types.Node, segments: {Types.Segment}, what: string): Types.Node
  local node = root
  for _, segment in ipairs(segments) do
    local mount = node.mount
    if mount ~= nil then
      refuse(what, ("it is under the mount at %s, which answers every path below it"):format(mount.prefix))
    end
    if segment.kind == "literal" then
      local child = node.literal[segment.text]
      if child == nil then
        child = new_node()
        node.literal[segment.text] = child
      end
      node = child
    elseif segment.kind == "param" then
      local param = node.param
      if param == nil then
        param = new_node()
        node.param = param
      end
      node = param
    else
      return node
    end
  end
  local mount = node.mount
  if mount ~= nil then
    refuse(what, ("it is under the mount at %s, which answers every path below it"):format(mount.prefix))
  end
  return node
end

--- Adds `entry` under `full` to `names`, raising where the name is taken.
local function name_it(names: mut {string: Types.ReverseEntry}, full: string, entry: Types.ReverseEntry,
                       what: string)
  if names[full] ~= nil then
    refuse(what, ("the name '%s' is already used"):format(full))
  end
  names[full] = entry
end

--- The segments of the prefix of the router built so far plus `segments`.
local function joined(prefix: {string}, segments: {Types.Segment}): {Types.Segment}
  local out: mut {Types.Segment} = {}
  for i, text in ipairs(prefix) do
    out[i] = { kind = "literal", text = text }
  end
  for _, segment in ipairs(segments) do
    out[#out + 1] = segment
  end
  return out
end

--- Whether the path of `segments` below the mounts' `prefix` starts with
--- the reserved segment.
local function reserved(prefix: {string}, segments: {Types.Segment}): boolean
  if prefix[1] ~= nil then return prefix[1] == RESERVED end
  local first = segments[1]
  return first ~= nil and first.kind == "literal" and first.text == RESERVED
end

local compile: function(routes: {Types.Route}, ctx: Router.Context, root: Types.Node)

--- Adds a leaf route to the trie.
local function add_leaf(route: Types.Route, ctx: Router.Context, root: Types.Node)
  local pattern = route.pattern
  local parsed, why = parse(pattern, false)
  if parsed == nil then
    refuse(("%q"):format(tostring(pattern)), why)
    return
  end
  local segments, names, slash, wild = parsed.segments, parsed.names, parsed.slash, parsed.wild
  local what = ("%q"):format(pattern)
  if route.handler == nil then refuse(what, "it has no handler") end
  if #route.methods == 0 then refuse(what, "it names no method") end
  local limit = route.body_limit
  if limit ~= nil and not (math.type(limit) == "integer" and limit >= 0) then
    refuse(what, ("its body_limit is %s, not an integer from 0"):format(tostring(limit)))
  end
  if ctx.keep_prefix and reserved(ctx.prefix, segments) then
    refuse(what, "/_web/ is reserved for cosmic.web's own assets")
  end
  local node = descend(root, segments, what)
  local slot: Types.Methods
  if wild then
    local held = node.wild
    if held == nil then
      held = { by_method = {} }
      node.wild = held
    end
    slot = held
  else
    local held = node.exact
    if held == nil then
      held = { by_method = {} }
      node.exact = held
    end
    slot = held
  end
  local full_segments = joined(ctx.prefix, segments)
  local full_pattern = pattern_text(full_segments, slash)
  local stack: mut {Types.Middleware} = {}
  for _, mw in ipairs(ctx.chain) do
    stack[#stack + 1] = mw
  end
  for _, mw in ipairs(route.middleware or {}) do -- checked: condition_type, literal_needs_type
    stack[#stack + 1] = mw
  end
  local handler = Middleware.compose(stack, assert(route.handler))
  local full_name = if route.name ~= "" then ctx.name_prefix .. route.name else "" end
  local info: Types.RouteInfo = { name = full_name, pattern = full_pattern, methods = route.methods,
    body_limit = route.body_limit }
  for _, method in ipairs(route.methods) do
    if not method:find(METHOD) then
      refuse(what, ("%q is not a method in capitals"):format(method))
    end
    local taken = slot.by_method[method]
    if taken ~= nil then
      refuse(what, ("%s is already answered for the same paths by %s"):format(method, taken.info.pattern))
    end
    slot.by_method[method] = { info = info, names = names, slash = slash, handler = handler }
    ctx.verbs[method] = true
  end
  if full_name ~= "" then
    name_it(ctx.names, full_name, { segments = full_segments, slash = slash }, what)
  end
end

--- The escaped form of one piece of a URL: [`Html.url_part`]'s.
local function raw_part(text: string): string
  return Html.raw_url_part(Html.url_part(text))
end

--- What [`Router.build`] makes.
local class Built is Types.Router
  function match(self, method: string, path: string): Types.Outcome
    if path == "*" then return Router.star(self, method) end
    local canon, why = Router.canonical(path)
    if canon == nil then
      return { kind = "bad_path", detail = tostring(why), handler = self.miss, mount_path = "" }
    end
    if canon.changed then
      return { kind = "redirect", location = canon.path, handler = self.miss, mount_path = "" }
    end
    return Router.lookup(self, method, canon.segments, canon.trailing)
  end

  function reverse(self, name: string, params?: {string: string | integer},
                   query?: {string:string}): (string) | (nil, Failure)
    local entry = self.names[name]
    if entry == nil then return nil, Failure.new(('url_for: no route named "%s"'):format(name)) end
    local strings: mut {string:string} = {}
    for key, value in pairs(params or {}) do
      strings[key] = if value is string then value else ("%d"):format(value) end
    end
    local path: string
    if entry.mount == true then
      if entry.resolve == nil then
        return nil, Failure.new(('url_for: mount "%s" has no reverse'):format(name))
      end
      local url, why = entry.resolve(assert(entry.prefix), strings)
      if url == nil then return nil, why end
      path = url
    else
      local used: mut {string:boolean} = {}
      local parts: mut {string} = {}
      local open_rest = false
      for _, segment in ipairs(assert(entry.segments)) do
        if segment.kind == "literal" then
          parts[#parts + 1] = raw_part(segment.text)
        else
          local value = strings[segment.text]
          if value == nil then
            return nil, Failure.new(('url_for "%s": missing %s'):format(name, segment.text))
          end
          used[segment.text] = true
          if segment.kind == "param" then
            if value == "" then
              return nil, Failure.new(('url_for "%s": %s is empty'):format(name, segment.text))
            end
            parts[#parts + 1] = raw_part(value)
          elseif value == "" then
            open_rest = true
          else
            for piece in (value .. "/"):gmatch("([^/]*)/") do
              if piece == "" then
                return nil, Failure.new(('url_for "%s": %s holds an empty segment'):format(name, segment.text))
              end
              parts[#parts + 1] = raw_part(piece)
            end
          end
        end
      end
      for key in pairs(strings) do
        if used[key] ~= true then
          return nil, Failure.new(('url_for "%s": unknown param %s'):format(name, key))
        end
      end
      path = "/" .. table.concat(parts, "/")
      if (entry.slash == true or open_rest) and #parts > 0 then path = path .. "/" end
    end
    if query ~= nil and next(query) ~= nil then
      local names: mut {string} = {}
      for key in pairs(query) do
        names[#names + 1] = key
      end
      table.sort(names)
      local entries: mut {Url.Pair} = {}
      for _, key in ipairs(names) do
        local value = query[key]
        if value ~= nil then entries[#entries + 1] = { name = key, value = value } end
      end
      local part = Html.url_query(entries)
      path = path .. (if path:find("?", 1, true) then "&" else "?" end) .. Html.raw_url_part(part)
    end
    return path
  end
end

--- Adds a mount to the trie, compiling its routes into a router of their
--- own or taking its handler.
local function add_mount(route: Types.Route, ctx: Router.Context, root: Types.Node) -- checked: not_assigned
  local parsed, why = parse(route.pattern, true)
  if parsed == nil then
    refuse(("mount %q"):format(tostring(route.pattern)), why)
    return
  end
  local segments = parsed.segments
  local what = ("mount %q"):format(route.pattern)
  if route.body_limit ~= nil then
    refuse(what, "a mount takes no body_limit: give it to the routes inside")
  end
  if ctx.keep_prefix and reserved(ctx.prefix, segments) then
    refuse(what, "/_web/ is reserved for cosmic.web's own assets")
  end
  local node = descend(root, segments, what)
  if not empty(node) then
    refuse(what, "routes already stand at or under its prefix, which the mount answers")
  end
  local full_segments = joined(ctx.prefix, segments)
  local full_prefix = pattern_text(full_segments, false)
  local own: mut {Types.Middleware} = {}
  for _, mw in ipairs(ctx.chain) do
    own[#own + 1] = mw
  end
  for _, mw in ipairs(route.middleware or {}) do -- checked: condition_type, literal_needs_type
    own[#own + 1] = mw
  end
  if route.name ~= "" and route.name:find(":", 1, true) ~= nil then
    refuse(what, "a mount's name holds no ':'")
  end
  local mount: Types.Mount = { prefix = full_prefix }
  if route.fallback ~= nil then
    mount.handler = Middleware.compose(own, route.fallback)
    mount.info = { name = if route.name ~= "" then ctx.name_prefix .. route.name else "" end,
      pattern = if full_prefix == "/" then "/*" else full_prefix .. "/*" end, methods = {} }
  else
    local inner_prefix: mut {string} = {}
    for i, text in ipairs(ctx.prefix) do
      inner_prefix[i] = text
    end
    for _, part in ipairs(segments) do
      inner_prefix[#inner_prefix + 1] = part.text
    end
    local inner: Router.Context = {
      policy = ctx.policy, terminal = ctx.terminal, miss = Middleware.compose(own, ctx.terminal),
      chain = own,
      prefix = inner_prefix, keep_prefix = ctx.keep_prefix, mount_path = full_prefix,
      name_prefix = if route.name ~= "" then ctx.name_prefix .. route.name .. ":" else ctx.name_prefix end,
      names = ctx.names, verbs = ctx.verbs,
    }
    local sub: Built = { root = new_node(), policy = ctx.policy, names = ctx.names,
      verbs = ctx.verbs, miss = inner.miss, mount_path = full_prefix }
    compile(assert(route.routes), inner, sub.root)
    mount.router = sub
  end
  node.mount = mount
  if route.name ~= "" then
    name_it(ctx.names, ctx.name_prefix .. route.name,
      { mount = true, prefix = full_prefix, resolve = route.reverse }, what)
  end
end

compile = function(routes: {Types.Route}, ctx: Router.Context, root: Types.Node)
  for _, route in ipairs(routes) do
    if type(route) ~= "table" then
      error("web: routes must be built by Web.route, Web.mount and the like", 3)
    end
    if route.routes ~= nil or route.fallback ~= nil then
      add_mount(route, ctx, root)
    else
      add_leaf(route, ctx, root)
    end
  end
end

--- The nodes `segments` descend through to a route, most specific first:
--- a literal child, then the parameter child, then `*name`.
local record Hit
  methods?: Types.Methods
  values: {string}
  rest_from: integer
  mount?: Types.Mount
  at?: integer
end

--- What a walk carries: the method looked up, and the most specific node
--- the path reached that takes some other method.
local record Walk
  method: string
  mut other?: Hit
end

--- Whether `methods` takes `method` (HEAD by a GET).
local function answers(methods: Types.Methods, method: string): boolean
  return methods.by_method[method] ~= nil or (method == "HEAD" and methods.by_method["GET"] ~= nil)
end

--- The hit at `methods` for `walk`, or nil where it lacks the method; the
--- first such node is kept as the walk's `other`, for a 405 to name.
local function settle(walk_: Walk, methods: Types.Methods, values: {string}, rest_from: integer): Hit?
  if answers(methods, walk_.method) then
    return { methods = methods, values = values, rest_from = rest_from }
  end
  if walk_.other == nil then
    walk_.other = { methods = methods, values = {}, rest_from = rest_from }
  end
  return nil
end

local function walk(node: Types.Node, segments: {string}, i: integer, values: mut {string},
                    state: Walk): Hit?
  local node_mount = node.mount
  if node_mount ~= nil then
    return { mount = node_mount, at = i, values = values, rest_from = 0 }
  end
  if i > #segments then
    local exact = node.exact
    if exact ~= nil then
      local hit = settle(state, exact, values, 0)
      if hit ~= nil then return hit end
    end
    local wild = node.wild
    if wild ~= nil then return settle(state, wild, values, i) end
    return nil
  end
  local segment = segments[i]
  assert(segment, "web: the walk stays within the request's segments")
  local child = node.literal[segment]
  if child ~= nil then
    local hit = walk(child, segments, i + 1, values, state)
    if hit ~= nil then return hit end
  end
  local param = node.param
  if param ~= nil then
    values[#values + 1] = segment
    local hit = walk(param, segments, i + 1, values, state)
    if hit ~= nil then return hit end
    values[#values] = nil
  end
  local wild = node.wild
  if wild ~= nil then
    return settle(state, wild, values, i)
  end
  return nil
end

--- The `Allow` header for the routes of `methods`: HEAD where there is a
--- GET, OPTIONS always.
local function allow_of(verbs: {string:boolean}): string
  local list: mut {string} = {}
  for method in pairs(verbs) do
    list[#list + 1] = method
  end
  if verbs["GET"] == true and verbs["HEAD"] ~= true then list[#list + 1] = "HEAD" end
  if verbs["OPTIONS"] ~= true then list[#list + 1] = "OPTIONS" end
  table.sort(list)
  return table.concat(list, ", ")
end

--- The methods handled at `methods`.
local function verbs_of(methods: Types.Methods): {string:boolean}
  local verbs: mut {string:boolean} = {}
  for method in pairs(methods.by_method) do
    verbs[method] = true
  end
  return verbs
end

--- Looks `segments`, from the `from`th, up in `router` for `method`. The
--- most specific route that takes the method wins: where the most
--- specific node takes others alone (`POST /files` beside `GET
--- /files/*r`) the lookup goes on to the next node that has the method, and
--- ends in 405 (or the automatic OPTIONS) only where none does, with the
--- `Allow` of the most specific node the path reached.
--- @param router Types.Router The router, or a mount's
--- @param method string The request's method
--- @param segments {string} The canonical path's segments
--- @param trailing boolean Whether the path ends in "/" after a segment
--- @return Types.Outcome What to do
function Router.lookup(router: Types.Router, method: string, segments: {string}, trailing: boolean,
                       from?: integer): Types.Outcome
  local state: Walk = { method = method }
  local hit = walk(router.root, segments, from or 1, {}, state) or state.other
  if hit == nil then
    return { kind = "not_found", handler = router.miss, mount_path = router.mount_path }
  end
  local mount = hit.mount
  if mount ~= nil then
    local mount_router = mount.router
    if mount_router ~= nil then
      return Router.lookup(mount_router, method, segments, trailing, hit.at)
    end
    return { kind = "match", route = mount.info, params = {}, handler = assert(mount.handler),
      mount_path = mount.prefix }
  end
  local methods = assert(hit.methods)
  local terminal = methods.by_method[method]
  if terminal == nil and method == "HEAD" then terminal = methods.by_method["GET"] end
  if terminal == nil then
    local allow = allow_of(verbs_of(methods))
    if method == "OPTIONS" then
      return { kind = "options", allow = allow, handler = router.miss, mount_path = router.mount_path }
    end
    return { kind = "not_allowed", allow = allow, handler = router.miss, mount_path = router.mount_path }
  end
  if hit.rest_from == 0 and terminal.slash ~= trailing then
    if router.policy == "strict" then
      return { kind = "not_found", handler = router.miss, mount_path = router.mount_path }
    end
    return { kind = "redirect", location = path_of(segments, terminal.slash), handler = router.miss,
      mount_path = router.mount_path }
  end
  local params: mut {string:string} = {}
  for i, name in ipairs(terminal.names) do
    local value = hit.values[i]
    if value ~= nil then
      params[name] = value
    else
      params[name] = table.concat(segments, "/", hit.rest_from, #segments)
    end
  end
  return { kind = "match", route = terminal.info, params = params, handler = terminal.handler,
    mount_path = router.mount_path }
end

--- The outcome of `OPTIONS *`, which names no resource: 204 with every
--- method the app handles. Any other method is a bad request.
--- @param router Types.Router The router
--- @param method string The request's method
--- @return Types.Outcome What to do
function Router.star(router: Types.Router, method: string): Types.Outcome
  if method == "OPTIONS" then
    return { kind = "options", allow = allow_of(router.verbs), handler = router.miss, mount_path = "" }
  end
  return { kind = "bad_path", detail = "the target '*' is for OPTIONS alone", handler = router.miss,
    mount_path = "" }
end

--- Compiles `routes` into a router. Raises, naming the pattern, for a route
--- or mount that cannot be registered: a pattern that is not valid, two
--- routes taking the same paths for one method, a name used twice, a
--- route under a mount's prefix, or one whose full path (a mount's prefix
--- and its pattern) starts with the reserved `/_web/` (unless `served` is
--- false: an app without the built-in files leaves the prefix to its routes).
--- @param routes {Types.Route} The routes
--- @param terminal Types.Handler Handles a request no route takes
--- @param policy TrailingSlash | nil "redirect" (default) or "strict"
--- @param served boolean | nil Whether cosmic.web serves `/_web/` (default true)
--- @return Types.Router The router
function Router.build(routes: {Types.Route}, terminal: Types.Handler, policy?: Types.TrailingSlash,
                      served?: boolean): Types.Router
  local ctx: Router.Context = {
    policy = policy or "redirect", terminal = terminal, miss = terminal, chain = {}, prefix = {},
    keep_prefix = served ~= false,
    mount_path = "", name_prefix = "", names = {}, verbs = {},
  }
  local router: Built = { root = new_node(), policy = ctx.policy, names = ctx.names,
    verbs = ctx.verbs, miss = terminal, mount_path = "" }
  compile(routes, ctx, router.root)
  return router
end

return Router
