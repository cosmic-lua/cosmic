--- Where a web program's static files come from: embedded in the
--- executable (the files under the project's `static/`), read from a
--- directory (development), or held in memory (tests, generated files).
--- [`cosmic.web.static`] serves any of them; a handler may read a bundled file
--- through one too (a favicon, a font to embed in a PDF).
---
---     local Assets = require("cosmic.web.assets")
---
---     local source = Assets.memory({ ["css/app.css"] = "body{margin:0}" })
---     local asset = assert(source:get("css/app.css"))
---     assert(asset.type == "text/css; charset=utf-8")
---     assert(asset.etag == '"' .. asset.sha256:sub(1, 32) .. '"')
--- @public

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Mime = require("cosmic.mime")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local source_run = require("internal.cosmic.source_run")

local record Assets
  --- An algorithm an [`Assets.Asset`]'s `integrity` can name.
  enum Algorithm
    "sha256"
    "sha384"
    "sha512"
  end

  --- One file of a source, immutable once returned: `data` is the bytes
  --- whatever mode the source reads in.
  record Asset
    --- The path under the source's root, "css/app.css": no leading
    --- slash, and no empty, "." or ".." component.
    path: string
    --- The bytes.
    data: string
    --- The size of `data`.
    size: integer
    --- The lowercase hex SHA-256 of `data`.
    sha256: string
    --- The strong entity tag, `"<first 32 hex of sha256>"`, quotes
    --- included.
    etag: string
    --- The Content-Type, as [`Mime.of`] gives it.
    type: string
    --- The gzip of `data` when the source holds one, else nil. Its entity
    --- tag is `etag` with "-gzip" before the closing quote.
    gzip?: string
    --- The zstd of `data` when the source holds one, else nil. Its entity
    --- tag is `etag` with "-zstd" before the closing quote.
    zstd?: string
    --- The file's modification time in seconds, for Last-Modified. It is 0 when the asset has none, such as an
    --- embedded asset, because a reproducible build carries no time.
    mtime: integer
    --- The subresource-integrity value, "sha384-<base64>" by default,
    --- computed on first use and kept.
    integrity: function(self: Asset, algorithm?: Algorithm): string
  end

  --- Where assets come from. `get` returns nil and a Failure for a path the source does not hold, and never raises.
  record Source
    --- The asset at `path` ("css/app.css"), or nil and a Failure.
    get: function(self: Source, path: string): (Asset) | (nil, Failure)
    --- Every path the source holds, sorted.
    paths: function(self: Source): {string}
    --- Returns true when `get` may return something else later, such as a directory being edited. A caller then
    --- trusts nothing it computed from an earlier result.
    dynamic: function(self: Source): boolean
  end

  --- What [`Assets.memory`] takes.
  record MemoryOptions
    --- When true, also keep a gzipped copy of each file worth compressing ([`Mime.gzip`]).
    gzip?: boolean
    --- When true, also keep a zstd-compressed copy of each file worth compressing ([`Mime.zstd`]).
    zstd?: boolean
  end

  --- What [`Assets.default`] takes.
  record DefaultOptions
    --- Read `root` from disk even when assets are embedded (development mode).
    dev?: boolean
    --- The directory read from disk ("static", relative to the working directory). When omitted, the program's own
    --- `cmd/<name>/static/` is layered over it, matching a built program.
    root?: string
    --- Receives the one line saying a directory is read in place of an
    --- embedded source (standard error by default).
    log?: function(text: string)
  end
end

--- The most bytes a directory source reads from one file, matching the build's limit for an embedded file.
local MAX_BYTES <const> = 16 * 1024 * 1024

--- The longest path a source holds.
local MAX_PATH <const> = 255

--- Returns a reason if `path` is not a valid source path, or nil if it is valid. A valid path is relative, has no
--- empty, "." or ".." component, and contains no backslash or NUL.
local function path_refusal(path: any): string?
  if not path is string then return "the path is not a string" end
  if path == "" then return "the path is empty" end
  if #path > MAX_PATH then return "the path is longer than a source holds" end
  if path:find("[\0\\]") then return "the path holds a backslash or a NUL" end
  if path:sub(1, 1) == "/" then return "the path is absolute" end
  for part in (path .. "/"):gmatch("([^/]*)/") do
    if part == "" or part == "." or part == ".." then
      return "the path holds an empty, '.' or '..' component"
    end
  end
  return nil
end

--- The digest of `data` as an SRI value: "<algorithm>-<base64>".
local function integrity_of(data: string, algorithm: Assets.Algorithm): string
  local digest: Hash.Algorithm = if algorithm == "sha256" then "sha256" elseif
    algorithm == "sha384" then "sha384" else "sha512" end
  return algorithm .. "-" .. Codec.base64(Hash.digest(digest, data))
end

--- What an asset has beside its path and bytes, when its source knows it.
local record Known
  sha256?: string
  type?: string
  gzip?: string
  zstd?: string
  mtime?: integer
end

--- Returns an asset for `data` at `path`. Computes its hash unless `known` holds one, and derives its entity tag from
--- the hash. Uses the type, gzip, zstd and mtime from `known`, inferring the type from `path` otherwise.
local function make(path: string, data: string, known: Known): Assets.Asset
  local sha256 = known.sha256 or Hash.hex_sha256(data)
  local kept: mut {string:string} = {}
  return {
    path = path, data = data, size = #data, sha256 = sha256,
    etag = '"' .. sha256:sub(1, 32) .. '"',
    type = known.type or Mime.of(path), gzip = known.gzip,
    zstd = known.zstd, mtime = known.mtime or 0,
    integrity = function(_self: Assets.Asset, algorithm?: Assets.Algorithm): string
      local which: Assets.Algorithm = algorithm or "sha384"
      local value = kept[which]
      if value == nil then
        value = integrity_of(data, which)
        kept[which] = value
      end
      return value
    end,
  }
end

--- A miss: nil and a reason naming `path`.
local function miss(path: any, why: string): (nil, Failure)
  return nil, Failure.new(("no such asset: %s (%s)"):format(tostring(path), why))
end

--- Returns a source of `files` (`path` to bytes), for tests and files a program generates. Raises if a `path` is not
--- a valid relative path or if compression fails. In `opts`, `gzip` (`opts.gzip`) also stores a gzipped variant for
--- files worth compressing ([`Mime.gzip`]), and `zstd` (`opts.zstd`) stores a zstd-compressed variant
--- ([`Mime.zstd`]).
function Assets.memory(files: {string:string}, opts?: Assets.MemoryOptions): Assets.Source
  local held: mut {string:Assets.Asset} = {}
  local names: mut {string} = {}
  for path, data in pairs(files) do
    local why = path_refusal(path)
    if why ~= nil then error(("web: assets: memory: %q: %s"):format(tostring(path), why), 2) end
    local gzip: string? = nil
    if opts ~= nil and opts.gzip == true then
      local packed, trouble = Mime.gzip(path, data)
      if packed == nil then
        error(("web: assets: memory: %q: %s"):format(path, tostring(trouble)), 2)
      end
      if packed ~= false then gzip = packed end
    end
    local zstd: string? = nil
    if opts ~= nil and opts.zstd == true then
      local packed, trouble = Mime.zstd(path, data)
      if packed == nil then
        error(("web: assets: memory: %q: %s"):format(path, tostring(trouble)), 2)
      end
      if packed ~= false then zstd = packed end
    end
    held[path] = make(path, data, { gzip = gzip, zstd = zstd })
    names[#names + 1] = path
  end
  table.sort(names)
  return {
    get = function(_self: Assets.Source, path: string): (Assets.Asset) | (nil, Failure)
      local why = path_refusal(path)
      if why ~= nil then return miss(path, why) end
      local asset = held[path]
      if asset == nil then return miss(path, "not held") end
      return asset
    end,
    paths = function(_self: Assets.Source): {string}
      local copy: mut {string} = {}
      for i, name in ipairs(names) do
        copy[i] = name
      end
      return copy
    end,
    dynamic = function(_self: Assets.Source): boolean return false end,
  }
end

--- What a directory source remembers of a file it read.
local record Seen
  mtime: integer
  mtime_ns: integer
  size: integer
  asset: Assets.Asset
end

--- The most bytes of files [`Held`] keeps in `recent` (and thus in `older`). Large enough that any single file fits.
local MAX_HELD_BYTES <const> = 32 * 1024 * 1024
--- What a file counts for beside its bytes.
local HELD_OVERHEAD <const> = 1024

--- Cache of files read by all directory sources, keyed by real path and requested path, bounded by total bytes. A
--- used file moves to `recent`. When `recent` is full, it becomes `older` and the previous `older` entries are
--- dropped, evicting the least recently used files first.
local record Held
  mut recent: mut {string:Seen}
  mut recent_bytes: integer
  mut older: mut {string:Seen}
end
local held_files: Held = { recent = {}, recent_bytes = 0, older = {} }

--- Stores `seen` under `key` as the most recently used file.
local function hold(key: string, seen: Seen)
  local before = held_files.recent[key]
  if before == seen then return end
  local cost = seen.asset.size + #key + HELD_OVERHEAD
  if before ~= nil then
    held_files.recent_bytes = held_files.recent_bytes - (before.asset.size + #key + HELD_OVERHEAD)
    held_files.recent[key] = nil
  end
  if held_files.recent_bytes + cost > MAX_HELD_BYTES then
    held_files.older, held_files.recent, held_files.recent_bytes = held_files.recent, {}, 0
  end
  held_files.older[key] = nil
  held_files.recent[key] = seen
  held_files.recent_bytes = held_files.recent_bytes + cost
end

--- Returns true if a component of `path` starts with "." after dropping the code points HFS+ ignores in names
--- (U+200C-200F, U+202A-202E, U+206A-206F, U+FEFF). HFS+ opens "\u{200c}.env" as ".env".
local function is_hidden(path: string): boolean
  local bare = ("/" .. path):gsub("\xe2\x80[\x8c-\x8f\xaa-\xae]", ""):gsub("\xe2\x81[\xaa-\xaf]", "")
    :gsub("\xef\xbb\xbf", "")
  return bare:find("/%.") ~= nil
end

-- Every file, even a large one, is read whole so the bytes sent always match its ETag. Streaming from disk could read
-- a file that changes mid-response, mixing two versions under one strong ETag.
--- Returns a source that reads files under `root` from disk, skipping hidden files (any component starting with ".").
--- It re-reads a file when its size or modification time changes, making it suited for development while files are
--- edited. Each request costs a stat call, a real-path check, and a read after an edit. The process keeps the most
--- recently read files in memory up to 64 MiB across all directory sources, and re-reads evicted files on demand.
--- While a file stays cached, replacing it with one of the same size and modification time is not detected, even by a
--- new directory source.
---
--- A symlink inside `root` is followed only when its real path stays under `root`'s real path and no component below
--- `root` is hidden: `x.txt -> .env` and `g -> .git` are not served. A hard link to a hidden file cannot be detected
--- and is served. Because a race remains between the path check and the read, this does not protect a user-writable
--- directory. Never serve uploads with it.
function Assets.directory(root: string): Assets.Source
  if not root is string or root == "" then
    error("web: assets: directory: root is not a path", 2)
  end
  return {
    get = function(_self: Assets.Source, path: string): (Assets.Asset) | (nil, Failure)
      local why = path_refusal(path)
      if why ~= nil then return miss(path, why) end
      if is_hidden(path) then return miss(path, "a hidden file") end
      local base, base_why = Fs.absolute(root)
      if base == nil then return miss(path, tostring(base_why)) end
      local full = root .. "/" .. path
      local real, real_why = Fs.absolute(full)
      if real == nil then return miss(path, tostring(real_why)) end
      local prefix = if base:sub(-1) == "/" then base else base .. "/" end
      if real:sub(1, #prefix) ~= prefix then return miss(path, "outside the root") end
      if is_hidden(real:sub(#prefix + 1)) then
        return miss(path, "a link to a hidden file")
      end
      local st, st_why = Fs.stat(real)
      if st == nil then return miss(path, tostring(st_why)) end
      if st.kind ~= "file" then return miss(path, "not a file") end
      if st.size > MAX_BYTES then return miss(path, "past the 16 MiB limit") end
      -- The name asked for gives the asset its path and type; no path holds a NUL.
      local key = real .. "\0" .. path
      local before = held_files.recent[key] or held_files.older[key]
      if before ~= nil and before.size == st.size and before.mtime == st.mtime and
          before.mtime_ns == st.mtime_ns then
        hold(key, before)
        return before.asset
      end
      local data, read_why = Fs.read(real)
      if data == nil then return miss(path, tostring(read_why)) end
      local asset = make(path, data, { mtime = st.mtime })
      hold(key, { mtime = st.mtime, mtime_ns = st.mtime_ns, size = st.size, asset = asset })
      return asset
    end,
    paths = function(_self: Assets.Source): {string}
      local list, _ = Fs.walk(root, { skip = function(_rel: string, name: string): boolean
        return name:sub(1, 1) == "."
      end })
      return list or {}
    end,
    dynamic = function(_self: Assets.Source): boolean return true end,
  }
end

--- Queries each database in the store in search order and returns the first non-empty result, skipping databases
--- without the payload table.
local function payload_query(sql: string, values: {Sqlite.Value}): Sqlite.Rows?
  for _, handle in ipairs(Store.databases()) do
    local rows, _ = handle:rows(sql, values)
    if rows ~= nil and #rows > 0 then return rows end
  end
  return nil
end

--- Returns a source of the static files carried in the executable's database (`payload` table). This includes files
--- under `cmd/<name>/static/` and any files under `static/` not shadowed by them. Each file is read once and kept for
--- the life of the process, so memory grows to the total size of the files read. A program built without either
--- directory holds no files.
function Assets.embedded(): Assets.Source
  local held: mut {string:Assets.Asset} = {}
  return {
    get = function(_self: Assets.Source, path: string): (Assets.Asset) | (nil, Failure)
      local why = path_refusal(path)
      if why ~= nil then return miss(path, why) end
      local asset = held[path]
      if asset ~= nil then return asset end
      local rows = payload_query(
        "SELECT data, sha256, type, gzip, zstd " ..
          "FROM payload WHERE program = '' AND path = ?",
        { { text = path } })
      if rows == nil then return miss(path, "not held") end
      local row = rows[1]
      if row == nil then return miss(path, "not held") end
      local packed: string? = if row:null(4) then nil else row:bytes(4) end
      local squeezed: string? = if row:null(5) then nil else row:bytes(5) end
      asset = make(path, row:bytes(1),
        { sha256 = row:text(2), type = row:text(3), gzip = packed, zstd = squeezed })
      held[path] = asset
      return asset
    end,
    paths = function(_self: Assets.Source): {string}
      local rows = payload_query("SELECT path FROM payload WHERE program = '' ORDER BY path", {})
      local list: mut {string} = {}
      for i, row in ipairs(rows or {}) do
        list[i] = row:text(1)
      end
      return list
    end,
    dynamic = function(_self: Assets.Source): boolean return false end,
  }
end

--- Returns true if this program is a built executable, which carries its own database with its main module recorded.
--- The `cosmic` tool records no main module. A file run from source ([`internal.cosmic.source_run`]) is not a built
--- executable, even though the attached project projection records a `cmd/<name>/main.tl` main and holds every
--- program's static files. A test is not one either, even though its sealed database names that main and holds no
--- static files.
local function is_built(): boolean
  if source_run.script ~= nil or source_run.test ~= nil then return false end
  local main = Store.meta("main")
  return main ~= nil and main ~= ""
end

--- Returns a source that layers `sources` in order. A lookup returns the first source that holds the path, and a miss
--- returns the last source's failure. `paths` returns the sorted unique paths across all sources. The layered source
--- is dynamic if any source is dynamic. [`Assets.default`] uses this to layer a program's own static files over the
--- shared ones.
function Assets.layered(sources: {Assets.Source}): Assets.Source
  return {
    get = function(_self: Assets.Source, path: string): (Assets.Asset) | (nil, Failure)
      local last: Failure? = nil
      for _, source in ipairs(sources) do
        local asset, missed = source:get(path)
        if asset ~= nil then return asset end
        last = missed
      end
      if last ~= nil then return nil, last end
      return miss(path, "no layer holds it")
    end,
    paths = function(_self: Assets.Source): {string}
      local seen: mut {string:boolean} = {}
      local list: mut {string} = {}
      for _, source in ipairs(sources) do
        for _, path in ipairs(source:paths()) do
          if seen[path] == nil then
            seen[path] = true
            list[#list + 1] = path
          end
        end
      end
      table.sort(list)
      return list
    end,
    dynamic = function(_self: Assets.Source): boolean
      for _, source in ipairs(sources) do
        if source:dynamic() then return true end
      end
      return false
    end,
  }
end

--- Returns a source of the files in `source` under `prefix` (for example, "images/"), with `prefix` stripped from
--- each path. `get("a.png")` returns `source`'s "images/a.png" with "a.png" as its `path`. Raises if `prefix` is not
--- "" and does not end with "/".
function Assets.under(source: Assets.Source, prefix: string): Assets.Source
  if prefix ~= "" and prefix:sub(-1) ~= "/" then
    error(("assets: the prefix %q does not end in a slash"):format(prefix), 2)
  end
  return {
    get = function(_self: Assets.Source, path: string): (Assets.Asset) | (nil, Failure)
      local refusal = path_refusal(path)
      if refusal ~= nil then return miss(path, refusal) end
      local asset, why = source:get(prefix .. path)
      if asset == nil then return nil, why end
      return { ...asset, path = path }
    end,
    paths = function(_self: Assets.Source): {string}
      local list: mut {string} = {}
      for _, path in ipairs(source:paths()) do
        if path:sub(1, #prefix) == prefix and #path > #prefix then
          list[#list + 1] = path:sub(#prefix + 1)
        end
      end
      return list
    end,
    dynamic = function(_self: Assets.Source): boolean return source:dynamic() end,
  }
end

--- The files of `source` that `names` lists, and no other.
function Assets.only(source: Assets.Source, names: {string}): Assets.Source
  local listed: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    listed[name] = true
  end
  return {
    get = function(_self: Assets.Source, path: string): (Assets.Asset) | (nil, Failure)
      if listed[path] == nil then return miss(path, "not one of the names this source serves") end
      return source:get(path)
    end,
    paths = function(_self: Assets.Source): {string}
      local list: mut {string} = {}
      for _, path in ipairs(source:paths()) do
        if listed[path] ~= nil then list[#list + 1] = path end
      end
      return list
    end,
    dynamic = function(_self: Assets.Source): boolean return source:dynamic() end,
  }
end

--- Returns the directory of this program's own static files relative to the working directory (`cmd/spam/static` for
--- `spam`), or nil if the program is not a `cmd/<name>/main.tl`. A built program uses its recorded main module, and a
--- program run from source uses its own module. A file that is not a program's main (`cosmic app.tl`, as
--- [`Dev.supervise`] starts by default) returns nil even when the project contains programs, because which program it
--- serves is unknown.
function Assets.own_static(): string?
  local main = source_run.main or Store.meta("main")
  if main == nil then return nil end
  local name = main:match("^cmd%.([^%.]+)%.main$")
  if name == nil then return nil end
  return "cmd/" .. name .. "/static"
end

--- Returns the disk source for an app using `root` (defaulting to "static"). When `root` is nil, layers the program's
--- own directory ([`Assets.own_static`]) over it.
local function from_disk(root?: string): Assets.Source
  local shared = Assets.directory(root or "static")
  local own = if root == nil then Assets.own_static() else nil end
  if own == nil then return shared end
  return Assets.layered({ Assets.directory(own), shared })
end

--- Returns the asset source for an app:
--- - With `opts.dev`, reads `opts.root` from disk (defaulting to "static", relative to the working directory).
--- - Otherwise, for a built program, returns its embedded source. It serves only what it carries (nothing if built
---   without static files) and never an unrelated `static/` in the working directory.
--- - Otherwise, for a program run from source, reads from disk and logs one line.
---
--- When `opts.root` is omitted, the disk source layers `cmd/<name>/static/` over `static/`, matching a built program.
function Assets.default(opts?: Assets.DefaultOptions): Assets.Source
  local given = opts and opts.root
  if opts ~= nil and opts.dev == true then return from_disk(given) end
  if is_built() then return Assets.embedded() end
  local log = (opts and opts.log) or function(text: string)
    local _, _ = Fs.stderr:write(text .. "\n")
  end
  local own = if given == nil then Assets.own_static() else nil end
  local said = ("%q"):format(given or "static")
  if own ~= nil then said = ("%q over %s"):format(own, said) end
  log(("web: not a built program; serving %s from disk"):format(said))
  return from_disk(given)
end

return Assets
