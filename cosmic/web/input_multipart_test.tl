--- cosmic.web.input's multipart bodies: the text parts bind as a form's
--- fields do, file parts are spooled under random names and removed when
--- the request ends, and each limit and each malformed body has its status.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Input = require("cosmic.web.input")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Types = require("cosmic.web.types")
local Url = require("cosmic.url")
local Web = require("cosmic.web")
local Failure = require("cosmic.failure")

--- Why `invalid` refuses, or nil for none.
local function message_of(invalid: Types.Invalid?): string?
  if invalid == nil then return nil end
  return invalid.message
end

--- The first error of `bad`, which every refusal here lists.
local function first_error(bad: Types.Invalid): Types.FieldError
  local first = assert(bad.errors[1], "a refusal lists an error")
  return first
end

--- The uploads `read` holds under the file input `name`.
local function uploads(read: Input.Multipart, name: string): {Input.Upload}
  local found = assert(read.files[name], "expected files under " .. name)
  return found
end

--- The first upload `read` holds under the file input `name`.
local function upload(read: Input.Multipart, name: string): Input.Upload
  local first = assert(uploads(read, name)[1], "expected a file under " .. name)
  return first
end

--- The values `fields` holds under the text input `name`.
local function values_of(fields: Url.Query, name: string): {string}
  local found = assert(fields.by_name[name], "expected values under " .. name)
  return found
end

local B <const> = "----boundary123"
local FORM_TYPE <const> = "multipart/form-data; boundary=" .. B

local record Signup
  email: string
  age: integer?
  tags: {string}
  news: boolean
end
local SIGNUP <const> = Shape.record_of("Signup")

local function field(name: string, value: string, extra?: string): string
  return "--" .. B .. '\r\nContent-Disposition: form-data; name="' .. name .. '"\r\n' .. (extra or "") .. "\r\n" ..
    value .. "\r\n"
end

local function file(name: string, filename: string, data: string, content_type?: string): string
  return "--" .. B .. '\r\nContent-Disposition: form-data; name="' .. name .. '"; filename="' .. filename ..
    '"\r\nContent-Type: ' .. (content_type or "application/octet-stream") .. "\r\n\r\n" .. data .. "\r\n"
end

local function body_of(...: string): string
  return table.concat({ ... }) .. "--" .. B .. "--\r\n"
end

--- A POST of `body` to an app whose one route is `fn`; the reply.
local function post(body: string, fn: function(req: Web.Request): Web.Response, content_type?: string,
                    chunked?: boolean): Web.Response
  local app = Web.app{ routes = { Web.post("/x", fn) }, sink = { line = function(_self: Web.Sink, _text: string)
  end } }
  local raw: Server.Request = { gone = function(): boolean return false end,
    wait_gone = function(_?: integer): boolean return false end, method = "POST", target = "/x", path = "/x", query = "", version = "HTTP/1.1",
    headers = { host = "x", ["content-type"] = content_type or FORM_TYPE },
    body = Stream.from_string(body), length = if chunked ~= true then #body else nil end }
  return app.handle(raw)
end

--- The refusal reading `body` with `opts` gives, failing where it is read.
local function refusal(body: string, opts?: Types.InputOptions, content_type?: string, chunked?: boolean): Types.Invalid
  local got: Types.Invalid? = nil
  local reply = post(body, function(req: Web.Request): Web.Response
    local read = Input.multipart(req, opts)
    got = read.invalid
    return Web.empty()
  end, content_type, chunked)
  assert(reply.status == 204, reply.status)
  local refused = assert(got, "expected a refusal reading: " .. body:sub(1, 80))
  return refused
end

local function test_text_and_file_parts_are_read_and_the_file_is_spooled(tmp: string)
  local seen: Input.Multipart? = nil
  local contents: string? = nil
  local listing: {string}? = nil
  local stat_mode: integer? = nil
  local reply = post(body_of(
    field("email", "a@b.test"), field("tags", "x"), field("tags", "y"),
    file("avatar", "../../etc/passwd", "PNG\0\r\n--data", "image/png")), function(req: Web.Request): Web.Response
      local read = Input.multipart(req, { dir = tmp })
      assert(read.invalid == nil, message_of(read.invalid))
      local value = assert(read.value)
      seen = value
      local kept = upload(value, "avatar")
      contents = assert(Fs.read(kept.path))
      listing = assert(Fs.list(tmp))
      stat_mode = assert(Fs.stat(kept.path)).mode & 0x1ff
      return Web.empty()
    end)
  assert(reply.status == 204)
  local files_listed = assert(listing, "the handler never listed the directory")
  local read = assert(seen, "the handler never ran")
  assert(values_of(read.fields, "email")[1] == "a@b.test" and #values_of(read.fields, "tags") == 2)
  local up = upload(read, "avatar")
  assert(up.filename == "passwd" and up.content_type == "image/png" and up.size == 12 and up.field == "avatar")
  assert(contents == "PNG\0\r\n--data")
  assert(#files_listed == 1, "one file listed: " .. tostring(#files_listed))
  local spooled = assert(files_listed[1], "expected the spooled file")
  assert(spooled:find("^%x+$") ~= nil and #spooled == 32, "a random name: " .. spooled)
  assert(up.path == tmp .. "/" .. spooled, "the client's name is not part of the path")
  assert(stat_mode == 384, "mode 0600")
  assert(read.size > 100)
  assert(#assert(Fs.list(tmp)) == 0, "removed when the request ended")
  assert(not assert(Fs.status(up.path)).exists)
end

local function test_without_a_dir_a_private_directory_is_made_and_removed()
  local where: string? = nil
  post(body_of(file("f", "a.txt", "hello")), function(req: Web.Request): Web.Response
    local up = upload(assert(Input.multipart(req).value), "f")
    where = up.path
    assert(assert(Fs.status(up.path)).exists)
    return Web.empty()
  end)
  local made = assert(where, "the handler never ran")
  assert(made:find("cosmic%-upload%-") ~= nil, made)
  assert(not assert(Fs.status(made)).exists)
  local dir = assert(made:match("^(.*)/[^/]+$"))
  assert(not assert(Fs.status(dir)).exists, "the directory went with its files")
end

local function test_a_handler_that_keeps_a_file_moves_it(tmp: string)
  local kept = tmp .. "/kept.bin"
  post(body_of(file("f", "a.txt", "keep me")), function(req: Web.Request): Web.Response
    local up = upload(assert(Input.multipart(req).value), "f")
    assert(Fs.rename(up.path, kept))
    return Web.empty()
  end)
  assert(assert(Fs.read(kept)) == "keep me")
end

local function test_files_are_removed_when_the_handler_raises_or_discards(tmp: string)
  local reply = post(body_of(file("f", "a", "x"), file("g", "b", "y")), function(req: Web.Request): Web.Response
    local m = assert(Input.multipart(req, { dir = tmp }).value)
    assert(#assert(Fs.list(tmp)) == 2)
    m:discard()
    assert(#assert(Fs.list(tmp)) == 0)
    m:discard()
    error("handler fault")
  end)
  assert(reply.status == 500)
  reply = post(body_of(file("f", "a", "x")), function(req: Web.Request): Web.Response
    assert(Input.multipart(req, { dir = tmp }).value)
    error("handler fault")
  end)
  assert(reply.status == 500 and #assert(Fs.list(tmp)) == 0, "removed though the handler raised")
end

--- A Reader of the file at `path`, opened at the first read: an open
--- descriptor would keep the bytes of a file removed too soon.
local class Late is Stream.Reader
  path: string
  --- Its close raises, as a faulty body's may.
  faulty: boolean
  mut opened?: Stream.Reader
  skip?: function(Late, integer): (true) | (nil, Failure)

  function read(self, max?: integer): (string | false) | (nil, Failure)
    if self.opened == nil then self.opened = assert(Stream.open(self.path)) end
    return assert(self.opened):read(max)
  end

  function close(self): (true) | (nil, Failure)
    local opened = self.opened
    if opened ~= nil then assert(opened:close()) end
    if self.faulty then error("faulty close") end
    return true
  end
end

local function test_a_reply_may_stream_an_upload_whose_files_go_after_it(tmp: string)
  local reply = post(body_of(file("f", "a.txt", "stream me"), file("g", "b.txt", "other")),
    function(req: Web.Request): Web.Response
      local up = upload(assert(Input.multipart(req, { dir = tmp }).value), "f")
      local reader: Late = { path = up.path, faulty = false, opened = nil, skip = nil }
      return Web.stream(reader, "text/plain")
    end)
  assert(reply.status == 200, reply.status)
  assert(#assert(Fs.list(tmp)) == 2, "the files stay while the reply is unwritten")
  local body = reply.body
  assert(body ~= nil and not body is string)
  assert(assert(Stream.read_all(body)) == "stream me")
  assert(body:close())
  assert(#assert(Fs.list(tmp)) == 0, "the files go once the reply's body is closed")
  assert(body:close(), "a second close is harmless")
end

local function test_the_test_client_and_a_faulty_close_still_remove_the_files(tmp: string)
  local faulty = false
  local app = Web.app{ routes = { Web.post("/x", function(req: Web.Request): Web.Response
    local up = upload(assert(Input.multipart(req, { dir = tmp }).value), "f")
    local reader: Late = { path = up.path, faulty = faulty, opened = nil, skip = nil }
    return Web.stream(reader, "text/plain")
  end) }, sink = { line = function(_self: Web.Sink, _text: string) end } }
  local client = Web.test_client(app)
  local sent = client:post("/x", { body = body_of(file("f", "a.txt", "via client")),
    headers = { ["Content-Type"] = FORM_TYPE } })
  assert(sent.status == 200 and sent:text() == "via client", sent.status)
  assert(#assert(Fs.list(tmp)) == 0, "the client closed the body, and the files went")
  faulty = true
  local reply = post(body_of(file("f", "a.txt", "x")), function(req: Web.Request): Web.Response
    local up = upload(assert(Input.multipart(req, { dir = tmp }).value), "f")
    local reader: Late = { path = up.path, faulty = faulty, opened = nil, skip = nil }
    return Web.stream(reader, "text/plain")
  end)
  local body = reply.body
  assert(body ~= nil and not body is string)
  Test.raises(function() local _, _ = body:close() end, "faulty close")
  assert(#assert(Fs.list(tmp)) == 0, "a body whose close raised still lets the files go")
end

local function test_a_reply_without_a_stream_removes_the_files_when_the_handler_returns(tmp: string)
  local reply = post(body_of(file("f", "a.txt", "x")), function(req: Web.Request): Web.Response
    assert(Input.multipart(req, { dir = tmp }).value)
    return Web.text("done")
  end)
  assert(reply.status == 200 and #assert(Fs.list(tmp)) == 0)
end

local function test_a_blank_file_input_is_not_a_file(tmp: string)
  local m: Input.Multipart? = nil
  post(body_of(file("none", "", ""), file("empty", "e.txt", ""), file("noname", "", "data")),
    function(req: Web.Request): Web.Response
      m = assert(Input.multipart(req, { dir = tmp }).value)
      return Web.empty()
    end)
  local parsed = assert(m, "the handler never ran")
  assert(parsed.files["none"] == nil)
  local empty = upload(parsed, "empty")
  assert(empty.size == 0 and empty.filename == "e.txt")
  local noname = upload(parsed, "noname")
  assert(noname.filename == "" and noname.size == 4)
end

local function test_the_text_parts_bind_as_a_forms_fields_do()
  local bound: Signup? = nil
  local reply = post(body_of(field("email", "a@b.test"), field("age", " 42 "), field("tags", "x"), field("tags", "y"),
    field("news", "on"), field("is_admin", "1"), file("avatar", "me.png", "x")), function(req: Web.Request): Web.Response
      local read = Input.form_into(req, SIGNUP)
      bound = assert(read.value, message_of(read.invalid))
      assert(upload(assert(Input.multipart(req).value), "avatar").filename == "me.png", "the files are still there")
      return Web.empty()
    end)
  assert(reply.status == 204)
  local signup = assert(bound, "the handler never ran")
  assert(signup.email == "a@b.test" and signup.age == 42 and #signup.tags == 2 and signup.news)
end

local function test_a_multipart_form_fails_its_spec_with_a_forms_errors()
  local function errors_of(read: function(req: Web.Request): Types.Parsed<Signup>): Types.Invalid
    local bad: Types.Invalid? = nil
    post(body_of(field("age", "x"), field("password", "hunter2")), function(req: Web.Request): Web.Response
      bad = read(req).invalid
      return Web.empty()
    end)
    local refused = assert(bad, "the handler never refused")
    return refused
  end
  local via_form = errors_of(function(req: Web.Request): Types.Parsed<Signup>
    return Input.form_into(req, SIGNUP, { secret = { "password" } })
  end)
  local via_multipart = errors_of(function(req: Web.Request): Types.Parsed<Signup>
    return Input.multipart_into(req, SIGNUP, { secret = { "password" } })
  end)
  for _, bad in ipairs({ via_form, via_multipart }) do
    assert(bad.status == 422 and #bad.errors == 2 and first_error(bad).source == "form", bad.message)
    assert(first_error(bad).field == "age" and first_error(bad).code == "integer", first_error(bad).field)
    local second = assert(bad.errors[2], "expected a second error")
    assert(second.field == "email" and second.code == "required")
    assert(Input.value(bad, "age") == "x" and Input.value(bad, "password") == "", "the secret is left out")
  end
end

local function test_a_typed_multipart_route_binds_and_answers_problems(tmp: string)
  local got: Signup? = nil
  local files: integer = 0
  local app = Web.app{ routes = {
    Web.post("/up", Web.typed(Web.input(Web.NONE, Web.NONE, Web.multipart_body(SIGNUP)),
      function(req: Web.Request, _p: Web.None, _q: Web.None, b: Signup): Web.Response
        got = b
        files = #uploads(assert(Input.multipart(req).value), "pic")
        return Web.empty()
      end), { input_options = { dir = tmp, max_file_bytes = 10 } }),
  }, sink = { line = function(_self: Web.Sink, _text: string) end } }
  local client = Web.test_client(app)
  local ok_body = body_of(field("email", "e"), field("news", "0"), file("pic", "p.png", "0123456789"))
  local reply = client:post("/up", { body = ok_body, headers = { ["Content-Type"] = FORM_TYPE } })
  local got_value = got
  assert(reply.status == 204 and got_value ~= nil and got_value.email == "e" and files == 1, reply.status)
  assert(#assert(Fs.list(tmp)) == 0)
  reply = client:post("/up", { body = body_of(field("age", "x")), headers = { ["Content-Type"] = FORM_TYPE,
    Accept = "application/json" } })
  assert(reply.status == 422 and reply:text():find('"field":"age"', 1, true) ~= nil, reply:text())
  reply = client:post("/up", { form = { email = "e" } })
  assert(reply.status == 415, "a urlencoded body is not multipart: " .. tostring(reply.status))
  reply = client:post("/up", { body = body_of(field("email", "e"), file("pic", "p.png", "0123456789A")),
    headers = { ["Content-Type"] = FORM_TYPE } })
  assert(reply.status == 413, reply.status)
  reply = client:post("/up", { body = "--" .. B .. "\r\n", headers = { ["Content-Type"] = FORM_TYPE } })
  assert(reply.status == 400, reply.status)
  assert(#assert(Fs.list(tmp)) == 0, "nothing is left by a refusal")
end

local function test_a_typed_route_registers_a_multipart_spec_text_can_carry()
  local function handle(_req: Web.Request, _p: Web.None, _q: Web.None, _form: Signup): Web.Response
    return Web.empty()
  end
  local route = Web.post("/up", Web.typed(Web.input(Web.NONE, Web.NONE, Web.multipart_body(SIGNUP)), handle))
  assert(assert(route.input).body_kind == "multipart")
  Test.raises(function()
    Web.get("/up", Web.typed(Web.input(Web.NONE, Web.NONE, Web.multipart_body(SIGNUP)), handle))
  end, "GET takes no body")
end

local function test_a_form_route_takes_multipart_within_its_own_small_limit(tmp: string)
  local text = body_of(field("email", "e"), file("f", "a", ("x"):rep(70000)))
  local status: integer = 0
  post(text, function(req: Web.Request): Web.Response
    status = assert(Input.form(req, { dir = tmp }).invalid).status
    return Web.empty()
  end)
  assert(status == 413, "a form's 64 KiB default is not the upload's")
  local fields: Types.Parsed<Url.Query>? = nil
  post(text, function(req: Web.Request): Web.Response
    fields = Input.form(req, { dir = tmp, max_bytes = 100000 })
    return Web.empty()
  end)
  local fields_value = fields
  assert(fields_value ~= nil and fields_value.invalid == nil)
  assert(#assert(Fs.list(tmp)) == 0)
end

local function test_a_file_over_its_cap_is_413_and_leaves_nothing(tmp: string)
  local bad = refusal(body_of(field("a", "1"), file("f", "big", ("z"):rep(2000))), { dir = tmp, max_file_bytes = 1999 })
  assert(bad.status == 413 and first_error(bad).code == "too_large", bad.message)
  assert(#assert(Fs.list(tmp)) == 0, "the partial file and the staging file are gone")
  local fits = post(body_of(file("f", "big", ("z"):rep(2000))), function(req: Web.Request): Web.Response
    assert(Input.multipart(req, { dir = tmp, max_file_bytes = 2000 }).invalid == nil)
    return Web.empty()
  end)
  assert(fits.status == 204)
  local earlier = refusal(body_of(file("f", "ok", "fine"), file("g", "big", ("z"):rep(50))), { dir = tmp, max_file_bytes = 10 })
  assert(earlier.status == 413 and #assert(Fs.list(tmp)) == 0, "an earlier file went too")
end

local function test_a_text_part_over_its_cap_is_413_before_it_is_all_held()
  local bad = refusal(body_of(field("t", ("z"):rep(1000))), { max_field_bytes = 999 })
  assert(bad.status == 413 and first_error(bad).code == "too_large")
  assert(#bad.message < 200 and not bad.message:find("zzz"), "no user data echoed")
end

local function test_the_part_and_file_counts_are_capped(tmp: string)
  local text = ""
  for i = 1, 4 do
    text = text .. field("f" .. tostring(i), "v")
  end
  local bad = refusal(body_of(text), { max_parts = 3 })
  assert(bad.status == 413 and first_error(bad).code == "too_many")
  local two = refusal(body_of(file("a", "a", "1"), file("b", "b", "2"), file("c", "c", "3")), { dir = tmp, max_files = 2 })
  assert(two.status == 413 and first_error(two).code == "too_many" and #assert(Fs.list(tmp)) == 0)
end

local function test_the_total_is_capped_by_length_and_when_chunked(tmp: string)
  local text = body_of(field("a", ("x"):rep(500)), file("f", "f", ("y"):rep(500)))
  local by_length = refusal(text, { dir = tmp, max_bytes = 900 })
  assert(by_length.status == 413 and first_error(by_length).code == "too_large")
  local chunked = refusal(text, { dir = tmp, max_bytes = 900 }, nil, true)
  assert(chunked.status == 413 and #assert(Fs.list(tmp)) == 0)
  -- Past its own limit, not the server's: the refusal names it.
  assert(chunked.message:find("max_bytes = 900", 1, true) ~= nil, chunked.message)
  local exact = post(text, function(req: Web.Request): Web.Response
    assert(Input.multipart(req, { dir = tmp, max_bytes = #text }).invalid == nil)
    return Web.empty()
  end, nil, true)
  assert(exact.status == 204, "a body of exactly the limit is read")
end

local function test_a_body_not_read_by_length_is_not_pulled_past_the_limit()
  local pulled: integer = 0
  local body: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, max?: integer): (string | false) | (nil, Failure)
      pulled = pulled + (max or 0)
      return ("a"):rep(math.min(max or 100, 100))
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
  }
  local app = Web.app{ routes = { Web.post("/x", function(req: Web.Request): Web.Response
    local bad = Input.multipart(req, { max_bytes = 1000 }).invalid
    assert(bad ~= nil and bad.status == 413, "the limit comes before the preamble cap")
    return Web.empty()
  end) } }
  local raw: Server.Request = { gone = function(): boolean return false end,
    wait_gone = function(_?: integer): boolean return false end, method = "POST", target = "/x", path = "/x", query = "", version = "HTTP/1.1",
    headers = { host = "x", ["content-type"] = FORM_TYPE }, body = body }
  assert(app.handle(raw).status == 204)
  assert(pulled <= 20000, pulled)
end

local function test_the_content_type_decides_415_and_a_bad_boundary_400()
  local ok_body = body_of(field("a", "1"))
  assert(refusal(ok_body, nil, "application/x-www-form-urlencoded").status == 415)
  assert(refusal(ok_body, nil, "multipart/mixed; boundary=" .. B).status == 415)
  local none = refusal(ok_body, nil, "")
  assert(none.status == 415)
  for _, ct in ipairs({ "multipart/form-data", "multipart/form-data; boundary=", "multipart/form-data; charset=utf-8",
      "multipart/form-data; boundary=" .. B .. "; boundary=other", 'multipart/form-data; boundary="' .. B .. '"; Boundary=x',
      "multipart/form-data; boundary=" .. ("b"):rep(71) }) do
    local bad = refusal(ok_body, nil, ct)
    assert(bad.status == 400, ct)
  end
  local quoted = post(ok_body, function(req: Web.Request): Web.Response
    assert(Input.multipart(req).invalid == nil)
    return Web.empty()
  end, 'MULTIPART/Form-Data; Boundary="' .. B .. '"')
  assert(quoted.status == 204, "a quoted boundary and any case")
end

local function test_a_malformed_body_is_400(tmp: string)
  local cases: {string} = {
    "--" .. B .. "\r\n",
    body_of(field("a", "1")):sub(1, -6),
    "no boundary here",
    body_of(field("t", "\255\254")),
    body_of(file("f", "a\0.jpg", "x")),
    body_of(file("f", "a%0Ab.jpg", "x")),
    body_of('--' .. B .. '\r\nContent-Disposition: attachment; name="a"\r\n\r\nx\r\n'),
    body_of(field("a", "1", "Content-Transfer-Encoding: base64\r\n")),
    "--" .. B .. "\nContent-Disposition: form-data; name=\"a\"\n\n1\n--" .. B .. "--\n",
  }
  for i, text in ipairs(cases) do
    local bad = refusal(text, { dir = tmp })
    assert(bad.status == 400, ("case %d: %d %s"):format(i, bad.status, bad.message))
    local code = first_error(bad).code
    assert(code == "malformed" or code == "utf8")
  end
  assert(#assert(Fs.list(tmp)) == 0)
end

local function test_charsets_of_text_parts()
  local latin = post(body_of(field("a", "caf\233", "Content-Type: text/plain; charset=ISO-8859-1\r\n"),
    field("b", "plain", "Content-Type: text/plain; charset=utf-8\r\n")), function(req: Web.Request): Web.Response
      local m = assert(Input.multipart(req).value)
      assert(values_of(m.fields, "a")[1] == "caf\195\169" and values_of(m.fields, "b")[1] == "plain")
      return Web.empty()
    end)
  assert(latin.status == 204)
  local bad = refusal(body_of(field("a", "x", "Content-Type: text/plain; charset=utf-16\r\n")))
  assert(bad.status == 415 and first_error(bad).code == "content_type")
end

local function test_a_field_name_is_not_echoed_raw_in_a_message()
  local name = "<script>alert(1)</script>" .. ("n"):rep(100)
  local bad = refusal(body_of(field(name, ("z"):rep(2000))), { max_field_bytes = 10 })
  assert(bad.status == 413 and not bad.message:find("<", 1, true) and #bad.message < 200, bad.message)
end

local function test_the_body_is_read_once_and_kept()
  post(body_of(field("a", "1"), file("f", "x", "y")), function(req: Web.Request): Web.Response
    local first = Input.multipart(req)
    local again = Input.multipart(req)
    assert(first.value == again.value, "one read")
    assert(Input.form(req).value == assert(first.value).fields, "the form is its text parts")
    assert(Input.form(req).value == Input.form(req).value)
    local bytes, why = req:bytes()
    assert(bytes == nil and tostring(why):find("already read") ~= nil, "the spent body is no empty body")
    assert(assert(Input.multipart(req, { max_bytes = 5 }).invalid).status == 413, "held to a later, smaller limit")
    return Web.empty()
  end)
  local failed = post("junk", function(req: Web.Request): Web.Response
    local first = Input.multipart(req).invalid
    local again = Input.multipart(req).invalid
    assert(first ~= nil and first == again, "a refusal is kept too")
    return Web.empty()
  end)
  assert(failed.status == 204)
end

local function test_a_slow_or_failing_source_is_408_or_400(tmp: string)
  local function with_source(why: Failure): Types.Invalid
    local sent: boolean = false
    local body: Stream.Reader = { -- checked: literal_shape
      read = function(_self: Stream.Reader, _max?: integer): (string | false) | (nil, Failure)
        if sent then return nil, why end
        sent = true
        return "--" .. B .. '\r\nContent-Disposition: form-data; name="f"; filename="a"\r\n\r\npartial'
      end,
      close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
    }
    local got: Types.Invalid? = nil
    local app = Web.app{ routes = { Web.post("/x", function(req: Web.Request): Web.Response
      got = Input.multipart(req, { dir = tmp }).invalid
      return Web.empty()
    end) } }
    local raw: Server.Request = { gone = function(): boolean return false end,
      wait_gone = function(_?: integer): boolean return false end, method = "POST", target = "/x", path = "/x", query = "", version = "HTTP/1.1",
      headers = { host = "x", ["content-type"] = FORM_TYPE }, body = body }
    assert(app.handle(raw).status == 204)
    local refused = assert(got, "the read was never refused")
    return refused
  end
  assert(with_source(Failure.timeout(Poll.TIMEOUT)).status == 408)
  assert(with_source(Failure.new("connection reset")).status == 400)
  assert(with_source(Failure.coded("http: the body is longer than 100 bytes", 413)).status == 413)
  assert(#assert(Fs.list(tmp)) == 0, "a part cut off mid-file leaves nothing")
end

local function test_a_directory_that_cannot_be_written_is_a_server_fault()
  local reply = post(body_of(file("f", "a", "x")), function(req: Web.Request): Web.Response
    Input.multipart(req, { dir = "/nonexistent-dir-for-uploads" })
    return Web.empty()
  end)
  assert(reply.status == 500, reply.status)
end

local function test_a_request_with_no_body_is_not_multipart()
  local bad = refusal("", nil, "multipart/form-data; boundary=" .. B)
  assert(bad.status == 400)
  local form = post("", function(req: Web.Request): Web.Response
    assert(Input.form(req).invalid == nil)
    return Web.empty()
  end, "multipart/form-data; boundary=" .. B)
  assert(form.status == 204, "an empty body is an empty form")
end

--- How many private upload directories the temp directory holds.
local function upload_dirs(): integer
  local probe = (assert(Fs.mkdtemp("probe-")))
  local base = assert(probe:match("^(.*)/[^/]+$"), "mkdtemp answers a path with a directory")
  assert(Fs.remove_tree(probe))
  local count = 0
  local names = assert(Fs.list(base))
  for _, name in ipairs(names) do
    if name:find("^cosmic%-upload%-") then count = count + 1 end
  end
  return count
end

local function test_a_blank_file_input_makes_no_directory()
  local before = upload_dirs()
  post(body_of(field("a", "1"), file("none", "", "")), function(req: Web.Request): Web.Response
    local m = assert(Input.multipart(req).value)
    assert(m.files["none"] == nil and values_of(m.fields, "a")[1] == "1")
    return Web.empty()
  end)
  assert(upload_dirs() == before, "a blank file input leaked its directory")
  post(body_of(file("none", "", ""), file("f", "x.txt", "data")), function(req: Web.Request): Web.Response
    assert(upload(assert(Input.multipart(req).value), "f").size == 4)
    return Web.empty()
  end)
  assert(upload_dirs() == before, "the directory goes with the files")
end

local function test_a_limit_failure_is_not_kept_for_a_reader_with_a_higher_limit(tmp: string)
  local text = body_of(field("email", "e"), file("f", "a", ("x"):rep(70000)))
  local seen: Input.Multipart? = nil
  post(text, function(req: Web.Request): Web.Response
    assert(assert(Input.form(req, { dir = tmp }).invalid).status == 413)
    seen = assert(Input.multipart(req, { dir = tmp }).value)
    return Web.empty()
  end)
  local seen_value = assert(seen, "the handler never ran")
  assert(upload(seen_value, "f").size == 70000, "the upload's own limit took the body")
  local again: Types.Invalid? = nil
  post(text, function(req: Web.Request): Web.Response
    local first = Input.form(req, { dir = tmp })
    assert(assert(first.invalid).status == 413)
    again = Input.multipart(req, { dir = tmp }).invalid
    return Web.empty()
  end, nil, true)
  local again_value = assert(again, "the handler never ran")
  assert(again_value.status == 413 and again_value.message:find("max_bytes = 65536", 1, true) ~= nil,
    "a body spent past a lower limit says whose limit it was")
  assert(#assert(Fs.list(tmp)) == 0)
end

--- A body that comes a byte at a time and, past `cut` of them, times out.
local class Cut is Stream.Reader
  whole: Stream.Reader
  cut?: integer
  mut passed: integer

  function read(self, max?: integer): (string | false) | (nil, Failure)
    if self.cut ~= nil and self.passed >= self.cut then
      return nil, Failure.timeout("the body timed out")
    end
    local chunk, why = self.whole:read(max)
    if chunk == nil then return nil, why end
    if chunk ~= false then self.passed = self.passed + #chunk end
    return chunk
  end

  function close(self): (true) | (nil, Failure)
    return self.whole:close()
  end
end

--- A reader of the bytes after a multipart read that the body's source
--- ended is told what ended it, wherever that was, not that the body was read.
local function test_a_later_reader_is_told_why_a_multipart_read_failed(tmp: string)
  --- What `req:text()` says after a read of `text`, cut at `cut`.
  local function text_after(text: string, max_bytes?: integer, cut?: integer): string
    local told = ""
    post(text, function(req: Web.Request): Web.Response
      local body: Cut = { whole = Stream.from_string(text, 1), cut = cut, passed = 0, skip = nil }
      req.raw.body = body
      assert(Input.multipart(req, { dir = tmp, max_bytes = max_bytes }).invalid ~= nil)
      local none, why = req:text()
      assert(none == nil)
      told = tostring(why)
      return Web.empty()
    end, nil, true)
    return told
  end
  for _, part in ipairs({ field("email", ("e"):rep(500)), file("f", "a", ("x"):rep(500)) }) do
    local text = body_of(part)
    local at = assert(text:find("\r\n\r\n", 1, true)) + 3
    -- In the part's head, at its first bytes, and past them.
    for _, cut in ipairs({ at - 10, at, at + 200 }) do
      local over, late = text_after(text, cut), text_after(text, nil, cut)
      assert(over:find("max_bytes = " .. tostring(cut), 1, true) ~= nil, over)
      assert(late:find("the body timed out", 1, true) ~= nil, late)
    end
  end
  local told = text_after("no boundary")
  assert(told:find("already read", 1, true) ~= nil, told)
end

local function test_trailing_blanks_in_parameters_cost_time_linear_in_their_run()
  local spaces = (" "):rep(8000)
  local parts: mut {string} = {}
  for i = 1, 100 do
    parts[i] = "--" .. B .. '\r\nContent-Disposition: form-data; name="n' .. tostring(i) .. '"; x=a' .. spaces .. "y\r\n\r\nv\r\n"
  end
  local start = Clock.monotonic_ns()
  local count: integer = 0
  post(body_of(table.concat(parts)), function(req: Web.Request): Web.Response
    count = #assert(Input.multipart(req).value).fields.pairs
    return Web.empty()
  end)
  local took = Clock.monotonic_ns() - start
  assert(count == 100)
  assert(took < Clock.seconds(2), "took " .. tostring(took // 1000000) .. " ms")
  start = Clock.monotonic_ns()
  local type_header = "application/x-www-form-urlencoded; x=a" .. (" "):rep(60000) .. "y"
  post("a=1", function(req: Web.Request): Web.Response
    assert(Input.form(req).invalid == nil)
    return Web.empty()
  end, type_header)
  assert(Clock.monotonic_ns() - start < Clock.seconds(2), "a Content-Type's blanks are scanned once")
end

--- A POST whose body arrives as `first`, then waits; the reply never comes
--- because the task running it is killed there.
local function killed_while_waiting(fn: function(req: Web.Request), first: string)
  local app = Web.app{ routes = { Web.post("/x", function(req: Web.Request): Web.Response
    fn(req)
    local _, _ = Clock.sleep(Clock.seconds(30))
    return Web.empty()
  end) } }
  local at: integer = 0
  local body: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, _max?: integer): (string | false) | (nil, Failure)
      at = at + 1
      if at == 1 then return first end
      local _, _ = Clock.sleep(Clock.seconds(30))
      return nil, Failure.new("gone")
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
  }
  local raw: Server.Request = { gone = function(): boolean return false end,
    wait_gone = function(_?: integer): boolean return false end, method = "POST", target = "/x", path = "/x", query = "", version = "HTTP/1.1",
    headers = { host = "x", ["content-type"] = FORM_TYPE }, body = body }
  Poll.run(function()
    local task = Poll.spawn(function() app.handle(raw) end)
    assert(Clock.sleep(0))
    task:kill()
  end)
end

local function test_a_task_killed_mid_upload_or_in_the_handler_leaves_no_files(tmp: string)
  killed_while_waiting(function(req: Web.Request)
    local _ = Input.multipart(req, { dir = tmp })
  end, "--" .. B .. '\r\nContent-Disposition: form-data; name="f"; filename="a"\r\n\r\n' .. ("x"):rep(100))
  assert(#assert(Fs.list(tmp)) == 0, "files of a read cut off by a kill")
  killed_while_waiting(function(req: Web.Request)
    assert(Input.multipart(req, { dir = tmp }).invalid ~= nil)
  end, "--" .. B .. '\r\nContent-Disposition: form-data; name="f"; filename="a"\r\n\r\n' .. ("x"):rep(100))
  assert(#assert(Fs.list(tmp)) == 0)
end

local function test_a_task_killed_in_the_handler_after_the_read_leaves_no_files(tmp: string)
  local text = body_of(file("f", "a", "data"))
  local app = Web.app{ routes = { Web.post("/x", function(req: Web.Request): Web.Response
    local m = assert(Input.multipart(req, { dir = tmp }).value)
    assert(#assert(Fs.list(tmp)) == 1 and m.files["f"] ~= nil)
    local _, _ = Clock.sleep(Clock.seconds(30))
    return Web.empty()
  end) } }
  local raw: Server.Request = { gone = function(): boolean return false end,
    wait_gone = function(_?: integer): boolean return false end, method = "POST", target = "/x", path = "/x", query = "", version = "HTTP/1.1",
    headers = { host = "x", ["content-type"] = FORM_TYPE }, body = Stream.from_string(text), length = #text }
  Poll.run(function()
    local task = Poll.spawn(function() app.handle(raw) end)
    assert(Clock.sleep(0))
    task:kill()
  end)
  assert(#assert(Fs.list(tmp)) == 0, "the app closes a request's bodies when its task is killed")
end

local function test_a_long_filename_is_cut_to_its_last_component_in_linear_time(tmp: string)
  local name = ("a"):rep(3000) .. "/" .. ("b"):rep(3000) .. "/c.txt"
  local parts: mut {string} = {}
  for i = 1, 100 do
    parts[i] = file("f", name, "data")
  end
  local start = Clock.monotonic_ns()
  local names: mut {string} = {}
  post(body_of(table.concat(parts)), function(req: Web.Request): Web.Response
    local read = Input.multipart(req, { dir = tmp, max_parts = 200, max_files = 200 })
    local invalid = read.invalid
    local value = read.value
    assert(value ~= nil, if invalid ~= nil then invalid.message else "no value" end)
    for _, up in ipairs(uploads(value, "f")) do
      names[#names + 1] = up.filename
    end
    return Web.empty()
  end)
  local took = Clock.monotonic_ns() - start
  assert(#names == 100 and names[1] == "c.txt" and names[100] == "c.txt", #names)
  assert(took < Clock.seconds(1), "took " .. tostring(took // 1000000) .. " ms")
end

--- sweep_uploads removes the spooled names last changed before its
--- window, and leaves a fresh one, another name and a directory.
local function test_sweep_uploads_removes_old_spooled_files_alone(tmp: string)
  local old = tmp .. "/" .. ("a"):rep(32)
  local fresh = tmp .. "/" .. ("b"):rep(32)
  assert(Fs.write(old, "orphan"))
  assert(Fs.write(fresh, "in flight"))
  assert(Fs.write(tmp .. "/keep.txt", "mine"))
  assert(Fs.mkdirs(tmp .. "/" .. ("c"):rep(32)))
  local half = tmp .. "/" .. ("d"):rep(32) .. ".writing.123.4"
  assert(Fs.write(half, "cut short"))
  -- A link named as a spool is no spool: it stays, and so does its target.
  local outside = tmp .. "/target.txt"
  assert(Fs.write(outside, "elsewhere"))
  local link = tmp .. "/" .. ("e"):rep(32)
  assert(Fs.symlink("target.txt", link))
  local hour_ago = Clock.now_ns() // 1000000000 - 3600
  for _, path in ipairs({ old, half, outside, tmp .. "/keep.txt" }) do
    assert(Fs.set_mtime(path, hour_ago))
  end
  -- A file dated past the last nanosecond an integer holds is no old one.
  assert(Fs.set_mtime(fresh, 10413792000))
  assert(Input.sweep_uploads(tmp, Clock.seconds(600)) == 2)
  assert(not assert(Fs.status(old)).exists and not assert(Fs.status(half)).exists)
  assert(assert(Fs.status(link)).exists and assert(Fs.status(outside)).exists)
  assert(assert(Fs.status(fresh)).exists and assert(Fs.status(tmp .. "/keep.txt")).exists)
  assert(assert(Fs.status(tmp .. "/" .. ("c"):rep(32))).is_dir)
  local none, _ = Input.sweep_uploads(tmp .. "/missing", 0)
  assert(none == nil)
  Test.raises(function() local _, _ = Input.sweep_uploads(tmp, -1) end, "nanoseconds")
end
