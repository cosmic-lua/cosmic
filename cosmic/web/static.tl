--- Serves files from an [`Assets.Source`] (the project's `static/`, embedded in the executable, or a directory in
--- development) over GET and HEAD. Supports strong ETags from the content hash, `If-None-Match`, `If-Modified-Since`
--- where the source has times, and `Range` with `If-Range`. Serves stored zstd and gzip variants, and caches
--- fingerprinted names (`/static/css/app.3f9a1c8e2b.css`) for a year.
---
---     local StaticFiles = require("cosmic.web.static")
---
---     local app = Web.app{ routes = {
---       StaticFiles.mount("/static"),   -- named "static"
---       Web.get("/", home),
---     } }
---     -- app:url_for("static", { path = "css/app.css" }) is
---     -- "/static/css/app.3f9a1c8e2b.css", the name for a template's `href`
---
--- A request gets the file it names and no other. A segment that is empty, `.`, `..`, starts with `.`, or holds a
--- backslash or NUL gets a 404. Dotfiles and paths outside the root are never read, and directories have no listing.
--- Everything below `static/` is public. Put nothing private there.
--- @public

local Assets = require("cosmic.web.assets")
local Failure = require("cosmic.failure")
local Mime = require("cosmic.mime")
local Response = require("cosmic.web.response")
local Route = require("cosmic.web.route")
local Server = require("cosmic.http.server")
local Time = require("cosmic.time")
local Types = require("cosmic.web.types")
local Url = require("cosmic.url")

local record StaticFiles
  --- What [`StaticFiles.handler`] and [`StaticFiles.mount`] take.
  record Options
    --- Where the files come from; nil for [`Assets.default`].
    mut source?: Assets.Source
    --- Cache-Control of a file requested by its plain name (default
    --- "public, no-cache": cached, but revalidated by ETag every time).
    cache_control?: string
    --- Cache-Control of a fingerprinted name (default "public,
    --- max-age=31536000, immutable").
    immutable_control?: string
    --- Serve `index.html` for a directory ("/docs/" is docs/index.html,
    --- and "/docs" redirects to "/docs/"); default false, where a
    --- directory is a 404.
    html?: boolean
    --- Handles a path no file has (default: a 404 through the app's error
    --- page). A stale fingerprint never reaches it.
    not_found?: Types.Handler
    --- Added to every 200, 206, 304 and 416, replacing a header of the
    --- same name.
    headers?: {string:string}
    --- Serve the source's gzip variant; default true. `false` never
    --- serves it.
    gzip?: boolean
    --- Serve the source's zstd variant; default true. `false` never serves
    --- it. With both, the client's Accept-Encoding chooses
    --- ([`Server.encoding`]: zstd on a tie), and with neither it gets the
    --- plain bytes.
    zstd?: boolean
  end

  --- What [`StaticFiles.file`] takes.
  record FileOptions
    --- Cache-Control of the reply (default "no-cache": kept, but
    --- revalidated by ETag every time).
    cache_control?: string
    --- Added to every 200, 206, 304 and 416, replacing any existing header of the same name. Use it to set
    --- `Content-Disposition`, or to override the `Content-Type` from [`Mime.of`].
    headers?: {string:string}
  end
end

local DEFAULT_CACHE <const> = "public, no-cache"
local DEFAULT_IMMUTABLE <const> = "public, max-age=31536000, immutable"
local MAX_PATH <const> = 255
local NS <const> = 1000000000

local HEX10 <const> = ("[0-9a-f]"):rep(10)

--- A fingerprinted name taken apart.
local record Parts
  --- The path with the digits left out: "css/app.css".
  plain: string
  --- The ten hex digits.
  digits: string
end

--- Returns the plain asset path and digits from a fingerprinted `rel`, or nil if `rel` is not fingerprinted. For
--- example, "css/app.3f9a1c8e2b.css" gives "css/app.css" and "3f9a1c8e2b".
local function unfingerprint(rel: string): Parts?
  local dir, name = rel:match("^(.-)([^/]+)$")
  if dir == nil or name == nil then return nil end
  local stem, digits, ext = name:match("^(.+)%.(" .. HEX10 .. ")(%.[^.]+)$")
  if stem == nil then
    stem, digits = name:match("^(.+)%.(" .. HEX10 .. ")$")
    ext = ""
  end
  if stem == nil or digits == nil or ext == nil then return nil end
  return { plain = dir .. stem .. ext, digits = digits }
end

--- Returns the fingerprinted spelling of `path` using `sha256`. For example, "css/app.css" becomes
--- "css/app.3f9a1c8e2b.css". A name with no extension appends the digits as an extension.
local function fingerprinted(path: string, sha256: string): string
  local digits = sha256:sub(1, 10)
  local dir, name = path:match("^(.-)([^/]+)$")
  if dir == nil or name == nil then
    error(("static: cannot fingerprint %q: path has no file name"):format(path), 2)
  end
  local stem, ext = name:match("^(.+)(%.[^.]+)$")
  if stem == nil or ext == nil then return dir .. name .. "." .. digits end
  return dir .. stem .. "." .. digits .. ext
end

--- The number of segments in a mount's prefix.
local function depth(mount_path: string): integer
  local n = 0
  for _ in mount_path:gmatch("[^/]+") do
    n = n + 1
  end
  return n
end

--- Whether a segment can name a file: not empty, `.`, `..` or a
--- dotfile, with no backslash, NUL or "/".
local function servable(segment: string): boolean
  return segment ~= "" and segment:sub(1, 1) ~= "." and not segment:find("[\0\\/]")
end

--- The path under the mount, "css/app.css", or nil for a request that
--- names no file; "" for the mount's root.
local function relative(req: Types.Request): string?
  local parts: mut {string} = {}
  for i = depth(req.mount_path) + 1, #req.segments do
    local segment = req.segments[i]
    if segment == nil or not servable(segment) then return nil end
    parts[#parts + 1] = segment
  end
  local rel = table.concat(parts, "/")
  if #rel > MAX_PATH then return nil end
  return rel
end

--- Returns the encoding for `asset` given Accept-Encoding `header`: "zstd", "gzip", or nil for plain bytes. Picks a
--- variant when `asset` holds it, `zstd` or `gzip` allows it, and [`Server.encoding`] chooses it by the client's
--- q-values (zstd first on a tie). Returns nil if the client accepts none of them.
local function coding_of(asset: Assets.Asset, header: string?, zstd: boolean, gzip: boolean): string?
  local offered: mut {string} = {}
  if zstd and asset.zstd ~= nil then offered[#offered + 1] = "zstd" end
  if gzip and asset.gzip ~= nil then offered[#offered + 1] = "gzip" end
  if #offered == 0 then return nil end
  local chosen = Server.encoding(header, offered)
  if chosen == "zstd" or chosen == "gzip" then return chosen end
  return nil
end

--- Whether an `If-Range` header (an entity tag or a date) holds for a
--- representation with strong `etag`: only an equal strong tag does.
local function if_range_holds(header: string?, etag: string): boolean
  if header == nil then return true end
  return header == etag
end

--- Returns a plain 404 for a stale fingerprint instead of the app's error page. Marks it `no-store` so a CDN does not
--- keep it across a deploy.
local function stale(): Types.Response
  return Response.text("Not Found\n", { status = 404, headers = { ["Cache-Control"] = "no-store" } })
end

--- Sets `opts.headers` on `res`, replacing existing headers.
local function with_headers(res: Types.Response, extra: {string:string}?): Types.Response
  for name, value in pairs(extra or {}) do
    Response.set_header(res, name, value)
  end
  return res
end

--- Returns `asset`'s modification time in nanoseconds, clamped to fit in an integer (files can be dated past 2262).
local function modified_ns(asset: Assets.Asset): integer
  return math.min(asset.mtime, math.maxinteger // NS) * NS
end

--- The headers every response about `asset` carries.
local function validators(asset: Assets.Asset, etag: string, control: string,
                          coding: string?): mut {string: string | {string}}
  local headers: mut {string: string | {string}} = {
    ["Content-Type"] = asset.type, ["ETag"] = etag, ["Cache-Control"] = control,
    ["X-Content-Type-Options"] = "nosniff",
  }
  if asset.mtime > 0 then headers["Last-Modified"] = Time.format_http(modified_ns(asset)) end
  if Mime.scripted(asset.type) then
    headers["Content-Security-Policy"] = "sandbox"
  end
  if coding ~= nil then headers["Content-Encoding"] = coding end
  return headers
end

--- Returns the GET or HEAD response to `req` for `asset` with Cache-Control `control`. Sends 304 when a validator
--- matches, and 206 or 416 for a `Range` (with `If-Range`). Serves a stored zstd or gzip variant when `use_zstd` or
--- `use_gzip` allows Accept-Encoding to choose one. Headers in `extra` replace any of the same name on every
--- response.
local function answer(req: Types.Request, asset: Assets.Asset, control: string, use_zstd: boolean, use_gzip: boolean,
                      extra: {string:string}?): Types.Response
  local method = req.method
  local has_range = req:header("range") ~= nil
  -- A byte range applies to the identity representation, so a Range request is served plain whatever the client
  -- accepts. A range of the coded bytes would name offsets the client's own copy of the file does not have.
  local coding: string? = nil
  if not has_range then
    coding = coding_of(asset, req:header("accept-encoding"), use_zstd, use_gzip)
  end
  local etag = asset.etag
  if coding ~= nil then etag = etag:sub(1, -2) .. '-' .. coding .. '"' end
  local vary = (asset.gzip ~= nil and use_gzip) or (asset.zstd ~= nil and use_zstd)

  local none_match = req:header("if-none-match")
  local not_modified = false
  if none_match ~= nil then
    not_modified = Server.none_match(none_match, etag)
  elseif asset.mtime > 0 then
    local since = req:header("if-modified-since")
    local stamp: integer? = nil
    if since ~= nil then
      local parsed, _ = Time.parse_http(since)
      stamp = parsed
    end
    not_modified = stamp ~= nil and modified_ns(asset) <= stamp
  end
  if not_modified then
    local res: Types.Response = { status = 304, headers = {
      ["ETag"] = etag, ["Cache-Control"] = control } }
    if asset.mtime > 0 then
      Response.set_header(res, "Last-Modified", Time.format_http(modified_ns(asset)))
    end
    if vary then Response.add_header(res, "Vary", "Accept-Encoding") end
    return with_headers(res, extra)
  end

  local headers = validators(asset, etag, control, coding)
  local res: Types.Response = { status = 200, headers = headers }
  local data = asset.data
  if coding == "zstd" then
    data = assert(asset.zstd)
  elseif coding == "gzip" then
    data = assert(asset.gzip)
  end
  headers["Accept-Ranges"] = "bytes"
  if method == "GET" and coding == nil and has_range and
      if_range_holds(req:header("if-range"), asset.etag) then
    local range = Server.range(req:header("range"), #data)
    if range.kind == "span" then
      res.status = 206
      local first, last = assert(range.first), assert(range.last)
      headers["Content-Range"] = ("bytes %d-%d/%d"):format(first, last, #data)
      data = data:sub(first + 1, last + 1)
    elseif range.kind == "unsatisfiable" then
      res = { status = 416, headers = { ["Content-Range"] = "bytes */" .. tostring(#data),
        ["X-Content-Type-Options"] = "nosniff" } }
      if vary then Response.add_header(res, "Vary", "Accept-Encoding") end
      return with_headers(res, extra)
    end
  end
  res.body = data
  if vary then Response.add_header(res, "Vary", "Accept-Encoding") end
  return with_headers(res, extra)
end

--- Returns a handler that serves `opts.source`. Mount the handler so its prefix is stripped from the path it sees, as
--- [`StaticFiles.mount`] does. `opts` sets where the files come from and how they are cached.
function StaticFiles.handler(opts?: StaticFiles.Options): Types.Handler
  local o: StaticFiles.Options = opts or {}
  local source = o.source or Assets.default()
  local plain_control = o.cache_control or DEFAULT_CACHE
  local immutable_control = o.immutable_control or DEFAULT_IMMUTABLE
  local use_gzip = o.gzip ~= false
  local use_zstd = o.zstd ~= false

  local function missing(req: Types.Request): Types.Response
    local not_found = o.not_found
    if not_found ~= nil then return not_found(req) end
    return Response.abort(404)
  end

  --- Returns the asset named by `rel`, whether it matched by fingerprint, and a reason when none is found. The reason
  --- is "stale" for a fingerprint of other content, or "none" for a path with no file.
  local function find(rel: string): Assets.Asset?, boolean, string
    local asset, _ = source:get(rel)
    if asset ~= nil then return asset, false, "" end
    local parts = unfingerprint(rel)
    if parts ~= nil then
      local named, _ = source:get(parts.plain)
      if named ~= nil then
        if named.sha256:sub(1, 10) == parts.digits then return named, true, "" end
        return nil, false, "stale"
      end
    end
    return nil, false, "none"
  end

  return function(req: Types.Request): Types.Response
    local method = req.method
    if method ~= "GET" and method ~= "HEAD" then
      return Response.text("Method Not Allowed\n", { status = 405, headers = { Allow = "GET, HEAD" } })
    end
    local rel = relative(req)
    if rel == nil then return missing(req) end
    if req.trailing and o.html ~= true then return missing(req) end
    local asset: Assets.Asset?
    local by_digest: boolean
    local trouble: string
    if o.html == true and (rel == "" or req.trailing) then
      asset, by_digest, trouble = find(if rel == "" then "index.html" else rel .. "/index.html" end)
    elseif rel == "" then
      return missing(req)
    else
      asset, by_digest, trouble = find(rel)
      if asset == nil and o.html == true then
        local index, _ = source:get(rel .. "/index.html")
        if index ~= nil then
          local location = req.path .. "/"
          if req.query_string ~= "" then location = location .. "?" .. req.query_string end
          return Response.redirect(location, { status = 308 })
        end
      end
    end
    if asset == nil then
      if trouble == "stale" then return stale() end
      return missing(req)
    end

    local control = if by_digest then immutable_control else plain_control end
    return answer(req, asset, control, use_zstd, use_gzip, o.headers)
  end
end

--- Returns the response to `req` for the single file at `path`, using the same logic as [`StaticFiles.handler`]. Pass
--- a path the program chose, never one from a client. Sets a strong ETag from the content's SHA-256 and
--- `Last-Modified` from the file. A matching `If-None-Match` or `If-Modified-Since` gets 304, and a `Range` gets 206
--- or 416 (with `If-Range`). Its type is [`Mime.of`] its name. Any method other than GET or HEAD gets 405. A missing
--- file, a directory, a dotfile, a link outside its own directory or to a hidden file, or a file larger than 16 MiB
--- gets a 404 through the app's error page ([`Web.abort`]). Reads the file whole and caches it in memory
--- ([`Assets.directory`]). Re-reads and re-hashes it only when its size or modification time changes, or when later
--- files evict it. `opts` sets Cache-Control and additional headers.
function StaticFiles.file(req: Types.Request, path: string, opts?: StaticFiles.FileOptions): Types.Response
  local o: StaticFiles.FileOptions = opts or {}
  if req.method ~= "GET" and req.method ~= "HEAD" then
    return Response.text("Method Not Allowed\n", { status = 405, headers = { Allow = "GET, HEAD" } })
  end
  local dir, name = path:match("^(.*)/([^/]+)$")
  if dir == nil or name == nil then
    dir, name = ".", path
  elseif dir == "" then
    dir = "/"
  end
  local asset, _ = Assets.directory(dir):get(name)
  if asset == nil then return Response.abort(404) end
  return answer(req, asset, o.cache_control or "no-cache", false, false, o.headers)
end

--- Returns the fingerprinted URL of the asset at `path` under `prefix` (for example, "/static/css/app.3f9a1c8e2b.css"
--- for "css/app.css"). `prefix` is the mount's full prefix, such as "/static". A file read from disk is hashed again
--- when it changes, so a page rendered after an edit names the new content. Returns nil and a Failure if `source`
--- does not hold `path`, so a typo in a `href` is caught when the page is made.
function StaticFiles.url(source: Assets.Source, prefix: string, path: string): (string) | (nil, Failure)
  local asset, why = source:get(path)
  if asset == nil then return nil, why end
  local parts: mut {string} = {}
  for part in fingerprinted(path, asset.sha256):gmatch("[^/]+") do
    parts[#parts + 1] = Url.escape(part)
  end
  return (if prefix == "/" then "" else prefix end) .. "/" .. table.concat(parts, "/")
end

--- Returns the URL for `url_for` on the mount: [`StaticFiles.url`] of `path` in `params`.
local function resolve(source: Assets.Source, prefix: string,
                       params: {string:string}): (string) | (nil, Failure)
  local path = params["path"]
  if path == nil then return nil, Failure.new("static: url_for needs a 'path' parameter") end
  return StaticFiles.url(source, prefix, path)
end

--- Returns a route at `prefix` serving `opts.source`, wrapping [`StaticFiles.handler`] with [`Web.mount_handler`]
--- under the name "static". Its `url_for` takes a `path` parameter and resolves to the fingerprinted URL
--- ([`StaticFiles.url`]). `opts` sets where the files come from and how they are cached.
function StaticFiles.mount(prefix: string, opts?: StaticFiles.Options): Types.Route
  local source: Assets.Source = (opts and opts.source) or Assets.default()
  local o: StaticFiles.Options = {
    source = source, cache_control = opts and opts.cache_control,
    immutable_control = opts and opts.immutable_control, html = opts and opts.html,
    not_found = opts and opts.not_found, headers = opts and opts.headers,
    gzip = opts and opts.gzip, zstd = opts and opts.zstd,
  }
  return Route.mount_handler(prefix, StaticFiles.handler(o), { name = "static",
    reverse = function(full: string, params: {string:string}): (string) | (nil, Failure)
      return resolve(source, full, params)
    end })
end

return StaticFiles
