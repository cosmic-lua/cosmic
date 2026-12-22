--- HTTP and HTTPS requests, typed: HTTP and HTTPS only, with no cookies
--- and no compressed transfer-encoding. HTTP/1.1 by default; HTTP/2
--- where [`Http.Options.version`] says "2". A compressed body
--- (`Content-Encoding`: zstd, gzip or deflate) is asked for and decoded
--- only when `opts.decompress` says so.
---
---     local got = assert(Http.get("https://example.com/", { timeout_ns = Clock.seconds(30) }))
---     if got.status // 100 ~= 2 then error("HTTP " .. got.status .. ": " .. got.body) end
---     local put = assert(Http.request("PUT", "https://example.com/item",
---       { timeout_ns = Clock.seconds(30), headers = { ["Content-Type"] = "text/plain" }, body = "new" }))
---     local ok, trouble = Http.download(
---       "https://example.com/big.zip", "big.zip", { timeout_ns = Clock.minutes(10), digests = { ["sha256"] = "..." } })
---
--- Every request states `timeout_ns`, how long the whole of it may take
--- ([`Http.FOREVER`] for a stream meant to run until it is closed): a
--- request left to wait for good is a fault no one sees.
---
--- [`Http.open`] blocks until the final response's headers have arrived
--- (following every redirect `opts.follow` allows) and hands back a
--- [`Response`] whose body is read a chunk at a time -- a
--- [`cosmic.stream`] Reader, so [`Stream.copy`], [`Stream.transform`] and the
--- rest take it as they take a file; [`Http.request`] reads the whole
--- body for the common case, with any method ([`Http.get`] for a GET),
--- and [`Http.download`] streams it straight to a file, verifying a
--- checksum while it goes.
---
--- A proxy that the environment names (`http_proxy`, `https_proxy`,
--- `all_proxy`, `no_proxy`) is used as curl uses it, with one exception.
--- A request to this machine (127/8, ::1, localhost and the names under
--- it) skips a proxy that is not on this machine, so the request and a
--- token in its headers do not leave the machine. With `follow`, the
--- redirects after it go direct too. A proxy on loopback, such as a
--- sandbox's relay, is kept.
---
--- To call a rate-limited API in a loop, with [`Http.Options.retry`] and
--- [`Http.Options.pace`], see [the rate-limit guide](../../doc/guides/http-pacing.md).
---
--- In a task of [`Poll.run`] -- a server's handler, say -- a request waits
--- through the run, as [`cosmic.net`] waits: the other tasks go on
--- while it waits for the server, so a handler that calls another
--- service stalls no other connection, and a request to this program's
--- own server gets its response. A cancelled task's request ends with
--- [`Poll.CANCELLED`], and, as in [`cosmic.net`], a signal does not end
--- one. Anywhere else a request holds the thread until the response comes,
--- or a signal the innermost [`Signal.guard`] caught ends it.
---
--- The server is [`cosmic.http.server`], apart from this client so that a
--- program that only fetches does not carry the networking stack a
--- server needs.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Failure = require("cosmic.failure")
local Fields = require("cosmic.http.fields")
local Hash = require("cosmic.hash")
local Innermost = require("internal.cosmic.innermost_guard")
local Poll = require("cosmic.poll")

-- The raw module behind this one lives under the reserved
-- `internal.cosmic.` namespace, which only cosmic's own tree may require
-- (see cosmic/store.tl for why).
local type raw_http = require("internal.cosmic.http")
local type raw_socket = require("internal.cosmic.socket")

local http = require("internal.cosmic.http")
local Trust = require("internal.cosmic.trust")

local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local String = require("cosmic.string")
-- Only the type here: the networking stack loads where a failure over a
-- socket needs it, so a program that only fetches over the network does
-- not load it.
local type Net = require("cosmic.net")
local type Tls = require("cosmic.tls")

--- The longest one wait through a run for the shared transfers lasts
--- before they are pumped again, as the core's own wait does.
local PUMP_MOST_NS <const> = 1000000000

--- The most bytes [`adopted`] reads of what curl wrote at once.
local ADOPT_READ <const> = 65536

--- The function of [`Http.Options.dial`].
local type Dial = function(host: string, port: integer): (Net.Conn) | (nil, Failure)

local type Connection = require("internal.cosmic.connection")

--- A [`Http.Options.dial`] function, and the id curl knows it by: curl
--- reuses a connection only for a request with the id of the request
--- that opened it, so none goes to another dial's network.
local record DialSlot
  dial: Dial
  id: integer
end

--- What a request with [`Http.Options.dial`] carries its connections
--- over, the kept connection its transfer uses now, and why each of its
--- connections that failed failed, by curl's id for it, for the failure
--- of the request.
local record Dialing
  slot: DialSlot
  mut current?: Kept
  troubles: mut {integer: Failure}
end

--- One connection curl opened for a `dial` request, kept as long as
--- curl keeps it, so that a later request with the same `dial` that
--- curl sends over it again goes over the same dialed connection.
local record Kept
  --- curl's id for the connection.
  id: integer
  --- The far end of the socketpair curl holds the other end of.
  near: Connection.Conn
  slot: DialSlot
  host: string
  port: integer
  --- The dialed connection, once the first request over it dialed it.
  mut far?: Net.Conn
  --- The request the connection carries for now, whose failure a
  --- failed dial or connection is.
  mut user?: Dialing
  --- The tasks that carry it now, and how many times carrying began:
  --- a task of an earlier time that ends late changes nothing.
  mut tasks: mut {Poll.Task}
  mut running: boolean
  mut turn: integer
  --- Its dial failed, or a side ended: it carries nothing more.
  mut dead: boolean
  --- The dialed socket is curl's own now ([`adopted`]): no task
  --- carries it, this request's or a later one's.
  mut adopted: boolean
end

--- The open handles of requests with `dial`, each with its [`Dialing`].
--- Weak, so a handle dropped unclosed goes; [`close_handle`] takes out one
--- closed.
local dialing: mut {raw_http.Handle: Dialing} = setmetatable({}, { __mode = "k" })

--- What a request with a streamed body ([`Http.OpenOptions.body`] a
--- [`Stream.Reader`]) writes it with: the task that copies it into the
--- transfer, and why the body failed, for the failure of the request.
local record Feeding
  mut task?: Poll.Task
  mut trouble?: Failure
  --- Set by [`close_handle`] as it cancels `task`: a "cancelled" failure
  --- of the caller's Reader is otherwise a failure like any other.
  mut closed?: boolean
end

--- The open handles of requests with a streamed body, each with its
--- [`Feeding`]. Weak, so a handle dropped unclosed goes; [`close_handle`]
--- takes out one closed.
local feeding: mut {raw_http.Handle: Feeding} = setmetatable({}, { __mode = "k" })

--- The handle each [`Feeding`] writes the body of. Weak, so that the task
--- writing a body never keeps a response dropped unclosed alive.
local fed_handles: mut {Feeding: raw_http.Handle} = setmetatable({}, { __mode = "v" })

--- Every `dial` connection curl keeps, by its id.
local kept: mut {integer: Kept} = {}

--- The slot of each `dial` function, by the function's name, which
--- names it alone while it lives (a slot holds its function). Weak, so a
--- slot goes once no request or kept connection holds it.
local dial_slots: mut {string: DialSlot} = setmetatable({}, { __mode = "v" })
local last_dial_id = 0

local function dial_slot(dial: Dial): DialSlot
  local name = tostring(dial)
  local slot = dial_slots[name]
  if slot == nil or slot.dial ~= dial then
    -- 1 to 2^24 - 1, the ids curl takes, and around again: a kept
    -- connection whose slot is another goes unused ([`take`]).
    last_dial_id = last_dial_id % 0xFFFFFF + 1
    slot = { dial = dial, id = last_dial_id }
    dial_slots[name] = slot
  end
  return slot
end

--- Ends the tasks that carry `k`: each is cancelled where it waits,
--- and finds its turn over, so that it reads nothing more, and no task
--- of an earlier request takes what the next one sends. (Not killed: a
--- dial or a connection's read keeps what it waits on in its own
--- tables, which a killed task would leave behind.)
local function stop(k: Kept)
  k.turn = k.turn + 1
  k.running = false
  k.user = nil
  local tasks = k.tasks
  k.tasks = {}
  for _, task in ipairs(tasks) do
    task:cancel()
  end
end

--- Closes what carried `k`, which curl closed or never may use again.
local function drop(k: Kept)
  kept[k.id] = nil
  k.dead = true
  stop(k)
  local _, _ = k.near:close()
  local far = k.far
  if far ~= nil then
    -- An adopted socket is curl's too: shut down, curl finds it ended
    -- rather than going on over it.
    if k.adopted then local _, _ = far:shutdown("both") end
    local _, _ = far:close()
  end
end

--- Keeps each connection curl opened for an open `dial` request since
--- the last time, then drops each curl closed: in that order, so that
--- one opened and closed since is dropped too.
local function keep_dials()
  for handle, state in pairs(dialing) do
    for _, dialed in ipairs(handle:dials()) do
      -- Loaded here, so that a program that only fetches over the
      -- network does not load the networking stack.
      local Connections = require("internal.cosmic.connection")
      kept[dialed.id] = {
        id = dialed.id, near = Connections.new(dialed.socket, nil), slot = state.slot,
        host = dialed.host, port = dialed.port, tasks = {}, running = false, turn = 0, dead = false,
        adopted = false }
    end
  end
  for _, id in ipairs(http.dials_closed()) do
    local k = kept[id]
    if k ~= nil then drop(k) end
  end
end

--- Closes `handle`, first ending the tasks that carry the connections it
--- uses, if it has any: a connection's task would otherwise wait on,
--- for as long as curl keeps the connection, and a dial still running
--- would outlive the request. curl keeps a connection it can use again,
--- for the next request with the same `dial` to carry anew.
--- The task that writes a streamed body ends too: it may wait on the
--- caller's Reader for as long as that gives nothing.
local function close_handle(handle: raw_http.Handle)
  local state = dialing[handle]
  if state ~= nil then
    dialing[handle] = nil
    local k = state.current
    if k ~= nil and k.user == state then stop(k) end
  end
  local fed = feeding[handle]
  if fed ~= nil then
    feeding[handle] = nil
    fed.closed = true
    local task = fed.task
    if task ~= nil then task:cancel() end
  end
  handle:close()
  if state ~= nil then keep_dials() end
end

--- The next chunk of `reader`, a streamed request body, as its `read`
--- gives it, a raise included as its failure: the body is read in a task
--- the caller never made, whose raise would end the whole run.
local function body_read(reader: Stream.Reader): (string | false) | (nil, Failure)
  local chunk: (string | false)? = nil
  local why: Failure? = nil
  local ran, raised = pcall(function()
    local got, trouble = reader:read()
    chunk, why = got, trouble
  end)
  if not ran then return nil, Failure.new("the body's read raised: " .. tostring(raised)) end
  if chunk == nil then return nil, why or Failure.new("the body's read returned nothing") end
  return chunk!
end

--- Copies `reader`, a streamed request body, into `socket`, the
--- transfer's end that curl reads it from, until its end, which ends the
--- body, or until the transfer takes no more (it is over, or the server
--- answered first). A read that fails, or a body longer than `length`
--- bytes, fails the transfer ([`raw_http.Handle.fail_body`]) and says why
--- in `fed.trouble`.
local function feed(socket: raw_socket.Socket, reader: Stream.Reader, length: integer?, fed: Feeding)
  -- Loaded here, so that a program that only fetches over the network
  -- does not load the networking stack.
  local Connections = require("internal.cosmic.connection")
  local near <close> = Connections.new(socket, nil)
  local total = 0
  -- The chunk that brought `total` to `length`, held until the next read
  -- says whether the body ends there: curl takes the body as whole at its
  -- last byte. Below `length`, and with none, a failure is in time:
  -- [`raw_http.Handle.fail_body`] stops curl before the end.
  local held: string? = nil
  while true do
    local chunk, why = body_read(reader)
    if chunk == nil then
      -- [`close_handle`] ends the request.
      if fed.closed == true then return end
      fed.trouble = Failure.within(why!, "http: cannot read the request's body")
      break
    end
    if chunk == false then
      if held ~= nil then
        local _, _ = near:write(held)
      end
      return
    end
    total = total + #chunk
    if length ~= nil and total > length then
      fed.trouble = Failure.new(("http: the request's body is longer than opts.body_length, %s")
          :format(String.counted(length, "byte")))
      break
    end
    if length ~= nil and total == length then
      held = chunk
    else
      -- A write that fails is the transfer's end: it is over, or the
      -- server answered without reading the rest, which the response says.
      local wrote, _ = near:write(chunk)
      if wrote == nil then return end
    end
  end
  -- Before `near` closes, so that its end is read as a failure.
  local handle = fed_handles[fed]
  if handle ~= nil then handle:fail_body() end
end

--- Calls `dial`, a raise included as its failure: the dial runs in a
--- task the caller never made, whose raise would end the whole run.
local function dial_through(dial: Dial, host: string, port: integer): Net.Conn?, Failure?
  local far: Net.Conn? = nil
  local why: Failure? = nil
  local ran, raised = pcall(function()
    local conn, trouble = dial(host, port)
    far, why = conn, trouble
  end)
  if not ran then return nil, Failure.new("the dial raised: " .. tostring(raised)) end
  -- A Lua caller is not type-checked: anything but a connection would
  -- raise in this task, and end the run.
  local kind = type(far)
  if far ~= nil and kind ~= "table" and kind ~= "userdata" then far = nil end
  if far == nil then return nil, why or Failure.new("the dial returned no connection") end
  return far, nil
end

--- Adds `trouble` to the failures of the request `k` carries for now.
local function trouble_of(k: Kept, trouble: Failure)
  local user = k.user
  if user ~= nil then
    user.troubles[k.id] = trouble
  end
end

--- Marks `k` no longer carried, as its task ends, unless [`stop`] has
--- already: a run that fails closes its tasks where they wait.
local class Ending
  k: Kept
  turn: integer

  function __close(self)
    if self.k.turn == self.turn then self.k.running = false end
  end
end

--- Closes curl's end of `k`, whose bytes a stopped task lost in the
--- middle (a chunk read, or a write that failed as it was cancelled):
--- curl finds it closed, and connects again, rather than send over a
--- connection whose bytes went missing.
local function poison(k: Kept)
  k.dead = true
  local _, _ = k.near:close()
end

--- Calls `fn`, which carries `k`, a raise included as the failure of
--- the connection: the dial's connection runs code the caller never
--- ran in this task (and one kept from an earlier run may raise there),
--- whose raise would end the whole run.
local function guarded(k: Kept, turn: integer, fn: function())
  local ran, raised = pcall(fn)
  if ran or k.turn ~= turn then return end
  trouble_of(k, Failure.new(("http: the connection to %s port %d raised: %s"):format(
    k.host, k.port, tostring(raised))))
  k.dead = true
  local _, _ = k.near:close()
end

--- Moves on to `fd`, the socket under `remote`, what curl wrote to its
--- end of `k`, then puts the socket in place of curl's end
--- ([`http.adopt`]), so curl reads and writes it itself, for this
--- request and any later one over it, and no task carries its bytes.
--- No wait comes between the read that finds curl's end empty and the
--- adoption, so curl, which writes only in a pump, cannot write in
--- between. The socket must take all curl wrote without a wait: a
--- server that answers before it reads the whole request (a 413) needs
--- what it sends read while the rest goes, which only the tasks of
--- [`carry_turn`] do. True where nothing is left to carry: the socket is
--- curl's, curl closed its end, the turn is over, or a write to the
--- socket failed (the request's trouble). False where the tasks carry
--- the connection from here.
local function adopted(k: Kept, turn: integer, remote: Net.Conn, fd: integer): boolean
  local pair = k.near.fd
  while true do
    local data, _, errno = sys.read(pair, ADOPT_READ)
    if data == nil then
      if errno ~= sys.EAGAIN then return true end
      local ok, _, failed = http.adopt(k.id, fd)
      if ok then
        k.adopted = true
        -- Its peer is gone; `remote` stays open, for [`drop`] to shut the
        -- socket down under curl.
        local _, _ = k.near:close()
      end
      -- EBADF: curl closed its end, though another holder kept it open.
      return ok or failed == sys.EBADF
    end
    -- curl closed its end before the dial was made.
    if data == "" then return true end
    local put, _, _ = sys.write(fd, data)
    local sent = put or 0
    if sent < #data then
      -- The socket would wait: what is left goes as any connection's.
      local wrote, failed = remote:write(data:sub(sent + 1))
      if k.turn ~= turn then
        if wrote == nil then poison(k) end
        return true
      end
      if wrote == nil then
        trouble_of(k, Failure.within(failed!, ("http: the connection to %s port %d failed"):format(k.host, k.port)))
        k.dead = true
        local _, _ = k.near:close()
        return true
      end
      return false
    end
  end
end

--- Carries the connection `k` for the request using it: what curl
--- sends goes over the connection its dial made to its host and port,
--- dialed by the first request, and what comes back goes to curl. It ends
--- when curl closes its end, or when [`stop`] ends it, as the request's
--- response closes; the dialed connection's end of what it sends is
--- passed on to curl, which reads it as the server's. A dial that fails
--- closes curl's end, so the request fails, and says why in its
--- troubles.
local function carry_turn(k: Kept, turn: integer)
  local near = k.near
  local remote = k.far
  if remote == nil then
    local far, why = dial_through(k.slot.dial, k.host, k.port)
    if k.turn ~= turn then
      -- Stopped while it dialed: the request is gone.
      if far ~= nil then local _, _ = far:close() end
      return
    end
    if far == nil then
      trouble_of(k, Failure.within(why!, ("http: cannot dial %s port %d"):format(k.host, k.port)))
      k.dead = true
      local _, _ = near:close()
      return
    end
    k.far = far
    remote = far
    local fd = require("internal.cosmic.connection").plain_fd(far)
    if fd ~= nil and adopted(k, turn, far, fd) then return end
  end
  -- What comes back, until the dialed connection ends. Each wait may
  -- end in [`stop`], after which the task touches nothing: what it read
  -- then came past the request's response.
  local down = Poll.spawn(function()
    guarded(k, turn, function()
      while true do
        local chunk, failed = remote:read()
        if k.turn ~= turn then
          if chunk is string then poison(k) end
          return
        end
        if chunk == false then break end
        if chunk == nil then
          -- A failed connection is no clean end, which curl would take a
          -- body read to its close for: the read of the body says why.
          if failed.kind ~= "cancelled" then
            trouble_of(k, Failure.within(failed,
              ("http: the connection to %s port %d failed"):format(k.host, k.port)))
          end
          break
        end
        local wrote, _ = near:write(chunk)
        if k.turn ~= turn then
          if wrote == nil then poison(k) end
          return
        end
        if wrote == nil then break end
      end
      k.dead = true
      local _, _ = near:shutdown("write")
    end)
  end)
  k.tasks[#k.tasks + 1] = down
  -- What curl sends, until curl closes its end. A write the server
  -- refused leaves the reply on its way back to curl (a 413 before the
  -- whole body), so then `down` runs on to its end.
  local curl_ended = false
  while true do
    local chunk, _ = near:read()
    if k.turn ~= turn then
      if chunk is string then poison(k) end
      return
    end
    if chunk == nil or chunk == false then
      curl_ended = true
      break
    end
    local wrote, _ = remote:write(chunk)
    if k.turn ~= turn then
      if wrote == nil then poison(k) end
      return
    end
    if wrote == nil then break end
  end
  if curl_ended then down:cancel() end
  local _, _ = down:join()
end

local function carry(k: Kept, turn: integer)
  local _ending <close>: Ending = { k = k, turn = turn }
  guarded(k, turn, function() carry_turn(k, turn) end)
end

--- Has `k` carried for `state`, the request curl sends over it now,
--- starting its task where none runs.
local function take(k: Kept, state: Dialing)
  if k.slot ~= state.slot then
    -- Another dial's connection, whose id this one's came around to:
    -- it goes nowhere this request may, so curl finds it closed, and
    -- connects again.
    drop(k)
    return
  end
  k.user = state
  if k.running or k.dead or k.adopted then return end
  local turn = k.turn + 1
  k.turn, k.running = turn, true
  local task = Poll.spawn(function() carry(k, turn) end)
  k.tasks[#k.tasks + 1] = task
end

--- Keeps the `dial` connections curl opened and drops those it closed,
--- since the last pump, and has each open request's connection carried
--- for it.
local function carry_dials()
  keep_dials()
  for handle, state in pairs(dialing) do
    local id, going = handle:connection_id()
    local k = if going then kept[id] else nil end
    local before = state.current
    if before ~= nil and before ~= k then
      -- The transfer is over, or went on over another connection (a
      -- redirect): it needs nothing more of this one, which curl may give
      -- to another request, so its tasks end here, whether or not the
      -- response is closed yet.
      state.current = nil
      if before.user == state then stop(before) end
    end
    if k ~= nil then
      state.current = k
      if k.user ~= state then take(k, state) end
    end
  end
end

--- Why the connection `handle`'s transfer used last failed, where it
--- was a `dial` connection that failed: the dial's words, not curl's,
--- which saw only its end closed. Not a connection curl gave up on and
--- connected again, whose failure is no longer the request's.
local function dial_trouble(handle: raw_http.Handle): Failure?
  local state = dialing[handle]
  if state == nil then return nil end
  local id, _ = handle:connection_id()
  return state.troubles[id]
end

--- In a task of [`Poll.run`]: waits through the run, the other tasks
--- going on, until a shared transfer has something to do or curl's
--- timers come due, and then does it. False and [`Poll.CANCELLED`]
--- once the task is cancelled, or nil and the failure of curl's
--- multi handle.
local function pump(): boolean, string
  local fds, events, ms = http.pump_fds()
  local wait = if ms < 0 then PUMP_MOST_NS else math.min(ms * 1000000, PUMP_MOST_NS) end
  if #fds > 0 then
    local _, why = Poll.ready(fds, events, wait)
    if why ~= nil and why.kind == "cancelled" then return false, why.message end
  else
    -- A wait of 0 too, so a loop of pumps lets the other tasks run.
    local waited, why = Clock.sleep(wait)
    if not waited then return false, why.message end
  end
  local pumped, why = http.pump()
  if pumped == nil then return false, why end
  carry_dials()
  return true, ""
end

--- The [`Failure`] for the words a transfer failed with, as
--- [`Failure.of_words`] makes it, but "timeout" too where curl names its
--- `code` "timed_out" (a limit of the transfer ran out; `open` and
--- `read` give it).
local function transfer_failure(why: string, code?: string): Failure
  if code == "timed_out" then return Failure.timeout(why) end
  return Failure.of_words(why)
end

--- The body of a curl handle, which it owns.
local class HandleReader is Stream.Reader
  handle: raw_http.Handle
  mut closed: boolean

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if self.closed then return nil, Failure.of_words("http: the response is closed") end
    if dialing[self.handle] ~= nil and not Poll.in_task() then
      -- The connection's tasks run only while a task waits.
      return nil, Failure.new("http: a response over opts.dial is read in a task of Poll.run")
    end
    if Poll.in_task() then
      while self.handle:waiting() do
        local pumped, why = pump()
        if not pumped then return nil, Failure.of_words(why) end
        -- Another task may close the response while this one waits.
        if self.closed then return nil, Failure.of_words("http: the response is closed") end
      end
    end
    local chunk, why, code = self.handle:read(max_bytes)
    if chunk == nil then
      -- A body that failed fails the request, even where the server took
      -- what came of it.
      local fed = feeding[self.handle]
      local failed = fed and fed.trouble
      if failed ~= nil then return nil, failed end
      local trouble = dial_trouble(self.handle)
      if trouble ~= nil then return nil, trouble end
      if why == "" then return false end
      return nil, transfer_failure(why, code)
    end
    return chunk
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    close_handle(self.handle)
    return true
  end
end

--- The class behind [`Http.Response`], the type [`Http.open`] returns.
local class Response is Stream.Reader
  --- The final response's HTTP status code, after any redirect taken.
  status: integer
  --- The response's headers, keyed by lowercased name.
  headers: {string:string}
  --- The effective URL, after every redirect taken, with no userinfo:
  --- a user name or password in the request's URL or a redirect's is
  --- left out.
  url: string
  --- Internal: where `read` takes the body from, the handle's or a decoder over it.
  --- No caller reads or writes it.
  mut body: Stream.Reader
  --- Internal: the curl handle the response owns; nil for an HTTP/2
  --- response, which curl does not carry. No caller reads or writes it.
  handle?: raw_http.Handle
  --- Internal: present only on a response whose body is decoded (see `opts.decompress`).
  --- No caller reads or writes it.
  mut skip?: function(Response, n: integer): (true) | (nil, Failure) -- declared: interface_disagrees

  --- The next chunk of the body, as [`Stream.Reader`] reads it; decoded
  --- when `opts.decompress` asked for it.
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    return self.body:read(max_bytes)
  end

  --- Releases the body, each decoder freeing its codec and closing the
  --- reader beneath it, down to the handle.
  function close(self): (true) | (nil, Failure)
    return self.body:close()
  end

  function __close(self)
    local _, _ = self:close()
  end

  --- What curl wrote to the connection; for tests with a `script`.
  --- Raises after `close`.
  function sent(self): string
    local handle = self.handle
    if handle == nil then error("http: an HTTP/2 response keeps no copy of what was sent", 2) end
    return handle:sent()
  end
end

--- The Response over a handle whose final headers are known.
local function respond(handle: raw_http.Handle): Response
  local body: HandleReader = { handle = handle, closed = false, skip = nil }
  local response: Response = {
    status = handle:status(),
    headers = handle:headers(),
    url = handle:url(),
    handle = handle,
    body = body,
    skip = nil,
  }
  return response
end

local record Http
  --- When and how long [`Http.Options.retry`] sends a request again.
  record Retry
    --- The most requests sent in all, the first included: at least 1.
    attempts: integer
    --- The statuses that are sent again, `{429, 503}` by default. At
    --- least one, each an integer from 100 to 599.
    statuses?: {integer}
    --- How long to wait before the first retry, in nanoseconds; 1
    --- second by default. Each retry waits twice as long as the one
    --- before, up to `max_wait_ns`.
    backoff_ns?: integer
    --- The longest one wait, in nanoseconds; 60 seconds by default.
    --- Also the longest `Retry-After` that is waited out.
    max_wait_ns?: integer
  end

  --- Spaces requests out: made by [`Http.pacer`], passed as
  --- [`Http.Options.pace`]. Its state is private to the module.
  interface Pacer
    --- The least time between the starts of two requests it lets through,
    --- in nanoseconds.
    interval_ns: integer
  end

  --- One request. `follow` defaults to true, `max_redirects` to 10;
  --- a followed 303, or a 301/302 after a POST, turns the request
  --- into a GET, as RFC 9110 says. `method` is case-sensitive, as
  --- HTTP's are, and defaults to GET, or POST when there is a `body`;
  --- [`Http.request`] takes the method as its first argument instead,
  --- and [`Http.get`] sends GET and no body.
  ---
  --- `redirect_protocols`, a list of "http" and "https", names the
  --- schemes a redirect may lead to (the start URL's own is not limited
  --- by it): `{"https"}` refuses a redirect to http, and the redirect
  --- refused fails the request. By default it is `{"https"}` for a URL
  --- that starts with https, so such a request never falls back to
  --- plaintext, and both for one that starts with http;
  --- `{"http", "https"}` lets an https request follow a redirect to
  --- http. An empty list or any other entry raises (`follow = false`
  --- is how to take no redirect).
  ---
  --- A redirect to another origin (another scheme, host or port than
  --- the URL it redirects from) drops every header of `headers` from that hop
  --- and every later one, a hop back to the first origin included, but
  --- Accept, Accept-Encoding, Accept-Language, Cache-Control,
  --- Content-Length, Content-Type, Range, User-Agent and each If-*, in
  --- any case: any other might be a credential (Authorization, Cookie,
  --- X-Api-Key, Signature and whatever an API names). A caller who must
  --- send one to the new origin passes `follow = false` and follows
  --- `Location` itself. A redirect to another origin that would send the
  --- request's body again -- a 307 or 308, or a 301 or 302 after a
  --- method other than POST -- fails the request instead: a body is the
  --- caller's for the origin it named (a token form, a client secret).
  ---
  --- [`Http.request`] and [`Http.get`] read at most `max_bytes` of the
  --- body (16 MiB by default; `math.maxinteger` lifts it): a longer one
  --- fails the request, unread past the limit, and one whose
  --- Content-Length says it is longer fails before any of it is read.
  --- With `decompress` the limit counts the decoded bytes.
  --- [`Http.open`] and the downloads take no `max_bytes`: their caller
  --- reads the body a chunk at a time. A response's headers are bounded
  --- by curl: 300 KiB in one response, and twenty times that across the
  --- redirects of one request, past which it fails.
  ---
  --- While the innermost open [`Signal.guard`] has caught SIGHUP, SIGINT or SIGTERM
  --- that nothing has read, an open fails with "interrupted", and so
  --- does every `read` of a body, data at hand or not, so the guard
  --- alone ends a download whose body never makes it wait. The signal
  --- stays the guard's to read. In a task of [`Poll.run`] what a signal
  --- means is the run's to say, as for a socket: a task's request ends
  --- when the task is cancelled, not at the signal itself.
  ---
  --- A connection not made within `connect_timeout_ns` (default 30
  --- seconds) fails, and so does a transfer that moves fewer than
  --- `low_speed_bytes` (default 1) per second for `low_speed_ns`
  --- (default 60 seconds) straight; 0 turns either check off.
  --- `timeout_ns` bounds the whole request, and every request states
  --- it ([`Http.FOREVER`] for no bound): one without it raises. The
  --- transfer counts them in milliseconds, and `low_speed_ns` in whole
  --- seconds, each rounded up, so no span but 0 is read as none.
  --- `digests` is read only by [`Http.download`].
  ---
  --- `via`, a unix address ([`Net.unix`]), sends the request over the
  --- socket file at its path instead of the network. The URL still gives
  --- the request line and the Host header, so `http://docker/containers/json`
  --- over `Net.unix("/var/run/docker.sock")` asks for `/containers/json` of
  --- host `docker`; its scheme must be http or https, and no name is
  --- resolved. A proxy is never used. Only kind "unix" is taken: any
  --- other address raises, naming `via`; an empty `path` returns `nil, err`.
  --- The path must fit the system's `sun_path` (104 bytes on macOS, 108
  --- on Linux), or the request fails; a sandboxed process also needs
  --- the socket permitted, as [`Net.connect`] to a unix address does.
  --- With `via`, `follow` defaults to false, since a `Location` names a
  --- host the socket may not serve; `follow = true` follows redirects, each
  --- one through the same socket, wherever its URL points.
  ---
  --- `dial` opens each of the request's connections in place of the
  --- network: it is called with the URL's host as curl reads it (an
  --- IPv6 address normalised, without brackets, its zone after a `%`),
  --- never resolved, and its port (the
  --- scheme's default where the URL names none), and returns a
  --- [`Net.Conn`] that reaches them, or nil and why: a tailnet node's
  --- `dial`, a [`cosmic.netstack`] stack's, or a connection through a
  --- relay. curl speaks HTTP, and TLS for an https URL, over it as over
  --- a socket of its own, so the rest of these options hold as they do
  --- over the network: the server's certificate is verified against
  --- the URL's host, and a followed redirect calls `dial` again for the
  --- host and port it names, whatever they are. No proxy is used, and
  --- no name is resolved. A connection is kept, as curl keeps its own,
  --- for a later request with the same `dial` function to the same host
  --- and port, which then dials nothing: so make the function once, and
  --- pass it to each request, rather than a new one per request. No
  --- request without `dial`, or with another function, takes it. A URL
  --- with port 0 fails to dial.
  --- The connections are carried by tasks of [`Poll.run`], so a request
  --- with `dial` is made in a task: anywhere else it raises, as it does
  --- with `via` or `script` beside it, or a `dial` that is no function.
  --- A dial that fails fails the request with its [`Failure`], its
  --- message after `http: cannot dial <host> port <port>`.
  --- `connect_timeout_ns` bounds the dial and an https URL's handshake
  --- together; an http URL's dial is bounded by `timeout_ns`, the
  --- low-speed check and the dial's own limits. A dial that raises fails
  --- the request as one that fails does. The tasks that carry a
  --- request's connections, a dial still running included, end when its
  --- response is closed, so close each response from [`Http.open`]
  --- ([`Http.get`] and the rest close their own): one left open can keep
  --- [`Poll.run`] from ending. Read its body in a task: anywhere else a
  --- read fails. A dialed connection that fails while the response
  --- comes fails the body's read with its [`Failure`], after
  --- `http: the connection to <host> port <port> failed`. A dialed
  --- connection that is a socket's, in the clear (as [`Net.connect`]
  --- makes one), is handed to curl once it is made: curl reads and
  --- writes the socket itself, with no task between, as fast as over a
  --- socket of its own, and keeps it for later requests as it would.
  --- The [`Net.Conn`] is closed then, its timeout no longer counts, and
  --- a failure of the socket is curl's, as over the network.
  ---
  --- `script` is for tests: instead of connecting anywhere, the Nth
  --- connection curl opens (one request each) reads `script[N]` as the
  --- server's whole reply, and the `sent` of a [`Http.Response`] returns what curl wrote.
  --- Over https that reply is the server's side of the TLS handshake,
  --- which a canned one cannot complete, but it can carry a certificate
  --- to see how it is verified.
  ---
  --- `roots`, `ca` and `pin` choose whom an https server, and an https
  --- proxy, is trusted as. `roots` names the CA roots: "minimal"
  --- ([`Http.minimal_roots`]), "mozilla", every root this binary carries
  --- (Mozilla's root store), "none", or a list of roots this binary
  --- carries by the SHA-256 of their DER, as hex (a `:` between bytes is
  --- taken, as Mozilla's store prints them). With no `roots` a request
  --- trusts [`Http.default_roots`]: "minimal", unless `COSMIC_CA_ROOTS`
  --- or `cosmic build --roots` says "mozilla". The certificates
  --- $SSL_CERT_FILE names are trusted with any of these but "none".
  --- `ca`, PEM (one certificate or more) or one DER certificate, is
  --- trusted besides them, and alone with "none": it is how a private
  --- CA, or one server's own certificate, is pinned in code. A request
  --- that chooses roots this way never reuses a connection or a TLS
  --- session verified against other roots.
  --- `pin`, one `sha256//<base64>` or a list of them, is a public key
  --- pin: the server's key must hash to one of them
  --- ([`Http.public_key_pin`] makes one from a certificate), or the
  --- request fails. A `ca` the TLS stack cannot read, or a choice that
  --- leaves nothing to trust, returns `nil, err`.
  ---
  --- `identity`, a [`Tls.Pair`], is the certificate an https server that
  --- asks for one (mutual TLS) is shown: `cert` the PEM chain, leaf
  --- first, and `key` the leaf's PEM private key, read as [`Tls.client`]
  --- reads one. Only the URL's origin is shown it, a redirect back to it
  --- included: not a proxy, nor a redirect to another origin. A request
  --- presenting no identity, or another, never reuses a connection or
  --- a TLS session one presenting it made; a session made with one is
  --- not resumed at all. A pair [`Tls.client`] would refuse returns
  --- `nil, err` before anything is sent.
  ---
  --- `retry` sends the request again when the response's status is one
  --- of `retry.statuses` (429 and 503 by default) and attempts are left:
  --- the response is closed unread and the whole request goes again,
  --- body and all, whatever its method, since those statuses say the
  --- server did not act on it. [`Http.open`], [`Http.get`],
  --- [`Http.request`] and [`Http.download`]
  --- all do it. The wait before a retry is the response's `Retry-After`
  --- when it has one this module reads (a number of seconds, or an HTTP
  --- date, a date in the past being no wait), else `retry.backoff_ns`,
  --- doubled with each retry and capped at `retry.max_wait_ns`. A
  --- `Retry-After` longer than `max_wait_ns` is not waited out: that
  --- response is returned as it is. So is the last response when the
  --- attempts run out, as a non-2xx status is not a failure here. A
  --- request that fails (`nil` and why) is not retried. While the
  --- innermost open [`Signal.guard`] catches SIGHUP, SIGINT or SIGTERM during a
  --- wait, the wait ends and the call fails with "interrupted".
  ---
  --- `pace`, a [`Http.pacer`], spaces requests out: each request sent
  --- with it, every `retry` attempt included, first waits until the
  --- pacer's `interval_ns` has passed since the last request that pacer
  --- let start, then marks its own start. The pacer is the caller's to
  --- share: one passed to many calls spaces all of them, and across hosts
  --- if the caller passes it so; one per rate-limited API is the expected
  --- use. A `retry`'s own wait counts toward the interval, so a retried
  --- request waits the longer of the two, not their sum. A request
  --- that fails to connect still counts as a start. Each call and each
  --- retry attempt is paced, not each redirect hop followed inside one
  --- open (curl follows them there). A caller who needs every hop paced
  --- passes `follow = false` and follows `Location` itself, as the
  --- [pacing guide](../../doc/guides/http-pacing.md#every-redirect-hop)
  --- shows. The same entry points as `retry` pace. The wait ends as a
  --- retry's does: the call fails with "interrupted" when the innermost open
  --- [`Signal.guard`] catches SIGHUP, SIGINT or SIGTERM during it.
  ---
  --- An option of the wrong shape is a bug, and [`Http.open`] raises
  --- for it, naming the option: a value of the wrong Lua type (the
  --- integers take no numeric strings), a number with a fraction, or
  --- one out of range. Every integer must be at least 0;
  --- `max_redirects` is at most 32767 and `low_speed_ns` at most
  --- 65535 seconds. A `retry` raises the same way, naming
  --- `opts.retry.attempts` and the like: attempts below 1, statuses not
  --- a list of one or more integers from 100 to 599, or a span below 0.
  --- So does a `pace` that [`Http.pacer`] did not make, naming `opts.pace`.
  --- A value of the right shape that cannot be sent as given is data,
  --- returned as `nil, err`: a method that is no HTTP token, a header
  --- line [`Fields.sendable`] refuses (a name that is no token, a value
  --- holding a control byte), a URL holding NUL or one curl rejects.
  ---
  --- Each call takes its own record of these: [`Http.OpenOptions`],
  --- [`Http.GetOptions`], [`Http.RequestOptions`] and
  --- [`Http.DownloadOptions`], each with the fields only it reads.
  interface Options
    --- Request headers, name to value. A request sends `User-Agent: cosmic`
    --- unless a header here names its own `User-Agent`, in any case. An
    --- empty or blank value is sent empty, but a header the request may
    --- add itself (`Accept`, `Accept-Encoding`, `Authorization`,
    --- `Content-Length`, `Content-Type`, `Expect`, `Proxy-Authorization`,
    --- `Proxy-Connection`, `User-Agent`) is then not sent, and an empty
    --- `Connection` neither.
    headers?: {string:string}
    --- Whether to follow redirects; true by default, false with `via`.
    follow?: boolean
    --- The most redirects followed, 10 by default.
    max_redirects?: integer
    --- Whether a final status of 400 or more fails, as `curl -f` does,
    --- in place of returning it: the [`Failure`] has the status as its
    --- `code`, and its message the method, the URL, the status and the
    --- start of the body (`GET http://a/x: status 410: gone`), the URL as it
    --- was sent, escaped as [`Http.open`] escapes it. False by
    --- default, which returns every status for the caller to check.
    --- The body's start is ASCII there: any other byte, and a control
    --- byte, is written `\\xHH`.
    fail_status?: boolean
    --- The schemes a redirect may lead to: "https" alone by default
    --- for an https URL, "http" and "https" for an http one.
    redirect_protocols?: {string}
    --- A unix address to send the request over in place of the network.
    via?: Net.Address
    --- Opens each of the request's connections in place of the
    --- network, from its host and port: see above.
    dial?: function(host: string, port: integer): (Net.Conn) | (nil, Failure)
    --- How long connecting may take, in nanoseconds; 30 seconds by default.
    connect_timeout_ns?: integer
    --- How long the whole request may take, in nanoseconds, above 0;
    --- [`Http.FOREVER`] for no limit. Every request states it, so that
    --- none waits for good unseen.
    timeout_ns: integer
    --- The transfer rate, in bytes per second, under which a request
    --- is too slow; 1 by default and 0 turns the check off.
    low_speed_bytes?: integer
    --- How long it may stay under `low_speed_bytes`, in nanoseconds; 60
    --- seconds by default.
    low_speed_ns?: integer
    --- True to take an https server, or https proxy, that offers no
    --- hybrid ML-KEM key exchange, over TLS 1.2 too: its key exchange is
    --- classical, so a recording of the transfer is open to a future
    --- quantum computer. False by default, which fails such a handshake,
    --- the error naming this option.
    classical?: boolean
    --- Whether to ask for a compressed body and decode it: the request
    --- carries `Accept-Encoding: zstd, gzip, deflate` unless `headers`
    --- names an Accept-Encoding of its own, and the body is read through
    --- each coding the response's `Content-Encoding` names, the last
    --- first. `deflate` is read as zlib (RFC 9110) or, as servers also
    --- send it, raw deflate; `identity` is no coding. A coding none of
    --- these names, or more than 5 of them, fails the open (nil and why,
    --- the response closed);
    --- corrupt data, or bytes after the compressed data, fail the read,
    --- naming the coding. `headers` stay as the server
    --- sent them, so a Content-Length counts the bytes before decoding;
    --- a download's `digests` are of the bytes after it.
    --- False by default, so a body comes as the server sent it.
    decompress?: boolean
    --- Tests only: canned replies, one per connection, in place of the
    --- network. Every entry must be a string. With `retry`, an attempt
    --- reads on from the entry after the last connection the one before
    --- it opened, a followed redirect's included.
    script?: {string}
    --- The retry policy: see above. None by default, so a response of
    --- any status is returned at once.
    retry?: Retry
    --- The pacer that spaces requests out: see above. None by default.
    pace?: Pacer
    --- The CA roots to trust: "minimal", "mozilla", "none", or a list of
    --- the SHA-256 digests of roots this binary carries; when nil,
    --- [`Http.default_roots`].
    roots?: string | {string}
    --- Certificates to trust besides `roots`: PEM, or one DER.
    ca?: string
    --- Public key pins, `sha256//<base64>`, one of which the server's
    --- key must match. They are the URL's origin's: a redirect to
    --- another origin fails.
    pin?: string | {string}
    --- A certificate and its key to present to an https server that asks
    --- for one (mutual TLS), as [`Tls.ClientOptions.identity`]: see above.
    identity?: Tls.Pair
    --- The HTTP version: "1.1", the default, through curl; or "2",
    --- through [`cosmic.http.h2`] with no curl: TLS that must choose
    --- `h2` by ALPN for https, and HTTP/2 from the first byte (h2c, prior
    --- knowledge) for http. Version 2 opens one connection per request
    --- and closes it at the body's end or at `close`: an [`Http.open`]
    --- response not read to its end holds its run's tasks until it is
    --- closed. It sends through no proxy: where the proxy variable curl
    --- would read for the URL's scheme is set (`no_proxy` is not read), a
    --- request to a host off this machine fails, a loopback relay's too.
    --- It refuses `via`, `dial`, `script`, `retry`, `pace`,
    --- `low_speed_bytes`, `low_speed_ns`, any option it does not know,
    --- user info in the URL and a Host header (the URL names the host).
    --- [`Http.open`] with it runs in a task of
    --- [`Poll.run`]; [`Http.get`], [`Http.request`] and [`Http.download`]
    --- start a run where they are called outside one.
    version?: Version
  end

  --- What [`Http.Options.version`] names.
  enum Version
    "1.1"
    "2"
  end

  --- What [`Http.open`] takes: [`Http.Options`], a method and a body.
  record OpenOptions is Options
    --- The HTTP method, case-sensitive; GET, or POST when there is a `body`.
    method?: string
    --- The request body: a string, sent whole, or a [`Stream.Reader`],
    --- sent as it reads, so that no more than a chunk of it is held at a
    --- time. A Reader is read from a task of the request's [`Poll.run`]
    --- (a request with one made outside a task raises), to its end, which
    --- ends the body; it stays the caller's to close. Its body goes with
    --- `body_length` as its Content-Length, or chunked without one, on a
    --- connection of its own, and is sent once: a redirect that would
    --- send it again fails the request, and `opts.retry` with one raises.
    --- A read that fails, or raises, fails the request with its
    --- [`Failure`], after `http: cannot read the request's body`; with
    --- `body_length`, the chunk that reaches it is sent only once the
    --- read after it ends the body. With "HEAD" a Reader raises. The task reading
    --- it ends with the transfer, or when the response from
    --- [`Http.open`] is closed: close each one.
    body?: string | Stream.Reader
    --- The length in bytes of a [`Stream.Reader`] `body`, sent as its
    --- Content-Length. A body that ends shorter, or reads longer, fails
    --- the request. Only with a Reader `body`; one with a string raises.
    body_length?: integer
  end

  --- What [`Http.get`] takes: [`Http.Options`] and a limit on the body.
  record GetOptions is Options
    --- The most bytes of the body it reads, 16 MiB by default.
    max_bytes?: integer
  end

  --- What [`Http.request`] takes: [`Http.Options`], a body and a limit on
  --- the response's.
  record RequestOptions is Options
    --- The request body: a string, sent whole, or a [`Stream.Reader`],
    --- sent as it reads, so that no more than a chunk of it is held at a
    --- time. A Reader is read from a task of the request's [`Poll.run`]
    --- (a request with one made outside a task raises), to its end, which
    --- ends the body; it stays the caller's to close. Its body goes with
    --- `body_length` as its Content-Length, or chunked without one, on a
    --- connection of its own, and is sent once: a redirect that would
    --- send it again fails the request, and `opts.retry` with one raises.
    --- A read that fails, or raises, fails the request with its
    --- [`Failure`], after `http: cannot read the request's body`; with
    --- `body_length`, the chunk that reaches it is sent only once the
    --- read after it ends the body. With "HEAD" a Reader raises. The task reading
    --- it ends with the transfer, or when the response from
    --- [`Http.open`] is closed: close each one.
    body?: string | Stream.Reader
    --- The length in bytes of a [`Stream.Reader`] `body`, sent as its
    --- Content-Length. A body that ends shorter, or reads longer, fails
    --- the request. Only with a Reader `body`; one with a string raises.
    body_length?: integer
    --- The most bytes of the response's body it reads, 16 MiB by default.
    max_bytes?: integer
  end

  --- What [`Http.download`] takes: [`Http.Options`] and the digests the
  --- body must have.
  record DownloadOptions is Options
    --- The digests the body must have, as hex in either case, by
    --- algorithm: any [`Hash.Algorithm`], as `{ ["sha256"] = "..." }`.
    --- Each is computed while the body is written and must match, or the
    --- download fails naming the algorithm, the digest wanted and the one
    --- got, leaving no file. An empty digest raises.
    digests?: {Hash.Algorithm:string}
  end

  --- An open response, and a [`cosmic.stream`] Reader of its body.
  --- `status`, `headers` and `url` (the effective URL, after every
  --- redirect taken) are already known when [`Http.open`] returns them;
  --- `read` pulls the body a chunk at a time, `false` at its clean
  --- end and the same [`Failure`] again after a failure. `headers` is keyed
  --- by lowercased name, and a name the response repeats has its
  --- values joined with ", " (RFC 9110 5.3) -- Set-Cookie's, which may
  --- hold commas themselves, with "\n" instead. `close` always
  --- succeeds and is idempotent, a `<close>` variable closes the
  --- response when it goes out of scope, and a `read` after either
  --- fails. `sent` after close raises.
  type Response = Response

  --- What [`Http.request`] and [`Http.get`] return: a status, a whole
  --- body, and headers, bundled into one value since most fallible
  --- functions here return one value, or nil and a [`Failure`].
  --- [`Http.download`] and [`Http.check_certificate`] return true, or
  --- nil and a Failure.
  record Body
    --- The final response's HTTP status code, after any redirect taken.
    status: integer
    --- The whole body, as bytes.
    body: string
    --- The response headers, keyed by lower-case name, as [`Response.headers`].
    headers: {string:string}
  end

  --- The [`Http.Options.timeout_ns`] of a request meant to run until it is
  --- closed (a stream of events): no limit on the whole request. The
  --- connect limit and the stall guard (`low_speed_bytes`) still hold.
  FOREVER: integer
end

Http.FOREVER = -1

--- The roots `opts.roots = "minimal"` trusts: those of the CAs that
--- issue for most of the web (Let's Encrypt, DigiCert, Sectigo,
--- GlobalSign, Google, Amazon, Microsoft), by the SHA-256 of each
--- root's DER as lower-case hex, in a list of the caller's own. Only
--- those this binary carries are trusted, so a root Mozilla withdraws,
--- and a refreshed binary drops, is not trusted for being listed here.
function Http.minimal_roots(): {string}
  return Trust.minimal_roots()
end

local MS <const> = Clock.ms(1)
local SECOND <const> = Clock.seconds(1)

-- How an object of this module is made: see the note on objects in
-- cosmic/stream.tl.

--- The codings [`Http.Options.decompress`] asks for, best first.
local ACCEPTED <const> = "zstd, gzip, deflate"

--- Whether `head` begins a zlib stream (RFC 1950):
--- deflate's method, and a header that is a multiple of 31.
local function zlib_header(head: string): boolean
  local cmf, flg = head:byte(1, 2)
  if cmf == nil or flg == nil then return false end -- a lone byte: raw refuses it at finish
  return cmf & 0x0f == 8 and (cmf * 256 + flg) % 31 == 0
end

--- Moves `reader` forward `n` bytes by reading and discarding them:
--- nil and a Failure when it fails or ends first.
local function discard(reader: Stream.Reader, n: integer): (true) | (nil, Failure)
  local left = n
  while left > 0 do
    local chunk, trouble = reader:read(math.min(left, 65536))
    if chunk == nil then return nil, trouble end
    if chunk == false then
      return nil, Failure.new("http: truncated body while skipping")
    end
    left = left - #chunk
  end
  return true
end

--- A Reader of `source` decoded from `coding` ("zstd", "gzip",
--- "x-gzip" or "deflate"). Its codec is made from the first bytes, so
--- a body with none (a HEAD's, a 204's, a 304's) is empty, not a
--- truncated stream.
local class DecodingReader is Stream.Reader
  source: Stream.Reader
  coding: string
  mut codec?: Compress.Stream
  --- Bytes held until there are two, to tell zlib from raw deflate.
  mut head: string
  mut ended: boolean
  --- The failure every read returns after the first, its kind kept.
  mut failed?: Failure
  skip?: function(DecodingReader, n: integer): (true) | (nil, Failure)

  --- Fails the reader for good, as every Reader here does after an error.
  function fail(self, why: string): Failure
    local failed = Failure.new(("http: cannot decode the %s body: %s"):format(self.coding, why))
    self.failed = failed
    local _, _ = self.source:close()
    return failed
  end

  --- The codec for the reader's coding, made from `head`, the body's
  --- first bytes.
  function start(self, head: string): (Compress.Stream) | (nil, Failure)
    if self.coding == "zstd" then return Compress.decoder("zstd") end
    if self.coding == "deflate" then
      return Compress.decoder(if zlib_header(head) then "zlib" else "raw" end)
    end
    return Compress.decoder("gzip")
  end

  --- What the codec gives for `chunk`: its output, possibly "".
  function feed(self, chunk: string, max_bytes: integer?): (string) | (nil, Failure)
    local codec = self.codec
    if codec == nil then
      self.head = self.head .. chunk
      if #self.head < 2 and not self.ended then return "" end
      local made, trouble = self:start(self.head)
      if made == nil then return nil, self:fail(tostring(trouble)) end
      codec = made
      self.codec = made
      chunk, self.head = self.head, ""
    end
    local out, trouble = codec:update(chunk, max_bytes)
    if out == nil then return nil, self:fail(tostring(trouble)) end
    return out
  end

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    while true do
      local codec = self.codec
      if codec ~= nil and codec:pending() then
        local out, trouble = self:feed("", max_bytes)
        if out == nil then return nil, trouble end
        if out ~= "" then return out end
      elseif self.ended then
        return false
      else
        local chunk, why = self.source:read()
        if chunk == nil then
          self.failed = why
          return nil, why
        end
        if chunk == false then
          self.ended = true
          if codec == nil and self.head == "" then return false end
          -- A lone byte is too short for any coding: the codec it starts
          -- refuses it at finish, as it does any truncated body.
          if codec == nil then
            local out, trouble = self:feed("", max_bytes)
            if out == nil then return nil, trouble end
            codec = self.codec
          end
          if codec == nil then return nil, self:fail("no codec") end
          local last, trouble = codec:finish()
          if last == nil then return nil, self:fail(tostring(trouble)) end
          if codec:rest() ~= "" then
            return nil, self:fail("bytes follow the compressed data")
          end
          if last ~= "" then return last end
          return false
        end
        local out, trouble = self:feed(chunk, max_bytes)
        if out == nil then return nil, trouble end
        if out ~= "" then return out end
      end
    end
  end

  function close(self): (true) | (nil, Failure)
    local codec = self.codec
    if codec ~= nil then
      -- Frees the decoder now, not at collection.
      do local _ <close> = codec end
      self.codec = nil
    end
    return self.source:close()
  end
end

local function skip_decoding(self: DecodingReader, n: integer): (true) | (nil, Failure)
  return discard(self, n)
end

local function skip_decoded(self: Response, n: integer): (true) | (nil, Failure)
  return discard(self.body, n)
end

--- The most codings of one body, as curl's: each holds a window of up
--- to 8 MiB, which a few bytes of the body ask for.
local MOST_CODINGS <const> = 5

--- `response` with its body decoded from each coding its
--- Content-Encoding names, or nil and why when one is none this reads
--- (the response is closed then). `response` itself when it names none.
local function decoded(response: Response): Response?, string
  local named = response.headers["content-encoding"]
  if named == nil then return response, "" end
  local codings: mut {string} = {}
  for listed in named:gmatch("[^,]+") do
    local coding = String.trim(listed):lower()
    if coding ~= "identity" and coding ~= "" then
      if coding ~= "zstd" and coding ~= "gzip" and coding ~= "x-gzip" and coding ~= "deflate" then
        local _, _ = response:close()
        return nil, ("http: cannot decode a body of Content-Encoding %q"):format(coding)
      end
      codings[#codings + 1] = coding
    end
  end
  if #codings == 0 then return response, "" end
  if #codings > MOST_CODINGS then
    local _, _ = response:close()
    return nil, "http: the response's Content-Encoding names more codings than the most, " .. tostring(MOST_CODINGS)
  end
  local body: Stream.Reader = response.body
  for i = #codings, 1, -1 do
    local coding = codings[i]
    if coding ~= nil then
      local reader: DecodingReader = {
        source = body, coding = coding, codec = nil, head = "", ended = false, failed = nil,
        skip = skip_decoding,
      }
      body = reader
    end
  end
  response.body = body
  response.skip = skip_decoded
  return response, ""
end

--- The level `error` raises a refusal of `opts` at from [`counted`]:
--- past [`raw_options`], the local function that called it ([`opened`]
--- or [`downloading`]) and the public entry point that called that
--- itself, at the entry point's caller. No call on that path is a tail
--- call, which would leave no level of its own.
local CALLER <const> = 5

--- `ns` as the count of `unit` nanoseconds the raw module takes, rounded
--- up so that a span above 0 is never the 0 that curl reads as no limit;
--- nil stays nil, the raw module's default. Raises at the caller of the
--- public entry point (`CALLER`), naming `name` as the raw module's own
--- refusals do, for what is outside 0 to `most_ns`.
local function counted(ns: integer?, unit: integer, most_ns: integer,
                       name: string): integer?
  if ns == nil then return nil end
  if ns < 0 or ns > most_ns then
    error(("http: opts.%s must be between 0 and %d"):format(name, most_ns), CALLER)
  end
  return Clock.ceil(ns, unit)
end

--- The roots a request that names none trusts, "minimal" or "mozilla":
--- `COSMIC_CA_ROOTS` when it is set, else what `cosmic build --roots`
--- recorded in this executable, else "minimal". Nil and a [`Failure`]
--- when either names anything else.
function Http.default_roots(): (string) | (nil, Failure)
  local roots, why = Trust.default_roots("http")
  if roots == nil then return nil, Failure.new(why) end
  return roots
end

--- `opts.pin` as curl takes it, `;` between pins, or nil for none.
--- Raises at `CALLER` for one of the wrong shape: each pin is
--- `sha256//` and the base64 of 32 bytes, as [`Http.public_key_pin`]
--- makes it.
local function pin_of(opts: Http.Options): string?
  local pin = opts.pin
  if pin == nil then return nil end
  local pins: {string}
  if type(pin) == "string" then
    pins = { pin }
  elseif type(pin) == "table" then
    pins = pin
  else
    error("http: opts.pin must be a string or a list of them", CALLER)
  end
  if #pins == 0 then
    error("http: opts.pin must hold a pin", CALLER)
  end
  for i = 1, #pins do
    local one = pins[i]
    if type(one) ~= "string" or #one ~= 52 or not one:match("^sha256//[%w+/]+=$") then
      error(("http: opts.pin[%d] must be sha256// and the base64 of 32 bytes, as Http.public_key_pin makes"):
          format(i), CALLER)
    end
  end
  return table.concat(pins, ";")
end

--- A retry policy with its defaults filled in.
local record Policy
  attempts: integer
  statuses: {integer:boolean}
  backoff_ns: integer
  max_wait_ns: integer
end

--- `value`, a span of `opts.retry` called `name`, or `default` when nil;
--- raises at `level` for one that is no integer or is below 0.
local function span_of(value: integer?, name: string, default: integer, level: integer): integer
  if value == nil then return default end
  if math.type(value) ~= "integer" or value < 0 then
    error(("http: opts.retry.%s must be an integer of at least 0"):format(name), level + 1)
  end
  return value
end

--- `opts.retry` as a [`Policy`], or nil when there is none. Raises, naming
--- the option, for one of the wrong shape, at `level` (`CALLER` when the
--- caller is one function below [`raw_options`], which is where the
--- shape is checked).
local function retry_of(opts: Http.Options, level: integer): Policy?
  local given = opts.retry
  if given == nil then return nil end
  if type(given) ~= "table" then error("http: opts.retry must be a table", level) end
  local attempts = given.attempts
  if math.type(attempts) ~= "integer" or attempts < 1 then
    error("http: opts.retry.attempts must be an integer of at least 1", level)
  end
  local statuses: mut {integer:boolean} = {}
  local listed = given.statuses
  if listed == nil then
    statuses[429], statuses[503] = true, true
  else
    local bad = "http: opts.retry.statuses must be a list of one or more integers from 100 to 599"
    if type(listed) ~= "table" or #listed == 0 then error(bad, level) end
    for index = 1, #listed do
      local status = listed[index]
      if status == nil or math.type(status) ~= "integer" or status < 100 or status > 599 then
        error(bad, level)
      end
      statuses[status] = true
    end
  end
  local backoff = span_of(given.backoff_ns, "backoff_ns", SECOND, level)
  local max_wait = span_of(given.max_wait_ns, "max_wait_ns", 60 * SECOND, level)
  return { attempts = attempts, statuses = statuses, backoff_ns = backoff, max_wait_ns = max_wait }
end

-- The pacer [`Http.pacer`] makes. Its state is fields no caller is told
-- of: when its last request started, once one has.
local class PacerObject is Http.Pacer
  interval_ns: integer
  mut started: boolean
  mut last_ns: integer
end

local function new_pacer(interval_ns: integer): PacerObject
  local made: PacerObject = { interval_ns = interval_ns, started = false, last_ns = 0 }
  return made
end

--- A pacer that spaces requests `interval_ns` apart, to pass as
--- [`Http.Options.pace`] with each request. Nothing is shared behind it:
--- a pacer waits on the requests sent through itself alone, so make one
--- per rate-limited API and pass it to every call to that API.
---
--- A loop over items makes one pacer before it and passes it, with a
--- `retry`, to each call: `local api = Http.pacer(Clock.ms(250))`, then
--- `Http.get(base .. id, { timeout_ns = Clock.seconds(30), pace = api, retry = { attempts = 3 } })`.
---
--- A call and each of its retry attempts is one request to a pacer; the
--- redirect hops followed inside one open are not paced; to pace each,
--- pass `follow = false` and follow `Location` by hand
--- ([guide](../../doc/guides/http-pacing.md#every-redirect-hop)). A
--- request that fails to connect still counts as a start, since the
--- attempt loads the API. The first request through a pacer does not
--- wait. Raises, naming `interval_ns`, for one that is not an integer of
--- at least 0.
function Http.pacer(interval_ns: integer): Http.Pacer
  if math.type(interval_ns) ~= "integer" or interval_ns < 0 then
    error("http: pacer interval_ns must be an integer of at least 0", 2)
  end
  return new_pacer(interval_ns)
end

--- `opts.pace` as the PacerObject it is, or nil when there is none. Raises at
--- `level`, naming the option, for a value [`Http.pacer`] did not make.
local function pace_of(opts: Http.Options, level: integer): PacerObject?
  local given = opts.pace
  if given == nil then return nil end
  if given is PacerObject then return given end
  error("http: opts.pace must be made by Http.pacer", level)
end

--- The method and body a request sends, from the options of the call
--- that takes them.
local record Sent
  method?: string
  body?: string | Stream.Reader
  --- A streamed body's length in bytes, as `opts.body_length` gives it.
  length?: integer
end

--- Whether `value` is nil: of what the types say is there, which a Lua
--- caller may leave out.
local function absent(value: any): boolean
  return value == nil
end

--- Why a request of `raw`'s method and headers cannot be sent as given,
--- or "": a method that is no token, or a header line [`Fields.sendable`]
--- refuses. curl reads each as a C string and writes it as given, so
--- this is the one check of a request's head: a NUL would cut one short,
--- a CR or LF smuggle in another line. A method or headers of the wrong
--- shape is passed over, for the raw module to raise at. It takes the
--- whole options, so that no parameter declares the type a Lua caller
--- may not have kept.
local function unsendable(raw: raw_http.Options): string
  local method, headers = raw.method, raw.headers
  -- What the types say is a string a Lua caller may make another value:
  -- the raw module raises for that, which comes before any refusal of data.
  if type(method) == "string" and not Fields.token(method) then
    return "invalid method: must be an HTTP token"
  end
  if type(headers) ~= "table" then return "" end
  for name, value in pairs(headers) do
    if type(name) ~= "string" or type(value) ~= "string" then return "" end
  end
  for name, value in pairs(headers) do
    local fine, why = Fields.sendable(name, value)
    if not fine then return why! end
  end
  return ""
end

--- `opts` as the raw module reads them: its spans in the milliseconds
--- (and, for `low_speed_ns`, the seconds) it counts them in, its `pin`
--- as curl takes it, and, with `trusting`, the `ca_blob` of the roots it
--- chooses ([`Trust.chosen`], [`Trust.pem`]); or nil and why when those cannot
--- be made. `sent`, when given, is the method and body. `first`, when
--- given, is the entry of `opts.script` the request starts at.
local function raw_options(given: Http.Options, sent?: Sent,
                           trusting?: boolean, first?: integer): raw_http.Options?, string
  local opts: Http.Options = given
  if absent(opts.timeout_ns) or opts.timeout_ns == 0 then
    error("http: opts.timeout_ns is required: how long the whole request may take, in nanoseconds, above 0, " ..
        "or Http.FOREVER",
      CALLER - 1)
  end
  local via = opts.via
  local follow = opts.follow
  if via ~= nil then
    if via.kind ~= "unix" or type(via.path) ~= "string" then
      -- One level nearer than `counted`'s, raised from here directly.
      error("http: opts.via must be a unix address, as Net.unix builds one", CALLER - 1)
    end
    -- A redirect's Location names a host the socket may not serve.
    if follow == nil then follow = false end
  end
  local body: string? = nil
  local streamed = false
  if sent ~= nil and sent.body ~= nil then
    local sending = sent.body
    if sending is string then
      body = sending
    elseif type(sending) == "table" or type(sending) == "userdata" then
      streamed = true
    else
      error("http: opts.body must be a string or a Stream.Reader", CALLER - 1)
    end
  end
  local length = sent and sent.length
  if length ~= nil then
    if not streamed then
      error("http: opts.body_length is for a body that is a Stream.Reader; a string's is its own", CALLER - 1)
    end
    if math.type(length) ~= "integer" or length < 0 then
      error("http: opts.body_length must be an integer, 0 or more", CALLER - 1)
    end
  end
  if streamed then
    if not Poll.in_task() then
      error("http: a Stream.Reader opts.body is sent from a task of Poll.run", CALLER - 1)
    end
    if sent!.method == "HEAD" then
      error("http: a HEAD request sends no body", CALLER - 1)
    end
    if opts.retry ~= nil then
      error("http: opts.retry would send the body again, which a Stream.Reader opts.body cannot be", CALLER - 1)
    end
  end
  local dial = opts.dial
  if dial ~= nil then
    if type(dial) ~= "function" then
      error("http: opts.dial must be a function(host, port) that returns a Net.Conn", CALLER - 1)
    end
    if via ~= nil or opts.script ~= nil then
      error("http: opts.dial takes no opts.via or opts.script: each says where the request goes", CALLER - 1)
    end
    if not Poll.in_task() then
      error("http: opts.dial needs a task of Poll.run, whose tasks carry the request's connections",
        CALLER - 1)
    end
  end
  -- Only to raise at `CALLER`, which no deeper call can; [`opened`] reads
  -- the policy it uses.
  local _ = retry_of(opts, CALLER)
  local _ = pace_of(opts, CALLER)
  local identity = opts.identity
  if identity ~= nil and (type(identity) ~= "table" or type(identity.cert) ~= "string" or
      type(identity.key) ~= "string") then
    error("http: opts.identity must be a table of cert and key, PEM strings, as Tls.Pair", CALLER - 1)
  end
  local trust, untold = Trust.chosen(opts.roots, opts.ca, "http", CALLER - 1)
  if untold ~= "" then
    return nil, untold
  end
  local blob: string? = nil
  if trusting == true and trust ~= nil then
    local made, why = Trust.pem(trust, "http")
    if made == nil then
      return nil, why
    end
    blob = made
  end
  -- The request sends a copy of a table of headers, which no one else
  -- holds: the caller's table, checked once, could change before a retry
  -- opens again. A value of another type goes on as it is (no parameter
  -- of a function here takes it, so its declared type is not checked).
  local headers = opts.headers
  if type(headers) == "table" then
    local copy: mut {string:string} = {}
    for name, value in pairs(headers) do
      copy[name] = value
    end
    headers = copy
  end
  -- A `headers` of the wrong shape goes on, for the raw module to refuse.
  if opts.decompress == true and (headers == nil or type(headers) == "table") then
    local named = false
    local copy: mut {string:string} = {}
    for name, value in pairs(headers or {}) do
      copy[name] = value
      if type(name) == "string" and name:lower() == "accept-encoding" then named = true end
    end
    if not named then copy["Accept-Encoding"] = ACCEPTED end
    headers = copy
  end
  local script = opts.script
  if first ~= nil and script ~= nil then script = { table.unpack(script, first) } end
  -- FOREVER is no limit. Counted here: an `if` expression in the literal
  -- would add a call level, and a refusal would not be raised at `CALLER`.
  local whole_ms: integer? = nil
  if opts.timeout_ns ~= Http.FOREVER then
    whole_ms = counted(opts.timeout_ns, MS, math.maxinteger, "timeout_ns")
  end
  local raw: raw_http.Options = { -- checked: literal_shape
    unix_socket = via and via.path,
    method = sent and sent.method,
    headers = headers,
    body = body,
    body_stream = streamed,
    body_length = length,
    follow = follow,
    max_redirects = opts.max_redirects,
    redirect_protocols = opts.redirect_protocols,
    connect_timeout_ms = counted(opts.connect_timeout_ns, MS, math.maxinteger, "connect_timeout_ns"),
    timeout_ms = whole_ms,
    low_speed_bytes = opts.low_speed_bytes,
    low_speed_seconds = counted(opts.low_speed_ns, SECOND, 65535 * SECOND, "low_speed_ns"),
    classical = opts.classical,
    script = script,
    dial = if dial ~= nil then dial_slot(dial).id else nil end,
    pin = pin_of(opts),
    ca_blob = blob,
    cert_blob = identity and identity.cert,
    key_blob = identity and identity.key,
    -- In a task the run waits for the headers ([`opened`]), not curl.
    wait = not Poll.in_task(),
  }
  local unsent = unsendable(raw)
  if unsent ~= "" then return nil, unsent end
  return raw, ""
end

--- Every byte a URL never holds literally, to its escape: a space, a
--- control byte, a byte past ASCII, and `"` `<` `>` `\` `^` `` ` `` `{`
--- `|` `}` -- the bytes Python requests' requote_uri escapes. Every
--- reserved byte and `%` are left out: what they mean is the caller's.
local escape_unsafe: mut {string:string} = {}
do
  for byte = 0, 255 do
    local ch = string.char(byte)
    if byte <= 32 or byte >= 127 or ('"<>\\^`{|}'):find(ch, 1, true) ~= nil then
      escape_unsafe[ch] = ("%%%02X"):format(byte)
    end
  end
end

--- `url` as curl is handed it, or nil and why: past its scheme and
--- authority, each `%` not followed by two hex digits is written `%25`
--- (requests, finding one, writes every `%` so; this keeps the escapes
--- around it), and each byte `escape_unsafe` holds is escaped, so a URL
--- holding none of them is sent as written and one escaped already is
--- not escaped again. A space or control byte in the authority is
--- refused, naming it: a host takes no escape, and curl would refuse it
--- as "Malformed input to a URL function". The scheme is read as curl
--- reads it, with any number of slashes after its `:`, and a URL with
--- none starts with its authority.
local function sendable(url: string): string?, string
  local _, scheme_end = url:find("^[A-Za-z][A-Za-z0-9+.-]*:/*")
  local rest = url:find("[/?#]", (scheme_end or 0) + 1) or #url + 1
  local at = url:sub(1, rest - 1):find("[\0-\32\127]")
  if at ~= nil then
    local byte = url:byte(at)
    if byte == nil then return nil, "http: the URL holds a control byte" end
    local what = if byte == 32 then "a space" elseif byte == 0 then "a NUL" else ("control byte 0x%02x"):format(byte) end
    local user_end = url:find("@", at, true)
    if user_end ~= nil and user_end < rest then
      return nil, ("http: the URL holds %s at byte %d, in its user info; " ..
        "a user name or password goes in through Url.escape"):format(what, at)
    end
    return nil, ("http: the URL holds %s at byte %d, in its host, which holds none"):format(what, at)
  end
  local tail = url:sub(rest)
  local percents = tail:gsub("()%%", function(percent: integer): string
    return if tail:find("^%x%x", percent + 1) then "%" else "%25" end
  end)
  local escaped = percents:gsub('[\0-\32\127-\255"<>\\^`{|}]', escape_unsafe)
  return url:sub(1, rest - 1) .. escaped, ""
end

--- `trouble`, a failure of opening a request sent over `via`, as the
--- socket's own: where curl could not connect (`code`, the raw module's
--- name for the failure), its message names the URL's `host:port` (the
--- origin, never connected to) and not why, so the path is connected to
--- once more, as [`Net.connect`] does, for its reason. Any other failure,
--- and a path that connects this time, keep `trouble`.
local function socket_trouble(via: Net.Address, trouble: string, code: string?): string
  if code ~= "couldnt_connect" then
    return trouble
  end
  local Sockets = require("cosmic.net")
  local conn, why = Sockets.connect(via)
  if conn ~= nil then
    local _, _ = conn:close()
    return trouble
  end
  -- Its failure reads "path: reason" already.
  return "cannot connect to unix socket " .. tostring(why)
end

--- How long a `Retry-After` header value asks to wait, in nanoseconds, or
--- nil when it is neither delta-seconds nor an HTTP date. A date in the
--- past is 0. The date reader is loaded here, for cosmic.time brings in
--- cosmic.fs, which a program that never sees a dated header does not need.
local function retry_after(text: string): integer?
  local value = String.trim(text)
  if value:find("^%d+$") then
    local digits = value:gsub("^0+(%d)", "%1")
    -- Nine digits is more seconds than any `max_wait_ns` a nanosecond
    -- count holds, and keeps the product below from overflowing.
    if #digits > 9 then return math.maxinteger end
    return (math.tointeger(tonumber(digits)) or 0) * SECOND
  end
  local Time = require("cosmic.time")
  local at, _ = Time.parse_http(value)
  if at == nil then return nil end
  return math.max(at - Clock.now_ns(), 0)
end

--- How long to wait before retry number `retry` (1 for the first) of a
--- response with `headers`: its `Retry-After` when it has one that
--- reads, which may exceed `policy.max_wait_ns`, else the backoff.
local function retry_wait(headers: {string:string}, retry: integer, policy: Policy): integer
  local text = headers["retry-after"]
  if text ~= nil then
    local asked = retry_after(text)
    if asked ~= nil then return asked end
  end
  local wait = policy.backoff_ns
  for _ = 2, retry do
    if wait > policy.max_wait_ns // 2 then return policy.max_wait_ns end
    wait = wait * 2
  end
  return math.min(wait, policy.max_wait_ns)
end

-- The longest stretch a wait sleeps before asking the guard again.
local PAUSE_SLICE <const> = 100 * MS

--- Waits `ns`, in slices: true and "" once it has, or false and
--- "interrupted" at once where the innermost open [`Signal.guard`] has
--- caught a signal nothing has read yet, as an open or a read refuses
--- then, and as soon as it catches one or closes during the wait, asked
--- after each slice. In a task the other tasks go on meanwhile, and a
--- cancelled task's pause returns false and [`Poll.CANCELLED`].
local function pause(ns: integer): boolean, string
  local guard = Innermost.active()
  local stamp = 0
  if guard ~= nil then
    local before = guard.state.read
    local _ = guard:cancelled()
    stamp = guard.state.read
    if stamp ~= before then return false, "interrupted" end
  end
  local began = Clock.monotonic_ns()
  local in_task = Poll.in_task()
  while true do
    local left = ns - (Clock.monotonic_ns() - began)
    if left <= 0 then return true, "" end
    local slice = math.min(left, PAUSE_SLICE)
    -- A task's wait ends early when the task is cancelled. A sleep of the
    -- thread resumes through signals, and ends early only where the system
    -- refuses it, which ends the pause.
    local slept, why = Clock.sleep(slice)
    if not slept and in_task then return false, why.message end
    if guard ~= nil then
      local _ = guard:cancelled()
      if guard.state.closed or guard.state.read ~= stamp then return false, "interrupted" end
    end
    if not slept then return true, "" end
  end
end

--- Waits out what is left of `pacer`'s interval since its last start, ending
--- as [`pause`] does, then marks now as its start. False and why, and no
--- start marked, when the wait was cut short.
local function take_turn(pacer: PacerObject): boolean, string
  if pacer.started then
    local left = pacer.interval_ns - (Clock.monotonic_ns() - pacer.last_ns)
    if left > 0 then
      local waited, why = pause(left)
      if not waited then return false, why end
    end
  end
  pacer.started, pacer.last_ns = true, Clock.monotonic_ns()
  return true, ""
end

--- Raises, blaming the caller of a public entry point, where `opts` is
--- missing: a Lua caller is not type-checked. [`raw_options`] holds its
--- `timeout_ns`. Raises on the options core/http.c checks for curl
--- where version 2 sends without it.
local function stated(opts: Http.Options)
  if absent(opts) then
    error("http: opts is required, with timeout_ns: how long the whole request may take", 3)
  end
  -- Data the checker never saw may hold other types.
  local version, follow, most, headers = opts.version, opts.follow, opts.max_redirects, opts.headers
  if version ~= nil and version ~= "1.1" and version ~= "2" then
    error(("http: opts.version is \"1.1\" or \"2\", not %s"):format(tostring(version)), 3)
  end
  if version ~= "2" then return end
  if follow ~= nil and type(follow) ~= "boolean" then
    error(("http: opts.follow is a boolean, not a %s"):format(type(follow)), 3)
  end
  -- core/http.c's MAX_REDIRECTS.
  if most ~= nil and (math.type(most) ~= "integer" or most < 0 or most > 0x7fff) then
    error(("http: opts.max_redirects is a whole number from 0 to 32767, not %s"):format(tostring(most)), 3)
  end
  if headers ~= nil then
    if type(headers) ~= "table" then
      error(("http: opts.headers is a table of names to values, not a %s"):format(type(headers)), 3)
    end
    for name, value in pairs(headers) do
      if type(name) ~= "string" or type(value) ~= "string" then
        error(("http: opts.headers maps names to values, both strings, not %s to %s"):format(type(name), type(value)), 3)
      end
    end
  end
  local protocols = opts.redirect_protocols
  if protocols ~= nil then
    if #protocols == 0 then
      error("http: opts.redirect_protocols is empty; follow = false takes no redirect", 3)
    end
    for _, scheme in ipairs(protocols) do
      if scheme ~= "http" and scheme ~= "https" then
        error(("http: opts.redirect_protocols takes \"http\" and \"https\", not %q"):format(scheme), 3)
      end
    end
  end
end

--- The failure of a response whose status is 400 or more, for
--- `opts.fail_status`: the method, URL, status and the start of the body
--- with its control bytes and those past ASCII escaped. Closes `response`.
local function refused_status(response: Response, method: string, url: string): Failure
  local head, _ = Stream.read_up_to(response, 4096)
  local start = head or ""
  local _, _ = response:close()
  start = require("cosmic.http.h2_rules").shown(String.trim((start:gsub("%s+", " "))))
  local message = method .. " " .. require("cosmic.url").without_userinfo(url) .. ": status " .. tostring(response.status)
  if start ~= "" then message = message .. ": " .. start end
  return Failure.coded(message, response.status)
end

--- `body` when it is a [`Stream.Reader`], to send as it reads.
local function reader_of(body?: string | Stream.Reader): Stream.Reader?
  if body == nil or body is string then return nil end
  return body
end

--- [`opened`] over HTTP/2: `url` escaped, `opts` checked, and `headers`
--- what [`raw_options`] makes of them.
local function opened_h2(url: string, opts: Http.Options, sent: Sent?, headers: {string:string}?): (Response) | (nil, Failure)
  if sent ~= nil and reader_of(sent.body) ~= nil then
    return nil, Failure.new("http: opts.version \"2\" does not take opts.body as a Stream.Reader yet")
  end
  local H2Fetch = require("cosmic.http.h2_fetch")
  local untaken = H2Fetch.untaken(opts)
  if untaken ~= "" then return nil, Failure.new(untaken) end
  -- An identity the TLS stack cannot present fails before anything is
  -- sent, in core/http.c's words, whatever the URL's scheme.
  local identity = opts.identity
  if identity ~= nil then
    -- core/tls.c's identity_most, which Tls.client does not hold.
    if #identity.cert > 1 << 20 or #identity.key > 1 << 20 then
      return nil, Failure.new("invalid identity: too large: past 1 MiB")
    end
    -- verify = false: no roots to load, so only the identity can fail.
    local _, unpresentable = require("cosmic.tls").client({ identity = identity, verify = false })
    if unpresentable ~= nil then
      return nil, Failure.new("invalid identity: " .. unpresentable.message)
    end
  end
  local method = "GET"
  if sent ~= nil then method = sent.method or (if sent.body ~= nil then "POST" else "GET" end) end
  local given = sent and sent.body
  local got, why = H2Fetch.open(url, method, if given is string then given else nil end, {
    headers = headers, follow = opts.follow, max_redirects = opts.max_redirects,
    redirect_protocols = opts.redirect_protocols, connect_timeout_ns = opts.connect_timeout_ns,
    timeout_ns = opts.timeout_ns, classical = opts.classical, roots = opts.roots, ca = opts.ca, pin = opts.pin,
    identity = opts.identity,
    escape = sendable,
  })
  if got == nil then return nil, why end
  local response: Response = {
    status = got.status, headers = got.headers, url = got.url, handle = nil, body = got.body, skip = nil,
  }
  if opts.decompress == true then
    local plain, unplain = decoded(response)
    if plain == nil then return nil, Failure.of_words(unplain) end
    response = plain
  end
  if opts.fail_status == true and response.status >= 400 then
    return nil, refused_status(response, method, url)
  end
  return response
end

--- [`Http.open`]'s work, which each public entry point that opens
--- calls itself (`CALLER`), sending `sent`'s method and body.
local function opened(url: string, opts: Http.Options, sent: Sent?): (Response) | (nil, Failure)
  local escaped, refused = sendable(url)
  if escaped == nil then
    return nil, Failure.of_words(refused)
  end
  url = escaped
  -- Held through every attempt, so that each has the id `raw` carries.
  local slot = if opts.dial ~= nil then dial_slot(opts.dial) else nil end
  local raw, unmade = raw_options(opts, sent, true)
  if raw == nil then
    return nil, Failure.of_words(unmade)
  end
  if opts.version == "2" then return opened_h2(url, opts, sent, raw.headers) end
  local policy = retry_of(opts, CALLER - 1)
  local pacer = pace_of(opts, CALLER - 1)
  local attempt = 1
  -- The entry of `opts.script` the attempt starts at: every open starts
  -- its script over, so each is handed the entries after the last
  -- connection of the one before.
  local first = 1
  while true do
    if pacer ~= nil then
      local turned, why = take_turn(pacer)
      if not turned then return nil, Failure.of_words(why) end
    end
    local handle, trouble, code = http.open(url, raw)
    local state: Dialing? = nil
    local dialed_trouble: Failure? = nil
    if handle ~= nil and slot ~= nil then
      state = { slot = slot, troubles = {} }
      dialing[handle] = state
    end
    local fed: Feeding? = nil
    local reader = sent and reader_of(sent.body)
    local socket = handle and handle:body_socket()
    if handle ~= nil and reader ~= nil and socket ~= nil then
      local length = sent and sent.length
      local feeder: Feeding = {}
      fed_handles[feeder] = handle
      feeder.task = Poll.spawn(function() feed(socket, reader, length, feeder) end)
      feeding[handle] = feeder
      fed = feeder
    end
    if handle ~= nil and raw.wait == false then
      -- Opened with `wait = false`: the run waits for the final headers.
      local waited, why = true, ""
      while waited and not handle:ready() do waited, why = pump() end
      if not waited then
        dialed_trouble = dial_trouble(handle)
        close_handle(handle)
        handle, trouble, code = nil, why, nil
      else
        local settled, failure, failed = handle:settled()
        if settled == nil then
          dialed_trouble = dial_trouble(handle)
          close_handle(handle)
          handle, trouble, code = nil, failure, failed
        end
      end
    end
    if handle == nil then
      -- The body's words, not curl's, which saw only it end short.
      local failed = fed and fed.trouble
      if failed ~= nil then return nil, failed end
      -- The dial's words, not curl's, which saw only its end closed.
      if dialed_trouble ~= nil then return nil, dialed_trouble end
      if opts.via ~= nil then
        return nil, transfer_failure(socket_trouble(opts.via, trouble, code), code)
      end
      return nil, transfer_failure(trouble, code)
    end
    local again = false
    if policy ~= nil and attempt < policy.attempts and policy.statuses[handle:status()] == true then
      local wait = retry_wait(handle:headers(), attempt, policy)
      if wait <= policy.max_wait_ns then
        first = first + handle:connections()
        close_handle(handle)
        if wait > 0 then
          local waited, why = pause(wait)
          if not waited then return nil, Failure.of_words(why) end
        end
        again = true
      end
    end
    if not again then
      local response = respond(handle)
      if opts.decompress == true then
        local plain, why = decoded(response)
        if plain == nil then return nil, Failure.of_words(why) end
        response = plain
      end
      if opts.fail_status == true and response.status >= 400 then
        local method = "GET"
        if sent ~= nil then
          method = sent.method or (if sent.body ~= nil then "POST" else "GET" end)
        end
        return nil, refused_status(response, method, url)
      end
      return response
    end
    attempt = attempt + 1
    if opts.script ~= nil then
      raw, unmade = raw_options(opts, sent, true, first)
      if raw == nil then return nil, Failure.of_words(unmade) end
    end
  end
end

--- The most bytes of a body [`Http.request`] and [`Http.get`] read
--- when `opts.max_bytes` is not given.
local DEFAULT_MAX_BYTES <const> = 16 << 20

--- `given`, an `opts.max_bytes`, or the default; raises at the caller
--- of the public entry point for one that is no integer of at least 0.
local function body_limit(given: integer?): integer
  if given == nil then return DEFAULT_MAX_BYTES end
  if math.type(given) ~= "integer" or given < 0 then
    error("http: opts.max_bytes must be an integer of at least 0", 3)
  end
  return given
end

--- Why a body longer than `limit` is refused.
local function over(limit: integer): string
  return "http: the body is longer than opts.max_bytes, " .. String.counted(limit, "byte")
end

--- `response`'s whole body, read and closed, as [`Http.Body`]; nil and
--- a [`Failure`] for one that fails to read or is longer than `limit`
--- bytes, read no further than the byte past it. `encoded` says the body
--- is decoded from a Content-Encoding, whose Content-Length counts the
--- bytes before decoding. The Content-Length of a response to `method`
--- HEAD, or of a 1xx, 204 or 304, names a body that is never sent (RFC
--- 9110 8.6), so it refuses nothing.
local function whole(response: Response, limit: integer, encoded: boolean, method: string): (Http.Body) | (nil, Failure)
  local status = response.status
  local bodiless = method == "HEAD" or status // 100 == 1 or status == 204 or status == 304
  local length = math.tointeger(tonumber(response.headers["content-length"] or ""))
  if not encoded and not bodiless and length ~= nil and length > limit then
    local _, _ = response:close()
    return nil, Failure.new(over(limit))
  end
  local parts: mut {string} = {}
  local got = 0
  while true do
    local left = limit - got
    local want = 65536
    if left < want then want = left + 1 end
    local chunk, trouble = response:read(want)
    if chunk == nil then
      local _, _ = response:close()
      return nil, trouble
    end
    if chunk == false then
      local _, _ = response:close()
      break
    end
    got = got + #chunk
    if got > limit then
      local _, _ = response:close()
      return nil, Failure.new(over(limit))
    end
    parts[#parts + 1] = chunk
  end
  return { status = response.status, body = table.concat(parts), headers = response.headers }
end

--- Raises a refusal of `opts` at the public entry point's caller, as
--- [`opened`] would: a version 2 request checks its options here, before
--- the run it opens in, since a level counted inside the run would not
--- reach the caller. A level of its own for [`raw_options`], as
--- [`opened`] is.
local function checked(opts: Http.Options)
  local _, _ = raw_options(opts)
end

--- `fetch()` in a task of [`Poll.run`]: where it is called, in a task or
--- a run's coroutine, else in a run of its own ([`Poll.within`]).
local function within(fetch: function(): (Http.Body) | (nil, Failure)): (Http.Body) | (nil, Failure)
  local body: Http.Body? = nil
  local failure: Failure? = nil
  Poll.within(function()
    body, failure = fetch()
  end)
  local got = body
  if got ~= nil then return got end
  return nil, failure or Failure.new("http: the request ended with no response")
end

--- Opens `url`, blocking until the final response's headers arrive.
--- The body is not read yet -- call `response:read(max_bytes)` until it
--- returns `false` for a clean end, or use [`Http.request`] (or
--- [`Http.get`]) to read it all at once.
---
--- Past its host, `url` is sent with each byte a URL never holds
--- literally written as `%` and two uppercase hex digits -- a space,
--- a control byte, a byte past ASCII (UTF-8's, so "é" goes as `%C3%A9`),
--- and `"` `<` `>` `\` `^` `` ` `` `{` `|` `}`, as Python requests
--- escapes them -- and a `%` not followed by two hex digits as `%25`.
--- Everything else goes as written: an escape already there, so an
--- escaped URL is not escaped twice, and every reserved byte (`/` `?`
--- `#` `&` `=` `+` `:` `@` `;` `,` `$` `!` `'` `(` `)` `*` `[` `]`), whose
--- meaning in the URL is the caller's. So a name meant literally that
--- may hold a reserved byte or a `%` (a file named "50% off?.txt") goes
--- in through [`Url.escape`], a path segment or query value at a time.
--- A space or control byte in the host or user info fails, naming
--- the byte; a user name or password goes in through [`Url.escape`].
--- A failure is nil and a [`Failure`]: of kind "cancelled" when a caught
--- signal stopped it, "timeout" when the wait of a
--- [`Poll`] task ran out ([`Poll.TIMEOUT`]) or a limit such as
--- `opts.timeout_ns` did (its message curl's, "Operation timed out after
--- ..."), else "other".
function Http.open(url: string, opts: Http.OpenOptions): (Response) | (nil, Failure)
  stated(opts)
  local response, trouble = opened(url, opts, { method = opts.method, body = opts.body, length = opts.body_length })
  if response == nil then
    return nil, trouble
  end
  return response
end

--- Sends a GET for `url` and reads the whole body: [`Http.request`]
--- with "GET", `url` escaped as [`Http.open`] escapes it. Fails on a
--- connection or protocol error the same way [`Http.open`] does; a
--- non-2xx status is not itself a failure here -- check
--- `result.status`. [`Http.request`] sends any method, and a body.
function Http.get(url: string, opts: Http.GetOptions): (Http.Body) | (nil, Failure)
  stated(opts)
  local limit = body_limit(opts.max_bytes)
  if opts.version == "2" then
    checked(opts)
    return within(function(): (Http.Body) | (nil, Failure)
      local response, trouble = opened(url, opts, nil)
      if response == nil then return nil, trouble end
      return whole(response, limit, opts.decompress == true, "GET")
    end)
  end
  local response, trouble = opened(url, opts, nil)
  if response == nil then
    return nil, trouble
  end
  local body, why = whole(response, limit, opts.decompress == true, "GET")
  if body == nil then return nil, why end
  return body
end

--- Sends `method` to `url`, with `opts.body` when given, and reads the
--- whole response: its status, headers and body. `method` is
--- case-sensitive, as HTTP's are ("PUT", "DELETE", "PATCH", ...);
--- [`Http.open`] is the same request with its body read a chunk at a
--- time, and escapes `url` as this does. Fails on a connection or
--- protocol error the same way [`Http.open`] does; a non-2xx status is
--- not itself a failure here -- check `result.status`. A body goes
--- with the `Content-Type` its headers name, or
--- `application/x-www-form-urlencoded` without one, as curl sends it.
---
---     local put = assert(Http.request("PUT", "https://example.com/items/1",
---       { timeout_ns = Clock.seconds(30), headers = { ["Content-Type"] = "application/json" }, body = '{"n":1}' }))
---     local gone = assert(Http.request("DELETE", "https://example.com/items/1", { timeout_ns = Clock.seconds(30) }))
---     print(put.status, gone.status)
---
--- An empty `method`, or an `opts.body` with "HEAD", raises: the
--- request would not be the one asked for. A GET may carry a body (a
--- search API's query), sent as it is with the method named.
function Http.request(method: string, url: string, opts: Http.RequestOptions): (Http.Body) | (nil, Failure)
  stated(opts)
  if method == nil or method == "" then -- checked: compare_disjoint
    error("http: Http.request's method is empty; name one, as \"GET\" or \"PUT\"", 2)
  end
  -- core/http.c's set_method drops a body sent with HEAD.
  if opts.body ~= nil and method == "HEAD" then
    error(("http: Http.request sends no body with %s"):format(method), 2)
  end
  local limit = body_limit(opts.max_bytes)
  if opts.version == "2" then
    checked(opts)
    return within(function(): (Http.Body) | (nil, Failure)
      local response, trouble = opened(url, opts, { method = method, body = opts.body, length = opts.body_length })
      if response == nil then return nil, trouble end
      return whole(response, limit, opts.decompress == true, method)
    end)
  end
  local response, trouble = opened(url, opts, { method = method, body = opts.body, length = opts.body_length })
  if response == nil then
    return nil, trouble
  end
  local body, why = whole(response, limit, opts.decompress == true, method)
  if body == nil then return nil, why end
  return body
end

-- Own both resources while a writer or a hasher may raise: a failed
-- call must not leave a staged file waiting for garbage collection.
local class PendingDownload
  mut response?: Response
  mut file?: Stream.FileWriter

  function __close(self)
    local response = self.response
    if response ~= nil then local _, _ = response:close() end
    local file = self.file
    if file ~= nil then local _, _ = file:abort() end
  end
end

--- An algorithm and the hex digest a download must have by it.
local record Given
  algorithm: Hash.Algorithm
  wanted: string
end

--- The level of a download's public entry point's caller, from
--- [`wanted_digests`], which `downloading` calls first.
local DIGESTS_CALLER <const> = 4

--- Every [`Hash.Algorithm`], ranked in the order a download checks
--- them, so the first mismatch reported is the same each time: sha256,
--- sha512 and sha3-256 first, then [`Hash.algorithms`]' order.
local DIGEST_RANKS <const>: mut {string:integer} = { ["sha256"] = 1, ["sha512"] = 2, ["sha3-256"] = 3 }
do
  local rank = 3
  for _, name in ipairs(Hash.algorithms) do
    if DIGEST_RANKS[name] == nil then
      rank = rank + 1
      DIGEST_RANKS[name] = rank
    end
  end
end

--- The digests a download is held to, from `opts.digests`, in
--- [`DIGEST_RANKS`]' order. Raises, blaming the public entry point's
--- caller, on an empty digest or an algorithm [`Hash`] does not know.
local function wanted_digests(opts: Http.DownloadOptions): {Given}
  local by: mut {Hash.Algorithm:string} = {}
  for algorithm, hex in pairs(opts.digests or {}) do
    if DIGEST_RANKS[algorithm] == nil then
      error(("http: opts.digests names %s, which is no Hash.Algorithm"):format(tostring(algorithm)), DIGESTS_CALLER)
    end
    if hex == "" then
      error(("http: opts.digests[%q] must be a digest in hex, not empty"):format(algorithm), DIGESTS_CALLER)
    end
    by[algorithm] = hex:lower()
  end
  local out: mut {Given} = {}
  for algorithm, hex in pairs(by) do
    out[#out + 1] = { algorithm = algorithm, wanted = hex }
  end
  table.sort(out, function(a: Given, b: Given): boolean
    return assert(DIGEST_RANKS[a.algorithm]) < assert(DIGEST_RANKS[b.algorithm])
  end)
  return out
end

--- The outcome of a download, classified where it succeeds or fails.
local enum DownloadKind
  "downloaded"
  "http_status"
  "digest_mismatch"
  "failed"
end

--- One completed download, as `downloading` returns it. `reason` is
--- empty on success; it adds no caller URL to a failure's reason.
local record DownloadResult
  --- Success, HTTP rejection, checksum mismatch, or another failure.
  kind: DownloadKind
  --- Empty on success; otherwise the human reason, without an added URL.
  reason: string
  --- Present only for `failed` from a step that gave a [`Failure`]: it,
  --- so its kind (a timeout, a cancel) is kept.
  failure?: Failure
  --- Present only for `http_status`: the rejected response's status.
  status?: integer
  --- Present only for `digest_mismatch`: the checked algorithm.
  algorithm?: Hash.Algorithm
  --- The supplied checksum, lowercased.
  expected?: string
  --- The computed digest as lower-case hex.
  actual?: string
end

--- [`Http.download`]'s work.
local function downloading(url: string, path: string,
                           opts: Http.DownloadOptions): DownloadResult
  local record Check
    algorithm: Hash.Algorithm
    hex: string
    hashing: Stream.Hashing
  end
  local given: {Given} = wanted_digests(opts)
  local checks: mut {Check} = {}
  for _, pair in ipairs(given) do
    local hashing, trouble = Stream.hashing(pair.algorithm)
    if hashing == nil then return { kind = "failed", reason = tostring(trouble) } end
    checks[#checks + 1] = { algorithm = pair.algorithm, hex = pair.wanted, hashing = hashing }
  end
  local pending <close>: PendingDownload = { response = nil, file = nil }
  -- `opts` is checked here, so a refusal is raised at `CALLER`; the open
  -- goes through [`opened`], a level deeper, which finds nothing more to
  -- refuse.
  local _, _ = raw_options(opts)
  local response, open_trouble = opened(url, opts, nil)
  pending.response = response
  if response == nil then
    return { kind = "failed", reason = tostring(open_trouble), failure = open_trouble }
  end
  if response.status < 200 or response.status >= 300 then
    return { kind = "http_status", status = response.status, reason = "HTTP " .. tostring(response.status) }
  end
  local file, create_trouble = Stream.create(path)
  pending.file = file
  if file == nil then
    return { kind = "failed", reason = tostring(create_trouble), failure = create_trouble }
  end
  local sink: Stream.Writer = file
  for _, check in ipairs(checks) do
    sink = Stream.tee(sink, check.hashing)
  end
  local copied, trouble = Stream.copy(response, sink)
  local _, _ = response:close()
  pending.response = nil
  if copied == nil then
    return { kind = "failed", reason = tostring(trouble), failure = trouble }
  end
  for _, check in ipairs(checks) do
    local digest, digest_trouble = check.hashing:digest()
    if digest == nil then
      return { kind = "failed", reason = digest_trouble }
    end
    local hex = Codec.hex(digest)
    if hex ~= check.hex then
      return { kind = "digest_mismatch", algorithm = check.algorithm, expected = check.hex, actual = hex,
        reason = path .. ": " .. check.algorithm .. " mismatch: want " .. check.hex .. ", got " .. hex }
    end
  end
  local committed, commit_trouble = file:sync()
  if committed then committed, commit_trouble = file:close() end
  if not committed then
    return { kind = "failed", reason = tostring(commit_trouble), failure = commit_trouble }
  end
  pending.file = nil
  return { kind = "downloaded", reason = "" }
end

--- Raises on `opts.digests` at the public entry point's caller, as
--- [`downloading`] would, for a version 2 download that reads them in a
--- run.
local function digests_checked(opts: Http.DownloadOptions)
  local _ = wanted_digests(opts)
end

--- Downloads `url` to `path` as `curl -fLo` or `wget` would.
---
--- It streams to a fresh temporary file beside `path`
--- ([`Stream.create`]'s, so two downloads never share one and a planted
--- symlink is never followed) and renames it into place only once the
--- transfer is complete, synced to disk and, when `opts.digests` is
--- given, verified: a reader never sees a partial file at the final name. Fails on a non-2xx status (a
--- redirect `opts.follow` already took does not count) or a checksum
--- mismatch, and removes the temporary file on every failure, a signal
--- the innermost [`Signal.guard`] caught ("interrupted") included: every
--- read of the body asks the guard, the last one, which finds the body's
--- end, among them.
---
--- It returns `true`, or nil and a [`Failure`]. An HTTP rejection,
--- a status `curl -f` fails on too, is of kind "library", its `code` the status and its message
--- `url: HTTP 404`, less the user info of `url`. A checksum mismatch is of kind "mismatch", its path
--- `path` and its message naming the algorithm and both digests. Other failures keep their words, of kind
--- "cancelled" where a signal stopped it and
--- "timeout" where a limit ran out, as [`Http.open`] gives them.
function Http.download(url: string, path: string, opts: Http.DownloadOptions): (true) | (nil, Failure)
  stated(opts)
  local result: DownloadResult
  if opts.version == "2" then
    checked(opts)
    digests_checked(opts)
    local got: DownloadResult? = nil
    Poll.within(function() got = downloading(url, path, opts) end)
    result = got or { kind = "failed", reason = "http: the download ended with no result" }
  else
    result = downloading(url, path, opts)
  end
  if result.kind == "downloaded" then return true end
  local status = result.status
  if result.kind == "http_status" and status ~= nil then
    return nil, Failure.coded(require("cosmic.url").without_userinfo(url) .. ": HTTP " .. tostring(status), status)
  end
  if result.kind == "digest_mismatch" then
    return nil, Failure.mismatch(assert(result.algorithm) .. " mismatch: want " .. assert(result.expected) ..
        ", got " .. assert(result.actual), path)
  end
  return nil, result.failure or Failure.of_words(result.reason)
end

--- Whether the TLS stack reads `der` as one X.509 certificate, as it
--- reads each CA root this binary trusts: true, or nil and a
--- [`Failure`]. A certificate it cannot read is one it would never
--- trust, so a set of roots is worth checking with this before a binary
--- carries it. Raises when there was no memory to read it.
function Http.check_certificate(der: string): (true) | (nil, Failure)
  local ok, why = http.check_certificate(der)
  if not ok then return nil, Failure.new(why) end
  return true
end

--- The public key pin of `cert`, one certificate as PEM or DER, as
--- `opts.pin` and curl's `--pinnedpubkey` take it: `sha256//` and the
--- base64 of the SHA-256 of its SubjectPublicKeyInfo. Nil and a
--- [`Failure`] when the TLS stack cannot read `cert` as exactly one
--- certificate. Raises when there was no memory to read it.
---
---     local pin = assert(Http.public_key_pin(assert(Fs.read("server.pem"))))
---     local got = assert(Http.get("https://internal.example/", { timeout_ns = Clock.seconds(30), pin = pin }))
function Http.public_key_pin(cert: string): (string) | (nil, Failure)
  local spki, why = http.public_key(cert)
  if spki == nil then
    return nil, Failure.new(why)
  end
  return "sha256//" .. Codec.base64(Hash.sha256(spki))
end

return Http
