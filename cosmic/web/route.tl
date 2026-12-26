--- The constructors of routes and mounts: plain data that a router is
--- built from, so a table of them can be returned from a module, joined and
--- generated.

local Types = require("cosmic.web.types")

local record Route
end

--- [`Web.route`]'s work: a typed handler that does not suit the route raises at `level`, the caller of the
--- function that called this one.
local function made(level: integer, methods: string | {string}, pattern: string, handler: Types.Handles,
                    opts?: Types.RouteOptions): Types.Route
  local list: mut {string} = {}
  if methods is string then
    list[1] = methods
  else
    for i, method in ipairs(methods) do
      list[i] = method
    end
  end
  local plain: Types.Handler
  local input: Types.RouteInput? = nil
  if handler is Types.TypedHandler then
    local ok, bound = pcall(handler.bind, list, pattern, opts)
    if not ok then
      -- The message, without the position of the line that raised it inside the binding.
      local message = tostring(bound):gsub("^[^:\n]+:%d+: ", "")
      error(message, level)
    end
    plain, input = bound.handler, bound.input
  else
    plain = handler
  end
  return { methods = list, pattern = pattern, handler = plain, input = input, body_limit = opts and opts.body_limit,
    name = (opts and opts.name) or "", middleware = (opts and opts.middleware) or {} }
end

--- See [`Web.route`].
function Route.route(methods: string | {string}, pattern: string, handler: Types.Handles,
                     opts?: Types.RouteOptions): Types.Route
  local route = made(3, methods, pattern, handler, opts)
  return route
end

--- See [`Web.get`].
function Route.get(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  local route = made(3, "GET", pattern, handler, opts)
  return route
end

--- See [`Web.post`].
function Route.post(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  local route = made(3, "POST", pattern, handler, opts)
  return route
end

--- See [`Web.put`].
function Route.put(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  local route = made(3, "PUT", pattern, handler, opts)
  return route
end

--- See [`Web.patch`].
function Route.patch(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  local route = made(3, "PATCH", pattern, handler, opts)
  return route
end

--- See [`Web.delete`].
function Route.delete(pattern: string, handler: Types.Handles, opts?: Types.RouteOptions): Types.Route
  local route = made(3, "DELETE", pattern, handler, opts)
  return route
end

--- See [`Web.mount`].
function Route.mount(prefix: string, routes: {Types.Route}, opts?: Types.MountOptions): Types.Route
  return { methods = {}, pattern = prefix, routes = routes, name = (opts and opts.name) or "",
    middleware = (opts and opts.middleware) or {}, reverse = opts and opts.reverse }
end

--- See [`Web.mount_handler`].
function Route.mount_handler(prefix: string, handler: Types.Handler, opts?: Types.MountOptions): Types.Route
  return { methods = {}, pattern = prefix, fallback = handler, name = (opts and opts.name) or "",
    middleware = (opts and opts.middleware) or {}, reverse = opts and opts.reverse }
end

return Route
