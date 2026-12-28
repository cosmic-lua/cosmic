--- Worked examples for [`cosmic.http.server`], shown by `cosmic docs` under the symbol each one demonstrates and run
--- by `cosmic test` like any other test. See doc/design.md's `examples` table.

local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

--- The server example listens on the worker's own loopback.
Test.policy{ loopback = { "127.0.0.1" } }

local record Example
end

--- A key-value store over HTTP: PUT stores a body under its path, and GET or HEAD fetches it (returning 404 when
--- missing). HEAD is handled like GET: the server sends the headers, including Content-Length, and drops the body.
--- The server writes Content-Length, Date, and Connection on each reply itself.
---
--- A real server listens at `Net.tcp("127.0.0.1", 8080)` for any client. Here it listens on loopback at a
--- kernel-chosen port, and the client pipelines two raw HTTP requests over [`Net.connect`], because [`Http.get`]
--- would block the server's thread until it returns.
function Example.serve()
  local store: mut {string:string} = {}
  assert(Server.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    limits = { body_bytes = 64 * 1024 },
    handle = function(req: Server.Request): Server.Reply
      if req.method == "PUT" then
        -- Past limits.body_bytes the read fails, and the server sends 413.
        store[req.path] = assert(Stream.read_all(req.body))
        return { status = 204 }
      elseif req.method == "GET" or req.method == "HEAD" then
        local value = store[req.path]
        if value == nil then return { status = 404, body = "no such key\n" } end
        return { status = 200, headers = { ["Content-Type"] = "text/plain" }, body = value }
      end
      return { status = 405, headers = { Allow = "GET, HEAD, PUT" } }
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local conn <close> = assert(Net.connect(assert(addresses[1]), { timeout_ns = Clock.seconds(5) }))
      assert(conn:write("PUT /greeting HTTP/1.1\r\nHost: kv\r\nContent-Length: 5\r\n\r\nhello" ..
          "GET /greeting HTTP/1.1\r\nHost: kv\r\nConnection: close\r\n\r\n"))
      local answer = assert(Stream.read_all(conn))
      print(answer)
      assert(answer:find("^HTTP/1.1 204 No Content\r\n") and answer:find("\r\n\r\nhello$"), answer)
      server:stop()
    end,
  })
end

--- A handler for a GET of a file in memory that honors Range. It returns 206 with the requested span, 416 when the
--- range holds none of its bytes, and 200 with the whole file when Range is absent or ignored.
function Example.range()
  local data = "0123456789"
  local function answer(range: string?): Server.Reply
    local r = Server.range(range, #data)
    if r.kind == "span" then
      local first, last = assert(r.first), assert(r.last)
      return { status = 206, body = data:sub(first + 1, last + 1),
        headers = { ["Content-Range"] = ("bytes %d-%d/%d"):format(first, last, #data) } }
    elseif r.kind == "unsatisfiable" then
      return { status = 416, headers = { ["Content-Range"] = ("bytes */%d"):format(#data) } }
    end
    return { status = 200, body = data }
  end
  local tail = answer("bytes=-3")
  local tail_headers = assert(tail.headers)
  print(tail.status, tail_headers["Content-Range"], tail.body)
  assert(tail.status == 206 and tail.body == "789" and tail_headers["Content-Range"] == "bytes 7-9/10")
  assert(answer("bytes=20-").status == 416)
  assert(answer("bytes=0-1,5-6").status == 200 and answer(nil).status == 200)
end

--- What a handler returns for a GET a client may already hold: 304 with no body when If-None-Match matches the
--- version the handler would send.
function Example.none_match()
  local etag = '"v7"'
  local function answer(if_none_match: string?): Server.Reply
    if Server.none_match(if_none_match, etag) then
      return { status = 304, headers = { ETag = etag } }
    end
    return { status = 200, headers = { ETag = etag }, body = "version 7\n" }
  end
  print(answer('W/"v6", W/"v7"').status, answer('"v6"').status)
  assert(answer('W/"v6", W/"v7"').status == 304 and answer("*").status == 304)
  assert(answer('"v6"').status == 200 and answer(nil).status == 200)
end

--- Chooses the coding to compress a reply with from the request's `Accept-Encoding` header. The highest weight wins,
--- a weight of 0 refuses a coding, and a missing header takes identity. A nil result means the client refuses
--- identity and every offered coding.
function Example.encoding()
  local function pick(header: string?): string
    return Server.encoding(header, { "zstd", "gzip" }) or "none"
  end
  print(pick("gzip, zstd;q=0.5"), pick("zstd;q=0, gzip"), pick(nil), pick("identity;q=0"))
  assert(pick("gzip, zstd;q=0.5") == "gzip" and pick("zstd;q=0, gzip") == "gzip")
  assert(pick(nil) == "identity" and pick("identity;q=0") == "none")
end

return Example
