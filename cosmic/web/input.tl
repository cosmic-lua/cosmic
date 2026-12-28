--- Reads request input (query, urlencoded form body, or JSON body) and binds it to a [`cosmic.shape`] spec,
--- collecting every field error. A typed route ([`Web.typed`]) calls these functions before a handler runs. A handler
--- on a plain route calls them itself.
---
---     local record Signup
---       email: string
---       age: integer?
---       news: boolean
---     end
---     local SIGNUP <const> = Shape.record_of("Signup")
---
---     local form = Input.form_into(req, SIGNUP, { secret = { "password" } })
---     local signup, bad = form.value, form.invalid
---     if signup == nil then
---       return render(req, bad)   -- bad.errors lists every field at once
---     end
---
--- A failure is an [`Input.Invalid`] value with a status, a one-line message, every [`Input.FieldError`], and the
--- submitted values. The statuses match the rest of the package:
---
--- - 400: input that cannot be decoded (a bad percent-escape, malformed JSON, or malformed multipart).
--- - 413: a body over its limit.
--- - 415: a wrong Content-Type.
--- - 422: a value that decodes but fails its spec.
---
--- A form, a query, and a path carry text, so the binder coerces values according to the spec:
---
--- - A scalar takes the last value sent for its name, so a hidden `0` before a checkbox's `1` works.
---   [`Input.Options.repeated`] = "error" refuses a repeat.
--- - `integer` accepts an optional sign and digits (with spaces and tabs trimmed) that fit in an integer. Hex, `1e3`,
---   and `1.0` are refused. `number` accepts digits with an optional fraction and exponent, and the number must be
---   finite. `boolean` accepts `true on 1 yes` or `false off 0 no ""`, in any case. `one_of` compares text, or reads
---   a listed number or boolean as its own kind.
--- - An absent `boolean` is false because an unchecked box sends nothing. `optional(boolean)` makes it nil. A value
---   of `""` is nil for any optional field except `string`, and "required" for any required field except `string` and
---   `boolean`.
--- - A `list` takes every value of its name in the order sent, reading each as the list's element. No values produce
---   an empty list. An element's error is named `tags.0`, counted from 0 like a JSON Pointer.
--- - A nested record reads `parent.child`, up to three levels below the top. An optional nested record is nil unless
---   a name starts with `parent.`. A form cannot carry a `map` or a `list` of records or lists. [`Input.check_spec`]
---   refuses them.
--- - A string with a NUL is refused. Names not listed by the spec are ignored, so `is_admin=1` binds nothing. Only a
---   strict record ([`Shape.Typed.strict`]) refuses unknown names, except `csrf_token`.
---
--- `csrf_token` is exempt from a strict record only at the top level, and a list element's name (`tags.0`) is not
--- checked for strictness. A `one_of` that lists `""` never binds from text: an empty value is "required" (or nil if
--- optional) before the list is checked.
---
--- A JSON body is checked like [`Shape.into`]. Each value that does not fit is an error, up to [`Shape.MOST_MISSES`].
--- A lenient record ([`Shape.Typed.lenient`]) reports only the first error. In a JSON client, read an error's
--- `pointer` instead of `field`, because the dotted `field` is ambiguous for a key containing `.`.
--- @public

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Fields = require("cosmic.http.fields")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Multipart = require("cosmic.http.multipart")
local Rand = require("cosmic.rand")
local Request = require("cosmic.web.request")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Types = require("cosmic.web.types")
local Url = require("cosmic.url")
local sys = require("cosmic.sys")
local Failure = require("cosmic.failure")

local record Input
  --- One refused field: see [`Types.FieldError`].
  type FieldError = Types.FieldError
  --- Input that was refused: see [`Types.Invalid`].
  type Invalid = Types.Invalid
  --- What the readers and binders take: see [`Types.InputOptions`].
  type Options = Types.InputOptions

  --- A Content-Type read by [`Input.media_type`]: see [`Fields.MediaType`].
  type MediaType = Fields.MediaType

  --- The urlencoded body once decoded, kept on the request by
  --- [`Input.form`] so that a middleware and the handler share one decode.
  FORM: Types.Key<Url.Query>
  --- The JSON body once decoded, kept the same way by [`Input.json`].
  JSON: Types.Key<Json.Value>
  --- The body limit when `max_bytes` is not given, 64 KiB.
  DEFAULT_MAX: integer
  --- The body limit of [`Input.multipart`] when `max_bytes` is not given,
  --- 16 MiB.
  DEFAULT_MULTIPART_MAX: integer

  --- A file part of a multipart body, spooled to disk.
  record Upload
    --- The name of the form field it came in.
    field: string
    --- The client's filename cut to its last path component: to show a
    --- person, never to name a file or build a path.
    filename: string
    --- The Content-Type the client claimed ("text/plain" when absent). It is a claim, not a fact about the bytes.
    --- Check it before serving the file with this type.
    content_type: string
    --- How many bytes the file holds.
    size: integer
    --- Where the bytes are: a file of this process's user, mode 0600, under a
    --- random name. It is removed when the request ends, so a handler that
    --- keeps the file moves it ([`Fs.rename`]) first.
    path: string
  end

  --- A multipart body, read.
  record Multipart
    --- The text parts, as a urlencoded form's pairs are, in the order sent.
    fields: Url.Query
    --- The file parts by field name, in the order sent. A file input left
    --- blank (an empty filename and no bytes) is not here.
    files: {string:{Input.Upload}}
    --- How many bytes the body held.
    mut size: integer
    --- Removes the spooled files (and the directory made for them), now
    --- rather than when the request ends. It is safe to call twice and
    --- when a file is gone.
    discard: function(Multipart)
  end
end

Input.FORM = Request.key("input.form")
Input.JSON = Request.key("input.json")

--- The multipart body once read, kept on the request so that a middleware,
--- [`Input.form`] and the handler share one read and one set of files.
local MULTIPART <const>: Types.Key<Types.Parsed<Input.Multipart>> = Request.key("input.multipart")

--- The largest body read unless told: a form or a JSON document, not an
--- upload.
local DEFAULT_MAX <const> = 64 * 1024
Input.DEFAULT_MAX = DEFAULT_MAX

local DEFAULT_MULTIPART_MAX <const> = 16 * 1024 * 1024
Input.DEFAULT_MULTIPART_MAX = DEFAULT_MULTIPART_MAX

local DEFAULT_FILE_MAX <const> = 8 * 1024 * 1024
local DEFAULT_FIELD_MAX <const> = 1024 * 1024
local DEFAULT_FILES <const> = 10
local DEFAULT_PARTS <const> = 100

--- Stored on the request as `body_failure` when a body read exceeds its limit. Uses code 413 to match the server's
--- own limit failure. A read of [`counted`] fails with this exact table.
local OVER_LIMIT <const> = Failure.coded("http: the body is longer than limits.body_bytes", 413)

--- The deepest nesting of records below the top one a form can carry.
local MAX_DEPTH <const> = 3

--- The names the web layer itself consumes, which a strict record
--- accepts.
local RESERVED <const>: {string:boolean} = { csrf_token = true }

local function stop(status: integer, source: string, field: string, code: string, message: string,
                    pointer?: string): Types.Invalid
  return { status = status, message = message, errors = {
    { source = source, field = field, code = code, message = message, pointer = pointer },
  } }
end

--- The line that stands for `errors`: the first, and how many more.
local function summary(errors: {Types.FieldError}): string
  local first = assert(errors[1], "an Invalid carries at least one error")
  local line = if first.field ~= "" then (first.field .. ": " .. first.message) else first.message end
  if #errors > 1 then line = line .. (" (and %d more)"):format(#errors - 1) end
  return line
end

local function invalid(status: integer, errors: {Types.FieldError}, submitted?: Url.Query): Types.Invalid
  return { status = status, message = summary(errors), errors = errors, submitted = submitted }
end

--- A copy of `q` without the names in `secret`.
local function without(q: Url.Query, secret: {string}?): Url.Query
  local hidden: mut {string:boolean} = {}
  for _, name in ipairs(secret or {}) do
    hidden[name] = true
  end
  local out: Url.Query = { pairs = {}, by_name = {} }
  for _, pair in ipairs(q.pairs) do
    if hidden[pair.name] ~= true then
      out.pairs[#out.pairs + 1] = { name = pair.name, value = pair.value }
      if out.by_name[pair.name] == nil then out.by_name[pair.name] = {} end
      local list = assert(out.by_name[pair.name])
      list[#list + 1] = pair.value
    end
  end
  return out
end

--- Parses the Content-Type header of `req`. Returns the media type and its parameters; `essence`
--- is "" when none was sent.
function Input.media_type(req: Types.Request): Input.MediaType
  return Fields.media_type(req.headers["content-type"])
end

--- Whether the request has a body: a chunked one always does.
local function has_body(req: Types.Request): boolean
  local length = req.raw.length
  return length == nil or length > 0
end

--- Whether the charset parameter is absent or UTF-8.
local function utf8_charset(params: {string:string}): boolean
  local charset = params["charset"]
  return charset == nil or charset:lower() == "utf-8"
end

--- Returns a 415 if the body is not `kind` ("form", "json", or "multipart"), or nil if it matches (in UTF-8 or with
--- no charset).
local function wrong_type(req: Types.Request, kind: string): Types.Invalid?
  local type_ = Input.media_type(req)
  local media, params = type_.essence, type_.params
  if kind == "multipart" then
    if media == "multipart/form-data" then return nil end
    return stop(415, "body", "", "content_type", if media == "" then
      "the body needs a Content-Type of multipart/form-data" else
      ("a Content-Type of multipart/form-data is needed, not " .. media) end)
  end
  local good: boolean
  if kind == "form" then
    good = media == "application/x-www-form-urlencoded"
  else
    good = media == "application/json" or (media:find("^application/[^/;]+%+json$") ~= nil)
  end
  if good and utf8_charset(params) then return nil end
  local wanted = if kind == "form" then "application/x-www-form-urlencoded" else "application/json" end
  if good then
    return stop(415, "body", "", "content_type",
      ("a charset of utf-8 is needed, not %s, for %s"):format(params["charset"], media))
  end
  return stop(415, "body", "", "content_type", if media == "" then
    ("the body needs a Content-Type of " .. wanted) else
    ("a Content-Type of " .. wanted .. " is needed, not " .. media) end)
end

--- Maps a failed body read to an Invalid status and code using the failure's code (the server's 413 past its limit)
--- and kind, not its text.
local function read_failed(why: Failure): Types.Invalid
  if why.code == 413 then
    return stop(413, "body", "", "too_large", "the body is too large")
  elseif why.kind == "timeout" then
    return stop(408, "body", "", "malformed", "the body came too slowly")
  end
  return stop(400, "body", "", "malformed", (tostring(why):gsub("^http: ", "")))
end

local function too_large(limit: integer): Types.Invalid
  return stop(413, "body", "", "too_large", ("the body is over the limit, max_bytes = %d"):format(limit))
end

--- Reads at most `limit` bytes of the body of `req` as text, keeps it on the request, and puts it back for a later
--- reader. Returns nil and why when the body is the wrong kind, too long, or unreadable.
local function body_text(req: Types.Request, kind: string, opts: Types.InputOptions?
): string?, Types.Invalid?
  local limit = (opts and opts.max_bytes) or DEFAULT_MAX
  if has_body(req) then
    local wrong = wrong_type(req, kind)
    if wrong ~= nil then return nil, wrong end
  end
  local length = req.raw.length
  if length ~= nil and length > limit then return nil, too_large(limit) end
  local cached = req.body_text
  local data: string
  if cached ~= nil then
    data = cached
  else
    local body_failure = req.body_failure
    if body_failure ~= nil then return nil, read_failed(body_failure) end
    local read, over = Stream.read_at_most(req.raw.body, limit)
    if read == nil then
      req.body_failure = over
      return nil, read_failed(over)
    end
    data = read
    if over then
      -- The stream is spent past the limit: a later reader, whatever its
      -- limit, must not take the truncated bytes for the body.
      req.body_failure = OVER_LIMIT
      return nil, too_large(limit)
    end
    req.body_text = data
    req.raw.body = Stream.from_string(data)
  end
  -- A body kept by an earlier reader may be over this one's limit.
  if #data > limit then return nil, too_large(limit) end
  if not utf8.len(data) then
    return nil, stop(400, "body", "", "utf8", "the body is not valid UTF-8")
  end
  return data, nil
end

--- Bytes read from the body, and from a part, at a time.
local CHUNK <const> = 16384

--- `name`, a client's text, fit for a message: plain bytes and short.
local function shown(name: string): string
  local plain = name:sub(1, 40):gsub("[^%w _.%-]", "?")
  return plain .. (if #name > 40 then "..." else "" end)
end

--- Maps a failed multipart body read to an Invalid status and code. A parser refusal is a malformed client body. A
--- failure from the body's source (`of_source`) uses that source's error (see [`read_failed`]).
local function multipart_failed(why: Failure, limit: integer, of_source: boolean): Types.Invalid
  if why == OVER_LIMIT then
    return stop(413, "body", "", "too_large", ("the body is over the limit, max_bytes = %d"):format(limit))
  end
  if of_source then return read_failed(why) end
  return stop(400, "body", "", "malformed", tostring(why))
end

--- What a Reader that counts ([`counted`]) has done so far.
local record Passed
  --- The bytes it passed.
  mut bytes: integer
  --- What it failed with, once it has.
  mut failure?: Failure
end

--- A Reader over `source` that fails with [`OVER_LIMIT`] when it would pass `limit` bytes.
local class Counted is Stream.Reader
  source: Stream.Reader
  limit: integer
  passed: Passed

  function read(self, max?: integer): (string | false) | (nil, Failure)
    local passed = self.passed
    local chunk, why = self.source:read(math.min(max or CHUNK, self.limit + 1 - passed.bytes))
    if chunk == nil then
      passed.failure = why
      return nil, why
    end
    if chunk == false then return false end
    passed.bytes = passed.bytes + #chunk
    if passed.bytes > self.limit then
      passed.failure = OVER_LIMIT
      return nil, OVER_LIMIT
    end
    return chunk
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A Reader of nothing whose `close` discards what `upload` holds.
local class Discarding is Stream.Reader
  upload: Input.Multipart

  function read(self, _max?: integer): (string | false) | (nil, Failure)
    return false
  end

  function close(self): (true) | (nil, Failure)
    self.upload:discard()
    return true
  end
end

--- A [`Counted`] over `source`, and what it passed so far.
local function counted(source: Stream.Reader, limit: integer): Stream.Reader, Passed
  local passed: Passed = { bytes = 0 }
  local reader: Counted = { source = source, limit = limit, passed = passed, skip = nil }
  return reader, passed
end

--- The file an upload is being written to, where the closer of a killed
--- task can reach it.
local record Spool
  mut writer?: Stream.FileWriter
end

--- What a multipart read has spooled so far: the uploads kept, and the
--- private directory made for them when the caller named none.
local record Spooled
  mut kept: mut {Input.Upload}
  mut made?: string
end

--- Reads and caches the multipart body of `req`, up to `limit` bytes. Text parts stay in memory, and each file part
--- spools to disk as it arrives. A part over its cap ends the read at once. Memory is bounded by the parser's buffer
--- and the text parts' caps, not by the body size.
local function read_multipart(req: Types.Request, limit: integer, opts: Types.InputOptions?
): Types.Parsed<Input.Multipart>
  local cached = req:get(MULTIPART)
  if cached ~= nil then
    local cached_value = cached.value
    if cached_value ~= nil and cached_value.size > limit then
      return { invalid = stop(413, "body", "", "too_large",
        ("the body is over the limit, max_bytes = %d"):format(limit)) }
    end
    return cached
  end
  local function remember(result: Types.Parsed<Input.Multipart>): Types.Parsed<Input.Multipart>
    req:set(MULTIPART, result)
    return result
  end
  local wrong = wrong_type(req, "multipart")
  if wrong ~= nil then return remember({ invalid = wrong }) end
  local header = (req.headers["content-type"] or ""):lower()
  local _, named = header:gsub(";%s*boundary%s*=", "")
  local boundary = Input.media_type(req).params["boundary"]
  if boundary == nil or named ~= 1 then
    return remember({ invalid = stop(400, "body", "", "malformed",
      "the Content-Type needs exactly one boundary") })
  end
  local length = req.raw.length
  if length ~= nil and length > limit then
    -- Not kept: nothing is read yet, and a reader with a higher limit may
    -- still take the body.
    return { invalid = stop(413, "body", "", "too_large",
      ("the body is over the limit, max_bytes = %d"):format(limit)) }
  end
  local body_failure = req.body_failure
  if body_failure ~= nil then return { invalid = read_failed(body_failure) } end

  local max_file = (opts and opts.max_file_bytes) or DEFAULT_FILE_MAX
  local max_field = (opts and opts.max_field_bytes) or DEFAULT_FIELD_MAX
  local max_files = (opts and opts.max_files) or DEFAULT_FILES
  local max_parts = (opts and opts.max_parts) or DEFAULT_PARTS
  local dir = opts and opts.dir
  -- A crash leaves its spooled files in `opts.dir`, whole or half
  -- written: Input.sweep_uploads removes them. A private directory under the temp directory is the
  -- system's to clean.
  local spooled: Spooled = { kept = {} }
  local fields: Url.Query = { pairs = {}, by_name = {} }
  local files: mut {string: mut {Input.Upload}} = {}
  local m: Input.Multipart = { fields = fields, files = files, size = 0,
    discard = function(_self: Input.Multipart)
      for _, upload in ipairs(spooled.kept) do
        local _, _ = Fs.remove(upload.path)
      end
      spooled.kept = {}
      local made = spooled.made
      if made ~= nil then
        local _, _ = Fs.remove_tree(made)
        spooled.made = nil
      end
    end }
  -- A task killed while it waits for the body (a client that went away)
  -- runs no code after the wait, only its pending closes: they remove what
  -- is spooled so far.
  local settled = false
  local spooling: Spool = {}
  local _unwinding <close> = Defer.new(function()
    if settled then return end
    local writer = spooling.writer
    if writer ~= nil then
      local _, _ = writer:abort()
    end
    m:discard()
  end)
  -- The body is spent from here, whatever the outcome: a later reader of
  -- the bytes is told so, not given an empty body.
  local source, passed = counted(req.raw.body, limit)
  if req.body_text == nil then
    req.body_failure = Failure.new("http: the multipart body was already read")
  end
  local function stop_with(invalid_: Types.Invalid): Types.Parsed<Input.Multipart>
    m:discard()
    return remember({ invalid = invalid_ })
  end
  -- Records a source failure (limit or timeout) for later body readers. If the parser refused the bytes, later
  -- readers keep the already-read failure.
  local function read_stopped(why: Failure): Types.Parsed<Input.Multipart>
    local of_source = why == passed.failure
    if req.body_text == nil and of_source then
      -- The limit is this read's, which the caller may have set, not the server's.
      req.body_failure = if why == OVER_LIMIT then
        Failure.coded(("http: the multipart body was over the limit, max_bytes = %d"):format(limit), 413)
        else why end
    end
    return stop_with(multipart_failed(why, limit, of_source))
  end
  local function storage_failed(why: string): Types.Parsed<Input.Multipart>
    m:discard()
    error("input: cannot store an upload: " .. why, 0)
  end

  local reader, bad = Multipart.reader(source, { boundary = boundary, max_parts = max_parts + 1 })
  if reader == nil then return stop_with(stop(400, "body", "", "malformed", tostring(bad))) end
  local parts = 0
  while true do
    local part, why = reader:next()
    if part == nil then return read_stopped(why) end
    if part == false then break end
    parts = parts + 1
    if parts > max_parts then
      return stop_with(stop(413, "body", "", "too_many", ("the body has more than %s"):format(String.counted(max_parts, "part"))))
    end
    if part.filename ~= nil then
      if #spooled.kept >= max_files then
        return stop_with(stop(413, "body", "", "too_many", ("the body has more than %s"):format(String.counted(max_files, "file"))))
      end
      -- The first bytes decide whether this is a file: a browser's blank
      -- file input is a part with no filename and no bytes, which keeps
      -- nothing and makes no directory.
      local first, fwhy = part.body:read(CHUNK)
      if first == nil then return read_stopped(fwhy) end
      if first ~= false or part.filename ~= "" then
        local into: string
        if dir == nil then
          local made_dir, trouble = Fs.mkdtemp("cosmic-upload-")
          if made_dir == nil then return storage_failed(tostring(trouble)) end
          spooled.made = made_dir
          dir = made_dir
          into = made_dir
        else
          into = dir
        end
        local path = into .. "/" .. Codec.hex((assert(Rand.entropy(16))))
        local writer, trouble = Stream.create(path, 384)
        if writer == nil then return storage_failed(tostring(trouble)) end
        spooling.writer = writer
        local size = 0
        local verdict, detail = "ok", ""
        local chunk: string | false = first
        local rwhy: Failure? = nil
        while chunk ~= false do
          size = size + #chunk
          if size > max_file then
            verdict = "over"
            break
          end
          local wrote, wwhy = writer:write(chunk)
          if not wrote then
            verdict, detail = "disk", tostring(wwhy)
            break
          end
          local more, more_why = part.body:read(CHUNK)
          if more == nil then
            rwhy = more_why
            break
          end
          chunk = more
        end
        if verdict == "ok" and rwhy ~= nil then verdict = "source" end
        if verdict == "ok" then
          local closed, cwhy = writer:close()
          if not closed then verdict, detail = "disk", tostring(cwhy) end
        else
          local _, _ = writer:abort()
        end
        spooling.writer = nil
        if verdict == "disk" then return storage_failed(detail) end
        if verdict == "source" and rwhy ~= nil then
          return read_stopped(rwhy)
        end
        if verdict == "over" then
          return stop_with(stop(413, "body", "", "too_large",
            ("the file %s is over the limit, max_file_bytes = %d"):format(shown(part.name), max_file)))
        end
        local upload: Input.Upload = { field = part.name, filename = part.filename,
          content_type = part.content_type, size = size, path = path }
        spooled.kept[#spooled.kept + 1] = upload
        if files[part.name] == nil then files[part.name] = {} end
        local list = assert(files[part.name])
        list[#list + 1] = upload
      end
    else
      local pieces: mut {string} = {}
      local size = 0
      while true do
        local chunk, rwhy = part.body:read(CHUNK)
        if chunk == nil then return read_stopped(rwhy) end
        if chunk == false then
          break
        end
        size = size + #chunk
        if size > max_field then
          return stop_with(stop(413, "body", "", "too_large",
            ("the field %s is over the limit, max_field_bytes = %d"):format(shown(part.name), max_field)))
        end
        pieces[#pieces + 1] = chunk
      end
      local value = table.concat(pieces)
      local charset = (Fields.media_type(part.content_type).params["charset"] or ""):lower()
      if charset == "iso-8859-1" or charset == "latin1" then
        value = value:gsub("[\128-\255]", function(c: string): string
          return utf8.char(String.byte_at(c, 1))
        end)
      elseif charset ~= "" and charset ~= "utf-8" and charset ~= "us-ascii" then
        return stop_with(stop(415, "body", "", "content_type",
          ("the field %s is in a charset other than UTF-8 and ISO-8859-1"):format(shown(part.name))))
      elseif not utf8.len(value) then
        return stop_with(stop(400, "body", "", "utf8", ("the field %s is not valid UTF-8"):format(shown(part.name))))
      end
      fields.pairs[#fields.pairs + 1] = { name = part.name, value = value }
      if fields.by_name[part.name] == nil then fields.by_name[part.name] = {} end
      local list = assert(fields.by_name[part.name])
      list[#list + 1] = value
    end
  end
  local _, _ = reader:close()
  settled = true
  m.size = passed.bytes
  if #spooled.kept > 0 or spooled.made ~= nil then
    -- The app closes a request's bodies when the handler has returned, or
    -- once a reply that streams a Reader is written: the files go with
    -- them.
    local cleanup: Discarding = { upload = m, skip = nil }
    req.cleanups[#req.cleanups + 1] = cleanup
  end
  return remember({ value = m })
end

--- Returns the decoded query string of `req`, or status 400. A query is not read leniently. Without `opts`, the
--- decoded query is kept on `req` and shared with [`Types.Request.query`]. `opts` is what [`Url.decode_query`] takes.
function Input.query(req: Types.Request, opts?: Url.QueryOptions): Types.Parsed<Url.Query>
  local q, why: Url.Query?, Failure?
  if opts == nil then
    q, why = req:query()
  else
    q, why = Url.decode_query(req.query_string, opts)
  end
  if q == nil then return { invalid = stop(400, "query", "", "malformed", tostring(why)) } end
  return { value = q }
end

--- Decodes the form body of `req` and returns it, or status 400, 408, 413 or 415. It accepts
--- `application/x-www-form-urlencoded` (charset UTF-8 or none) up to `opts.max_bytes` (64 KiB). The body is read
--- once. The decoded form is kept under [`Input.FORM`], and the bytes in `req:bytes()` and `req.raw.body`, so
--- middleware and handlers can both read it. A request with no body is an empty form. A `multipart/form-data` body is
--- read with [`Input.multipart`], also up to `opts.max_bytes` (64 KiB), and its text parts become the form.
function Input.form(req: Types.Request, opts?: Types.InputOptions): Types.Parsed<Url.Query>
  if has_body(req) and Input.media_type(req).essence == "multipart/form-data" then
    local seen = req:get(Input.FORM)
    if seen ~= nil then return { value = seen } end
    local got = read_multipart(req, (opts and opts.max_bytes) or DEFAULT_MAX, opts)
    local got_invalid = got.invalid
    if got_invalid ~= nil then return { invalid = got_invalid } end
    local fields = assert(got.value).fields
    req:set(Input.FORM, fields)
    return { value = fields }
  end
  local text, bad = body_text(req, "form", opts)
  if text == nil then return { invalid = bad } end
  local cached = req:get(Input.FORM)
  if cached ~= nil then return { value = cached } end
  local q, why = Url.decode_query(text)
  if q == nil then return { invalid = stop(400, "form", "", "malformed", tostring(why)) } end
  req:set(Input.FORM, q)
  return { value = q }
end

--- Reads the `multipart/form-data` body of `req` once, up to `opts.max_bytes` (16 MiB), and keeps the result on
--- `req`. Text parts become form pairs. Each file part is spooled to its own file as it arrives, so memory holds only
--- the parser buffer and text parts, not the upload.
---
--- When the handler returns, the app closes the request's bodies and removes the spooled files.
--- [`Input.Multipart.discard`] removes them earlier. For a reply that streams a Reader body ([`Web.stream`]), the
--- files stay until the server writes and closes the reply, so a handler can stream an upload back. A handler that
--- keeps a file must move it first. Nothing the client sends names a file.
---
--- Refused statuses:
--- - 415 for another Content-Type.
--- - 400 for a malformed multipart body: a missing, repeated or bad boundary, a part without a name, a header or
---   filename the parser refuses, a text part that is not UTF-8, or a body that ends early.
--- - 413 over `max_bytes`, a file over `max_file_bytes` (8 MiB), a text part over `max_field_bytes` (1 MiB), more
---   than `max_files` (10) files, or more than `max_parts` (100) parts.
--- - 408 for a body that arrives too slowly.
---
--- A text part in ISO-8859-1 is converted. Another charset is refused with 415. Reading spends the body:
--- `req:bytes()` fails afterward unless it was read first.
---
--- The server's own limit applies first. The server responds 413 before any handler runs if a body exceeds it, so a
--- higher `max_bytes` has no effect. That limit is the route's `body_limit` ([`Web.RouteOptions`]), or
--- [`Web.serve`]'s `limits.body_bytes` (1 MiB) if the route sets none. Give an upload route a `body_limit` at least
--- as high as its `max_bytes`.
---
--- A body read past a limit is spent. If an earlier reader with a lower limit hits that limit (for example,
--- [`Input.form`] on a body without Content-Length), a later reader with a higher limit still gets 413 naming the
--- earlier limit. If a body's Content-Length is over a limit, it is refused without being read, so a later reader
--- with a higher limit can still read it. `opts` sets the limits and `dir`.
function Input.multipart(req: Types.Request, opts?: Types.InputOptions): Types.Parsed<Input.Multipart>
  return read_multipart(req, (opts and opts.max_bytes) or DEFAULT_MULTIPART_MAX, opts)
end

--- Decodes the JSON body of `req` with [`Json.decode`], reading `null` as [`Json.null`] (which [`Shape.into`] treats
--- as missing) and limiting nesting to 32. The Content-Type must be `application/json` or `application/*+json` with
--- charset UTF-8 or none. A cross-site HTML form cannot send that Content-Type, so a JSON endpoint that requires it
--- cannot be triggered by a form post. The body is read once and kept on `req` like [`Input.form`], with the decoded
--- value under [`Input.JSON`]. Returns the value, or status 400, 408, 413, 415, or 422 for an empty body.
function Input.json(req: Types.Request, opts?: Types.InputOptions): Types.Parsed<Json.Value>
  local text, bad = body_text(req, "json", opts)
  if text == nil then return { invalid = bad } end
  local cached = req:get(Input.JSON)
  if cached ~= nil then return { value = cached } end
  if text == "" then
    return { invalid = stop(422, "body", "", "required", "a JSON body is required", "") }
  end
  local value, why = Json.decode(text, { null_value = Json.null, max_depth = 32 })
  if value == nil then
    return { invalid = stop(400, "body", "", "json", tostring(why)) }
  end
  req:set(Input.JSON, value)
  return { value = value }
end

--- The integer `text` spells, or nil.
local function parse_integer(text: string): integer?
  local s = Fields.trim(text)
  local sign, digits = s:match("^([+-]?)(%d+)$")
  if sign == nil or digits == nil then return nil end
  digits = digits:gsub("^0+", "")
  local top = if sign == "-" then "9223372036854775808" else "9223372036854775807" end
  if #digits > #top or (#digits == #top and digits > top) then return nil end
  return math.tointeger(tonumber(s))
end

--- The finite number `text` spells, or nil.
local function parse_number(text: string): number?
  local s = Fields.trim(text)
  local body = s:gsub("^[+-]", "", 1)
  local mantissa, exponent = body:match("^([%d.]+)[eE]([+-]?%d+)$")
  if mantissa == nil then mantissa = body end
  if not (mantissa:find("^%d+$") or mantissa:find("^%d*%.%d+$")) then return nil end
  if exponent ~= nil and #exponent:gsub("^[+-]", "") > 6 then return nil end
  local n = tonumber(s)
  if n == nil or n ~= n or n == math.huge or n == -math.huge then return nil end
  return n
end

local TRUE <const>: {string:boolean} = { ["true"] = true, on = true, ["1"] = true, yes = true }
local FALSE <const>: {string:boolean} = { ["false"] = true, off = true, ["0"] = true, no = true, [""] = true }

local function parse_boolean(text: string): boolean?
  local s = text:lower()
  if TRUE[s] == true then return true end
  if FALSE[s] == true then return false end
  return nil
end

--- Where a binder is, and what it found.
local record Walk
  q: Url.Query
  source: string
  repeated: boolean
  errors: mut {Types.FieldError}
end

local function refuse(w: Walk, field: string, code: string, message: string)
  w.errors[#w.errors + 1] = { source = w.source, field = field, code = code, message = message }
end

local function listed(spec: Shape.Node): string
  local parts: mut {string} = {}
  for i, v in ipairs(assert(spec.values)) do
    parts[i] = tostring(v)
  end
  return table.concat(parts, ", ")
end

--- The value `text` spells for the scalar `spec`, or nil with the error
--- recorded.
local function coerce(w: Walk, field: string, spec: Shape.Node, text: string): Json.Value?
  local kind = spec.kind
  if kind == "string" or kind == "any" then
    if text:find("\0", 1, true) then
      refuse(w, field, "type", "must not contain a NUL byte")
      return nil
    end
    return text
  elseif kind == "integer" then
    local n = parse_integer(text)
    if n == nil then refuse(w, field, "integer", "must be a whole number") end
    return n
  elseif kind == "number" then
    local n = parse_number(text)
    if n == nil then refuse(w, field, "number", "must be a number") end
    return n
  elseif kind == "boolean" then
    local b = parse_boolean(text)
    if b == nil then
      refuse(w, field, "boolean", "must be true or false")
      return nil
    end
    return b
  elseif kind == "one_of" then
    for _, want in ipairs(assert(spec.values)) do
      if want is string then
        if text == want then return want end
      elseif want is boolean then
        if parse_boolean(text) == want then return want end
      elseif want is integer then
        if parse_integer(text) == want then return want end
      else
        if parse_number(text) == want then return want end
      end
    end
    refuse(w, field, "one_of", "must be one of " .. listed(spec))
    return nil
  end
  error(("input: %s cannot be read from text, at %q"):format(kind, field), 0)
end

--- The value of the scalar `field`, given the text sent for it or nil.
local function scalar(w: Walk, field: string, spec: Shape.Node, text: string?): Json.Value?
  local kind = spec.kind
  if text == nil or (text == "" and kind ~= "string" and kind ~= "any") then
    if spec.optional then return nil end
    if kind == "boolean" then return false end
    refuse(w, field, "required", "is required")
    return nil
  end
  return coerce(w, field, spec, text)
end

--- The names of `fields` in byte order, which is the order a record's fields are bound and checked in.
local function sorted_names(fields: {string: Shape.Node}): {string}
  local names: mut {string} = {}
  for name in pairs(fields) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

--- The binders of a record's fields, each of which may call the other.
local record Bind
end

--- Whether some name starts with `prefix` and a dot.
local function nested_present(q: Url.Query, prefix: string): boolean
  local head = prefix .. "."
  for name in pairs(q.by_name) do
    if name:sub(1, #head) == head then return true end
  end
  return false
end

local function bind_list(w: Walk, field: string, spec: Shape.Node): Json.Value?
  local values = w.q.by_name[field]
  if values == nil then
    if spec.optional then return nil end
    return Json.array()
  end
  -- An item absent without an error (an optional element read from empty text) becomes null, which a spec treats as
  -- missing. [`Shape.sparse_list`] admits it, and handlers see it at its position.
  local out: mut {Json.Value} = {}
  local of = assert(spec.of)
  for i, text in ipairs(values) do
    local item = scalar(w, field .. "." .. tostring((i - 1)), of, text)
    out[i] = if item ~= nil then item else Json.null end
  end
  return Json.array(out)
end

function Bind.node(w: Walk, field: string, spec: Shape.Node, depth: integer): Json.Value?
  local kind = spec.kind
  if kind == "record" then
    if spec.optional and not nested_present(w.q, field) then return nil end
    return Bind.record(w, field, spec, depth + 1)
  elseif kind == "list" then
    return bind_list(w, field, spec)
  elseif kind == "map" then
    error(("input: %s is a map, which text cannot carry: see Input.check_spec"):format(field), 0)
  end
  local values = w.q.by_name[field]
  if values ~= nil and #values > 1 and w.repeated then
    refuse(w, field, "repeated", "was sent more than once")
    return nil
  end
  return scalar(w, field, spec, values and values[#values])
end

--- The first component of `name` after `prefix` and a dot, or nil where
--- `name` is not below `prefix`.
local function component(name: string, prefix: string): string?
  local rest = name
  if prefix ~= "" then
    local head = prefix .. "."
    if name:sub(1, #head) ~= head then return nil end
    rest = name:sub(#head + 1)
  end
  return (rest:match("^([^.]*)"))
end

function Bind.record(w: Walk, prefix: string, spec: Shape.Node, depth: integer): {string: Json.Value}
  local fields = assert(spec.fields)
  local names = sorted_names(fields)
  if spec.strict == true then
    local unknown: mut {string} = {}
    local seen: mut {string:boolean} = {}
    for name in pairs(w.q.by_name) do
      local part = component(name, prefix)
      if part ~= nil and fields[part] == nil and not (prefix == "" and RESERVED[part] == true) and seen[name] ~= true then
        seen[name] = true
        unknown[#unknown + 1] = name
      end
    end
    table.sort(unknown)
    for _, name in ipairs(unknown) do
      refuse(w, name, "unknown", "is not a known field")
    end
  end
  local out: mut {string: Json.Value} = {}
  for _, name in ipairs(names) do
    local field = if prefix == "" then name else prefix .. "." .. name end
    local value = Bind.node(w, field, assert(fields[name], "a record spec's names are all in its fields"), depth)
    if value ~= nil then out[name] = value end
  end
  return out
end

--- The scalar kinds [`coerce`] reads from text.
local SCALARS <const>: {string:boolean} = {
  string = true, any = true, integer = true, number = true, boolean = true, one_of = true,
}

--- Why `spec` cannot be carried by `source`, or "" when it can.
local function check_node(spec: Shape.Node, field: string, source: string, depth: integer): string
  -- A spec built by unchecked code may hold any kind. Converting it to text keeps the checks below from relying on
  -- type narrowing.
  local kind = tostring(spec.kind)
  local at = if field == "" then "the spec" else ("field " .. field) end
  if not (SCALARS[kind] == true or kind == "map" or kind == "record" or kind == "list") then
    return ("input: %s of a %s is of kind %s, which text cannot carry"):format(at, source, kind)
  end
  if kind == "map" then
    return ("input: %s of a %s is a map, which text cannot carry"):format(at, source)
  elseif kind == "record" then
    if source == "path" and field ~= "" then
      return ("input: %s of a path is a record: a path holds strings, integers, booleans and one_of"):format(at)
    end
    if depth > MAX_DEPTH + 1 then
      return ("input: %s of a %s nests records deeper than %d"):format(at, source, MAX_DEPTH)
    end
    local fields = assert(spec.fields)
    for _, name in ipairs(sorted_names(fields)) do
      local child = assert(fields[name], "a record spec's names are all in its fields")
      local trouble = check_node(child, if field == "" then name else field .. "." .. name end, source, depth + 1)
      if trouble ~= "" then return trouble end
    end
  elseif kind == "list" then
    local of = tostring(assert(spec.of).kind)
    if source == "path" then
      return ("input: %s of a path is a list: a path holds one value per name"):format(at)
    end
    if of == "list" or of == "record" or of == "map" then
      return ("input: %s of a %s is a list of %ss, which text cannot carry"):format(at, source, of)
    end
    if SCALARS[of] ~= true then
      return ("input: %s of a %s is a list of kind %s, which text cannot carry"):format(at, source, of)
    end
  elseif source == "path" and (kind == "number" or kind == "any" or spec.optional) then
    return ("input: %s of a path must be a string, integer, boolean or one_of, and present"):format(at)
  end
  return ""
end

--- Returns the node `spec` describes, giving the fields a record's text is bound from. Only [`Shape.record_of`]
--- builds a spec that describes a node. The binders run the spec's check on the result last, so the result's type
--- never relies on this node.
function Input.described<T>(spec: Shape.Spec<T>, what?: string): Shape.Node
  local describe = spec.describe
  if describe == nil then
    error(("input: %s is not a record spec: only Shape.record_of builds one that lists its fields"):format(
      what or "the spec"), 2)
  end
  return describe()
end

--- Raises, naming the field, unless `source` can carry `spec`. `source` is "path", "query", "form" or "body".
---
--- - "query" and "form" carry a record of strings, integers, numbers, booleans, `one_of`, lists of those, and records
---   of the same nested three deep. A `map`, a list of records, and any other kind cannot be read from text.
--- - "path" carries only a string, integer, boolean or `one_of` per name, none optional.
--- - "body" (JSON) carries any spec.
---
--- A typed route ([`Web.typed`]) calls this when a route is registered, so a spec that text cannot satisfy fails at
--- startup.
function Input.check_spec(spec: Shape.Node, source: string)
  if source ~= "path" and source ~= "query" and source ~= "form" and source ~= "body" then
    error(("input: %q is not a source: path, query, form or body"):format(tostring(source)), 2)
  end
  if source == "body" then return end
  if spec.kind ~= "record" then
    error(("input: a %s binds to a record, not a %s"):format(source, spec.kind), 2)
  end
  local trouble = check_node(spec, "", source, 1)
  if trouble ~= "" then error(trouble, 2) end
end

--- The value `steps` lead to, as a dotted field name: an element's index is counted from 0.
local function dotted(steps: {string | integer}): string
  local parts: mut {string} = {}
  for i, step in ipairs(steps) do
    parts[i] = if step is integer then tostring(step - 1) else step end
  end
  return table.concat(parts, ".")
end

--- The one error of a value that does not fit its spec.
local function missed(miss: Shape.Miss, source: string, pointer?: string): Types.FieldError
  return { source = source, field = dotted(miss.steps), code = miss.code, message = miss.message, pointer = pointer }
end

--- Checks the decoded `value` against `spec` and returns the result, or an error for each failing value (only the
--- first if `spec` cannot report more).
local function bind_json<T>(value: any, spec: Shape.Spec<T>): Types.Parsed<T>
  local fits, found = spec.check(value)
  if not fits then
    local misses: {Shape.Miss} = {}
    if spec.misses ~= nil then misses = spec.misses(value) end
    -- Never an empty refusal, whatever a spec written by hand says.
    if #misses == 0 then misses = { found } end
    local errors: mut {Types.FieldError} = {}
    for i, miss in ipairs(misses) do
      -- Nil for a name that is not UTF-8, which no body decodes to.
      local pointer, _ = Json.pointer(miss.steps)
      errors[i] = missed(miss, "body", pointer)
    end
    return { invalid = invalid(422, errors) }
  end
  return { value = found }
end

local function with_source(opts: Types.InputOptions?, source: string): Types.InputOptions
  local given = opts or {}
  return { max_bytes = given.max_bytes, secret = given.secret, repeated = given.repeated, source = source }
end

--- Binds the text of `q` to the record `spec`, coercing by the module's rules and collecting every field error. The
--- result has `spec`'s type, like [`Shape.into`]. The bound tree is checked by `spec` last, so `spec` produces the
--- returned value. `opts.source` (default "form") sets each error's `source`. `opts` accepts `source`, `repeated` and
--- `secret`. Returns the record, or status 422 with every error.
function Input.bind_strings<T>(q: Url.Query, spec: Shape.Spec<T>, opts?: Types.InputOptions): Types.Parsed<T>
  local node = Input.described(spec)
  if node.kind ~= "record" then
    error(("input: bind_strings binds a record, not a %s"):format(tostring(node.kind)), 2)
  end
  local w: Walk = { q = q, source = (opts and opts.source) or "form", errors = {},
    repeated = opts ~= nil and opts.repeated == "error" }
  local tree = Bind.record(w, "", node, 0)
  if #w.errors > 0 then
    return { invalid = invalid(422, w.errors, without(q, opts and opts.secret)) }
  end
  local fits, found = spec.check(tree)
  if not fits then
    -- A tree the binder built that the spec refuses is the binder's bug; the
    -- client is told what the spec said.
    return { invalid = invalid(422, { missed(found, w.source) }, without(q, opts and opts.secret)) }
  end
  return { value = found }
end

--- Decodes the query of `req` and binds it to `typed` with [`Input.bind_strings`] (`source` "query"). Returns the
--- record, status 400 if decoding fails, or status 422 if a value fails the spec. `opts` accepts `repeated` and
--- `secret`.
function Input.query_into<T is Some>(req: Types.Request, typed: Shape.Typed<T>, opts?: Types.InputOptions): Types.Parsed<T>
  local read = Input.query(req)
  local read_invalid = read.invalid
  if read_invalid ~= nil then return { invalid = read_invalid } end
  local out: Types.Parsed<T> = Input.bind_strings(assert(read.value), typed.spec, with_source(opts, "query"))
  return out
end

--- Reads the urlencoded body of `req` with [`Input.form`] and binds it to `typed` with [`Input.bind_strings`].
--- Returns the record, status 400, 408, 413 or 415 if the body cannot be read, or status 422 if a value fails the
--- spec. `opts` accepts `max_bytes`, `repeated` and `secret`.
function Input.form_into<T is Some>(req: Types.Request, typed: Shape.Typed<T>, opts?: Types.InputOptions): Types.Parsed<T>
  local read = Input.form(req, opts)
  local read_invalid = read.invalid
  if read_invalid ~= nil then return { invalid = read_invalid } end
  local out: Types.Parsed<T> = Input.bind_strings(assert(read.value), typed.spec, with_source(opts, "form"))
  return out
end

--- Removes orphan files left in `dir` by [`Input.multipart`] (`opts.dir`) when a run ended before its handler
--- returned.
---
--- A file is removed only if it is a regular file (not a link), was last changed more than `older_than_ns` ago, and
--- matches an upload name: 32 lowercase hex digits, or that name followed by `.writing.<pid>.<n>`. Everything else in
--- `dir` stays.
---
--- A file being written changes on each write, so it stays. A finished file held by a handler stays only for
--- `older_than_ns` after its last write. Choose `older_than_ns` longer than any handler keeps an upload, or call this
--- once at startup before serving. Call it in the app's lifespan, or in a task that the lifespan starts and that runs
--- on a timer.
---
--- Returns the number of files removed, or nil and a [`Failure`] if `dir` cannot be listed. Files that cannot be
--- removed are skipped.
function Input.sweep_uploads(dir: string, older_than_ns: integer): (integer) | (nil, Failure)
  if math.type(older_than_ns) ~= "integer" or older_than_ns < 0 then
    error("web: Input.sweep_uploads takes a whole number of nanoseconds, 0 or more", 2)
  end
  local names, why = Fs.list(dir)
  if names == nil then return nil, why end
  local before = Clock.now_ns() - older_than_ns
  -- Compared in two parts: a file may be dated past the last nanosecond an integer holds.
  local before_s, before_ns = before // 1000000000, before % 1000000000
  local removed = 0
  for _, name in ipairs(names) do
    local hex = name:match("^([0-9a-f]+)$") or name:match("^([0-9a-f]+)%.writing%.%d+%.%d+$")
    if hex ~= nil and #hex == 32 then
      local path = dir .. "/" .. name
      local st, _ = sys.lstat(path)
      if st ~= nil and st.kind == "file" and (st.mtime < before_s or (st.mtime == before_s and st.mtime_ns < before_ns)) then
        local gone, _ = Fs.remove(path)
        if gone then removed = removed + 1 end
      end
    end
  end
  return removed
end

--- Reads the multipart body of `req` with [`Input.multipart`] and binds its text parts to `typed` with
--- [`Input.bind_strings`], as a form's fields, with the same errors. Uploaded files are in
--- `Input.multipart(req).value.files`. Returns the record, [`Input.multipart`]'s error status, or status 422 if a
--- value fails the spec. `opts` accepts the limits, `repeated` and `secret`.
function Input.multipart_into<T is Some>(req: Types.Request, typed: Shape.Typed<T>, opts?: Types.InputOptions): Types.Parsed<T>
  local read = Input.multipart(req, opts)
  local read_invalid = read.invalid
  if read_invalid ~= nil then return { invalid = read_invalid } end
  local out: Types.Parsed<T> = Input.bind_strings(assert(read.value).fields, typed.spec, with_source(opts, "form"))
  return out
end

--- The JSON body of `req` read by [`Input.json`] and checked against
--- `typed` by [`Shape.into`], each failure an error, up to the bound of
--- [`Shape.Spec.misses`]: its `pointer` is the JSON Pointer of the
--- failing value and its `field` the same dotted (`/items/0/name` is
--- `items.0.name`). Returns the record, or why not.
function Input.json_into<T is Some>(req: Types.Request, typed: Shape.Typed<T>, opts?: Types.InputOptions): Types.Parsed<T>
  local read = Input.json(req, opts)
  local read_invalid = read.invalid
  if read_invalid ~= nil then return { invalid = read_invalid } end
  local out: Types.Parsed<T> = bind_json(read.value, typed.spec)
  return out
end

--- Binds the path parameters of `req` (`req.params`, text) to `typed` with [`Input.bind_strings`] and `source`
--- "path". Returns the record, or status 422.
function Input.path_into<T is Some>(req: Types.Request, typed: Shape.Typed<T>, opts?: Types.InputOptions): Types.Parsed<T>
  local sorted: mut {Url.Pair} = {}
  for name, value in pairs(req.params) do
    sorted[#sorted + 1] = { name = name, value = value }
  end
  table.sort(sorted, function(a: Url.Pair, b: Url.Pair): boolean return a.name < b.name end)
  local q: Url.Query = { pairs = {}, by_name = {} }
  for _, pair in ipairs(sorted) do
    q.pairs[#q.pairs + 1] = pair
    q.by_name[pair.name] = { pair.value }
  end
  local out: Types.Parsed<T> = Input.bind_strings(q, typed.spec, with_source(opts, "path"))
  return out
end

--- Returns an [`Input.Invalid`] with status 422 and the single error `message` on `field`. It includes the form
--- values already read by [`Input.form`], or none if no form was read. Use it for a fault no spec can catch, such as
--- an email already taken, so the handler re-renders by the same path.
function Input.fail(req: Types.Request, field: string, message: string, opts?: Types.InputOptions): Types.Invalid
  local q = req:get(Input.FORM)
  local errors: {Types.FieldError} = { { source = "form", field = field, code = "invalid", message = message } }
  return invalid(422, errors, if q ~= nil then without(q, opts and opts.secret) else nil end)
end

--- Returns the error messages of `bad` keyed by field, for a form to show beside each input. Multiple messages for a
--- field are joined with "; ", and a field with no error is absent.
function Input.errors_by_field(bad: Types.Invalid): {string:string}
  local joined: mut {string:string} = {}
  for _, e in ipairs(bad.errors) do
    local before = joined[e.field]
    joined[e.field] = if before ~= nil then (before .. "; " .. e.message) else e.message end
  end
  return joined
end

--- Returns the last value submitted for `name` in `bad`, to put back in the input. Returns "" if no value was
--- submitted or `name` is secret.
function Input.value(bad: Types.Invalid, name: string): string
  local submitted = bad.submitted
  if submitted == nil then return "" end
  return Url.query_last(submitted, name) or ""
end

return Input
