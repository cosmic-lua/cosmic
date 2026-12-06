--- Server-sent events for [`cosmic.web`]: [`Sse.format_event`] writes one
--- event in the wire format, [`Sse.EventStream`] responds to a request
--- with a stream of them, and [`Sse.Hub`] fans events out to the streams
--- of many clients, with a replay ring for a browser that reconnects.
--- The other side reads a stream: [`Sse.read`] hands each event's data
--- on as it comes, built on [`Sse.splitter`].
---
---     local hub = Sse.new_hub{}
---     local app = Web.app{
---       hubs = { hub },
---       routes = {
---         Web.get("/events", function(req: Web.Request): Web.Response
---           local sub, why = hub:subscribe({ "orders" }, { after = Sse.last_event_id(req) })
---           if sub == nil then
---             return Web.text(tostring(why), { status = 503, headers = { ["Retry-After"] = "5" } })
---           end
---           return Sse.EventStream(req, sub)
---         end),
---       },
---     }
---     hub:publish("orders", Sse.text("order-added", "order 17"))
---
--- A stream is a chunked `text/event-stream` reply whose body is read as it
--- is sent. The hub never makes a publisher wait: a subscriber that cannot
--- keep up is settled by its overflow policy, and a slow client costs only
--- its own queue. Everything runs in the tasks of one [`Poll.run`], so
--- nothing here is locked.
---
---     local response <close> = assert(Http.open(url, { timeout_ns = Clock.seconds(30) }))
---     assert(Sse.read(function(): (string | false) | (nil, Failure) return response:read() end,
---       function(data: string): (boolean) | (nil, Failure) print(data); return true end))
--- @public

local Channel = require("cosmic.channel")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Html = require("cosmic.html")
local Json = require("cosmic.json")
local Response = require("cosmic.web.response")
local Stream = require("cosmic.stream")
local Types = require("cosmic.web.types")
local Failure = require("cosmic.failure")

local record Sse
  --- One event. Every field is optional; a field that holds a line ending
  --- where the wire format could not carry it raises in [`Sse.format_event`].
  record Event
    --- The `id:` field: the client echoes the last one it saw in
    --- `Last-Event-ID`. Must not hold CR, LF or NUL (raises). An empty id
    --- resets the client's.
    id?: string
    --- The `event:` field (a client sees "message" when none): htmx's
    --- `sse-swap="name"` listens for it. Must not hold CR, LF or NUL
    --- (raises; a browser drops an event whose name holds NUL).
    event?: string
    --- The `data:` field; any line ending (LF, CR, CRLF) splits it into
    --- one `data:` line each, so a client rejoins them with LF. For htmx,
    --- an HTML fragment. A client drops an event that has no data.
    data?: string
    --- The `retry:` field, the client's reconnection delay in
    --- milliseconds; nil or 0 for none. Anything else but a positive
    --- integer raises.
    retry?: integer
    --- A comment (`: text` lines), which a client ignores: a heartbeat.
    comment?: string
  end

  --- Where a stream gets its events from.
  interface EventSource
    --- The next event, waiting at most `timeout_ns` (no limit when nil):
    --- `false` at the end of the stream, nil and a [`Failure`] of kind
    --- "timeout" when none came in time, and nil and another Failure
    --- when it failed, which also ends the stream. The stream asks with
    --- a timeout no longer than its next heartbeat or its end
    --- (`max_age_ns`), and none when it has neither: the server closes the stream of a client that leaves
    --- ([`cosmic.http.server.Reply`]'s `until_gone`), which closes the
    --- source and wakes the wait. A source whose `close` does not wake its `next` holds such
    --- a stream open until the server kills its task.
    next: function(EventSource, timeout_ns?: integer): (Event | false) | (nil, Failure)
    --- Ends the source: a `next` that waits wakes and returns the end.
    --- Safe to call twice, and never waits (the stream calls it from the
    --- app's stop and from a killed task's `<close>`).
    close: function(EventSource)
  end

  --- What [`Sse.EventStream`] takes.
  record EventStreamOptions
    --- A heartbeat comment every this many nanoseconds without an event
    --- (15 seconds when nil; 0 sends none), so a proxy between keeps the
    --- connection open. A client that left is found without it, at once.
    heartbeat_ns?: integer
    --- The `retry:` sent first, in milliseconds (3000 when nil; 0 sends
    --- none).
    retry_ms?: integer
    --- Events sent before the first of the source.
    initial?: {Event}
    --- Headers added to the response, replacing one of the same name; a
    --- list writes one line per element.
    headers?: {string: string | {string}}
    --- The longest the stream lives, in nanoseconds (none when nil): it
    --- ends cleanly then, and the browser reconnects with its
    --- `Last-Event-ID`. How a deploy rotates streams, and a session is
    --- checked again.
    max_age_ns?: integer
    --- Called once when the stream is over, with why: "end" (the source
    --- or `max_age_ns` ended it, also the app stopping), "client" (the
    --- client left, seen at once (on macOS within about 250 ms), a half-close of its
    --- sending side counted as leaving, or the server closed it
    --- unfinished: the task was killed) or "failed: <why>" (the source
    --- failed). For a log line or a counter.
    on_close?: function(why: string)
  end

  --- A hub's subscription to some topics: an [`Sse.EventSource`] holding
  --- the events published since it began, in order.
  interface Subscription is EventSource
    --- True when the `after` it was given was not in the replay ring
    --- (older than it holds, or from before a restart): its first event is
    --- a synthetic `reset`, on which the page should fetch its state anew.
    gap: boolean
    --- Whether the subscription is over: closed, or cut off by its
    --- overflow policy. Its queued events are still delivered.
    closed: function(Subscription): boolean
    --- How many events its overflow policy discarded.
    dropped: function(Subscription): integer
  end

  --- Fan-out of events to the subscriptions of topics.
  interface Hub is Types.Closable
    --- Delivers `ev` to every subscription of `topic`, keeping it in the
    --- topic's replay ring, and returns how many it reached. Never waits.
    --- An event without an id, or with an empty one, gets the hub's next
    --- (a count, as text): an empty id would reset the client's, and the
    --- event could not be resumed after.
    --- Raises for an event [`Sse.format_event`] refuses and one whose data
    --- is over `max_event_bytes`: a fault of the program.
    publish: function(Hub, topic: string, ev: Event): integer
    --- A subscription to `topics`, starting after the event with id
    --- `opts.after` (the request's [`Sse.last_event_id`]) when a ring of
    --- one of the topics still holds it, else `gap` is set and it starts
    --- with a `reset` event. Without `after` it starts with the next
    --- publish. Nil and a [`Failure`] when over a limit (message "full")
    --- or the hub is closed ("closed").
    subscribe: function(Hub, topics: {string}, opts?: SubscribeOptions): (Subscription) | (nil, Failure)
    --- How many subscriptions are open, to `topic` when given.
    subscribers: function(Hub, topic?: string): integer
    --- Closes every subscription: their streams end and the browsers
    --- reconnect, to this process or its successor. A closed hub refuses
    --- `subscribe`. Safe to call twice.
    close: function(Hub)
    --- Closes the hub when the server of `app` begins to stop, as the
    --- app's `hubs` do.
    attach: function(Hub, app: Types.App)
  end

  --- What [`Sse.new_hub`] takes.
  record HubOptions
    --- Events kept per topic for `Last-Event-ID` replay (256 when nil; 0
    --- for none, which makes every reconnect a gap).
    replay?: integer
    --- Each subscription's queue, in events (256 when nil), beside the
    --- events its replay queues first.
    queue?: integer
    --- What a full queue does: "close" (the default: the subscription is
    --- cut off once it has delivered what it holds, and the browser
    --- reconnects and replays), "drop_oldest" (a view that wants only
    --- the latest) or "drop_newest". "block" is not offered: it would
    --- make a publisher wait.
    overflow?: Channel.Overflow
    --- Subscriptions per topic (no limit when nil).
    max_per_topic?: integer
    --- Subscriptions in all (no limit when nil).
    max_total?: integer
    --- The most bytes of data one event may hold (65536 when nil).
    max_event_bytes?: integer
  end

  --- Reads an event stream as it comes ([`Sse.splitter`]).
  record Splitter
    --- The data of each event `chunk` completes, in order, or nil where
    --- an event holds more bytes than the splitter allows.
    feed: function(chunk: string): {string}?
    --- The data of each event the stream's end completes: a CR held at
    --- the end of the last chunk, in case a LF came next, ends a line.
    finish: function(): {string}
  end

  --- What [`Sse.read`] takes.
  record ReadOptions
    --- The most bytes of an event not yet whole to hold, its line ends
    --- and field names counted: 4 MiB when nil. A chunk is read whole,
    --- so what is held may pass it by one chunk's size before the read
    --- fails.
    max_bytes?: integer
    --- Hand on an event the stream ends inside, with no blank line
    --- after it, which the format drops: some streams end so. `act`
    --- sees it as any other, but it was cut short, so a failure or a
    --- stop `act` returns for it is ignored.
    partial?: boolean
  end

  --- What [`Sse.Hub.subscribe`] takes.
  record SubscribeOptions
    --- The id of the last event the client saw: untrusted text, compared
    --- to ids by equality alone.
    after?: string
  end

  --- Writes `ev` in the wire format.
  format_event: function(ev: Event): string

  --- A hub with no subscribers and no events kept. Raises for an option
  --- out of range.
  new_hub: function(opts?: HubOptions): Hub

  --- The `Last-Event-ID` the client sent.
  last_event_id: function(req: Types.Request): string?

  --- A source over a queue of events.
  from_queue: function(queue: Channel.Queue<Event>): EventSource

  --- A streaming SSE response for `req`, fed by `source`.
  EventStream: function(req: Types.Request, source: EventSource, opts?: EventStreamOptions): Types.Response
end

local DEFAULT_HEARTBEAT_NS <const> = Clock.seconds(15)
local DEFAULT_RETRY_MS <const> = 3000
local DEFAULT_REPLAY <const> = 256
local DEFAULT_QUEUE <const> = 256
local DEFAULT_EVENT_BYTES <const> = 65536
local LAST_EVENT_ID_BYTES <const> = 1024

local HEARTBEAT <const> = ": ping\n\n"

local DEFAULT_READ_BYTES <const> = 4 * 1024 * 1024

--- The lines of `text`, any of LF, CR and CRLF ending one; a final line
--- ending gives a last empty line.
local function lines_of(text: string): {string}
  local unified = text:gsub("\r\n", "\n")
  unified = unified:gsub("\r", "\n")
  local lines: mut {string} = {}
  for line in (unified .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  return lines
end

--- Raises unless `value` is a string without the bytes in `forbidden`
--- (a pattern class).
local function field_text(name: string, value: any, forbidden: string): string
  if not value is string then error("sse: " .. name .. " must be a string", 3) end
  if value:find(forbidden) then
    error("sse: " .. name .. " must not hold a line ending" .. (if forbidden:find("%z", 1, true) then " or NUL" else "" end), 3)
  end
  return value
end

--- Writes `ev` in the wire format: lines `field: value`, ended by a
--- blank line. Whatever `ev` holds, the result is one event at most: a
--- line ending in `data` or `comment` starts another line of the same
--- field, and an `id`, `event` or `retry` that could start a field of
--- its own raises. An event with no field gives "". The text is not
--- checked to be UTF-8; a client reads bad bytes as U+FFFD.
local function format_event(ev: Sse.Event): string
  if type(ev) ~= "table" then error("sse: an event must be a table", 2) end
  local out: mut {string} = {}
  local comment = ev.comment
  if comment ~= nil then
    if type(comment) ~= "string" then error("sse: comment must be a string", 2) end
    for _, line in ipairs(lines_of(comment)) do
      out[#out + 1] = ": " .. line .. "\n"
    end
  end
  local event = ev.event
  if event ~= nil and event ~= "" then
    out[#out + 1] = "event: " .. field_text("event", event, "[\r\n%z]") .. "\n"
  end
  local id = ev.id
  if id ~= nil then
    out[#out + 1] = "id: " .. field_text("id", id, "[\r\n%z]") .. "\n"
  end
  local retry = ev.retry
  if retry ~= nil and retry ~= 0 then
    if retry < 0 then
      error("sse: retry must be a positive integer of milliseconds", 2)
    end
    out[#out + 1] = ("retry: %d\n"):format(retry)
  end
  local data = ev.data
  if data ~= nil then
    if type(data) ~= "string" then error("sse: data must be a string", 2) end
    for _, line in ipairs(lines_of(data)) do
      out[#out + 1] = "data: " .. line .. "\n"
    end
  end
  if #out == 0 then return "" end
  out[#out + 1] = "\n"
  return table.concat(out)
end

--- An event named `name` whose data is the markup `body`; typed
--- [`Html.SafeHtml`] so a handler cannot send an unescaped string as
--- markup by accident.
function Sse.html(name: string, body: Html.SafeHtml): Sse.Event
  return { event = name, data = Html.raw(body) }
end

--- An event named `name` whose data is `value` as JSON; a value that
--- cannot be encoded raises.
function Sse.json(name: string, value: any): Sse.Event
  local text, why = Json.encode_any(value)
  if text == nil then error("sse: json: " .. tostring(why), 2) end
  return { event = name, data = text }
end

--- An event named `name` whose data is `text`.
function Sse.text(name: string, text: string): Sse.Event
  return { event = name, data = text }
end

--- The `Last-Event-ID` the client sent, which a reconnecting browser
--- sets; nil when absent, empty or over 1024 bytes.
local function last_event_id(req: Types.Request): string?
  local id = req.headers["last-event-id"]
  if id == nil or id == "" or #id > LAST_EVENT_ID_BYTES then return nil end
  return id
end

local record QueueSource is Sse.EventSource
  queue: Channel.Queue<Sse.Event>
  next: function(QueueSource, timeout_ns?: integer): (Sse.Event | false) | (nil, Failure)
  close: function(QueueSource)
end

function QueueSource.next(self: QueueSource, timeout_ns?: integer): (Sse.Event | false) | (nil, Failure)
  return self.queue:receive(timeout_ns)
end

function QueueSource.close(self: QueueSource)
  self.queue:close()
end

--- A source over a queue of events, ended when the queue is closed and
--- drained; its `close` closes the queue. For a stream fed by tasks of
--- the program rather than by a hub.
local function from_queue(queue: Channel.Queue<Sse.Event>): Sse.EventSource
  local source: QueueSource = { queue = queue, next = QueueSource.next, close = QueueSource.close }
  return source
end

-- The stream.

--- The Reader that is a stream's body.
local record Body is Stream.Reader
  app: Types.App
  source: Sse.EventSource
  heartbeat_ns: integer
  mut deadline?: integer
  on_close?: function(why: string)
  mut pending: string
  mut started: boolean
  mut held: boolean
  mut done: boolean
  mut waiting: boolean
  mut guard?: Defer
  mut prologue: string
  read: function(Body, max_bytes?: integer): (string | false) | (nil, Failure)
  close: function(Body): (true) | (nil, Failure)
end

--- Ends the stream once: frees its slot (if it took one), closes the
--- source, tells the caller. Never raises (it may run in a `<close>` handler of a
--- killed task or inside the app's stop), and waits only where `on_close` does.
local function finish(self: Body, why: string)
  if self.done then return end
  self.done = true
  self.pending = ""
  local app = self.app
  if self.held then
    self.held = false
    app.streams[self] = nil
    app.stream_count = app.stream_count - 1
  end
  local source = self.source
  local on_close = self.on_close
  local ran, raised = pcall(function() source:close() end)
  if not ran then assert(app.spec.sink):line("sse: closing a source: " .. tostring(raised)) end
  if on_close ~= nil then
    ran, raised = pcall(function() on_close(why) end)
    if not ran then assert(app.spec.sink):line("sse: on_close: " .. tostring(raised)) end
  end
end

function Body.read(self: Body, max_bytes?: integer): (string | false) | (nil, Failure)
  if max_bytes ~= nil and (math.type(max_bytes) ~= "integer" or max_bytes < 1) then
    error("sse: read takes a positive integer of bytes", 2)
  end
  if self.done then return false end
  if not self.started then
    self.started = true
    -- The slot is taken here, as the reply begins, not when the response is
    -- made: a response a handler or middleware drops is never read. The
    -- limit was checked at the response, so streams made but not yet read
    -- can overshoot it by the few the server has yet to start.
    if self.app:stopping() then
      finish(self, "end")
      return false
    end
    self.held = true
    self.app.stream_count = self.app.stream_count + 1
    local source = self.source
    self.app.streams[self] = function() source:close() end
    self.pending = self.prologue
    self.prologue = ""
  end
  local beat_at = if self.heartbeat_ns > 0 then Clock.monotonic_ns() + self.heartbeat_ns else nil end
  while self.pending == "" do
    local timeout: integer? = nil
    if beat_at ~= nil then
      timeout = math.max(beat_at - Clock.monotonic_ns(), 0)
    end
    local self_deadline = self.deadline
    if self_deadline ~= nil then
      local left = self_deadline - Clock.monotonic_ns()
      if left <= 0 then
        finish(self, "end")
        return false
      end
      if timeout == nil or left < timeout then timeout = left end
    end
    local ev: Sse.Event | false = false
    local trouble: Failure? = nil
    do
      -- The guard covers only a wait in `source:next`: a task killed there
      -- would otherwise leave the stream open, as the server closes a body
      -- only once it has sent or abandoned the reply. A wait that returns
      -- clears `waiting` first, so the guard then does nothing.
      self.waiting = true
      local _guard <close> = assert(self.guard)
      local got, why = self.source:next(timeout)
      if got == nil then trouble = why else ev = got end
      self.waiting = false
    end
    if self.done then return false end
    if trouble ~= nil then
      if trouble.kind ~= "timeout" then
        finish(self, "failed: " .. tostring(trouble))
        return false
      end
      local deadline = self.deadline
      local now = Clock.monotonic_ns()
      if beat_at ~= nil and now >= beat_at and (deadline == nil or now < deadline) then
        self.pending = HEARTBEAT
      end
    elseif ev == false then
      finish(self, "end")
      return false
    else
      local ok, text = pcall(format_event, ev)
      if not ok then
        finish(self, "failed: " .. tostring(text))
        return false
      end
      self.pending = text
    end
  end
  local take = max_bytes or #self.pending
  local chunk = self.pending:sub(1, take)
  self.pending = self.pending:sub(take + 1)
  return chunk
end

function Body.close(self: Body): (true) | (nil, Failure)
  finish(self, "client")
  return true
end

--- Why `value` is under `least`; nil when it is not, or nil.
local function not_counted(what: string, value: integer?, least: integer): string?
  if value ~= nil and value < least then
    return ("sse: %s must be an integer of at least %d"):format(what, least)
  end
  return nil
end

--- Raises unless `value` is nil or at least `least`.
local function counted(what: string, value: integer?, least: integer)
  local why = not_counted(what, value, least)
  if why ~= nil then error(why, 3) end
end

local function refused(source: Sse.EventSource, why: string): Types.Response
  source:close()
  return Response.text(why, { status = 503, headers = { ["Retry-After"] = "5" } })
end

--- A streaming SSE response for `req`, fed by `source`, which it takes
--- over (it closes it when the stream ends, whatever the way). Status
--- 200 with `Content-Type: text/event-stream`, `Cache-Control: no-cache,
--- no-transform` and `X-Accel-Buffering: no`; chunked, since a stream has
--- no length. The first chunk holds `retry:` and the `initial` events at
--- once, so the proxy sees the reply begin.
---
--- Returns a 503 with `Retry-After: 5` instead, closing `source`, when the
--- app already has `max_streams` open (half the server's connections by
--- default) or is stopping. The stream ends cleanly when the app begins
--- to stop; a task killed at the grace has it released by a `<close>`
--- guard. Compression middleware must leave `text/event-stream` alone.
---
--- The stream takes its slot when the server starts to read it. A response
--- a handler or middleware drops instead is closed, with its source, once
--- the request is done. A raise for a bad option closes `source` too.
--
-- TODO: cap the streams per client (assets.md 5.9) once Web.Request carries
-- a trusted client key; until then one client may hold every slot.
local function event_stream(req: Types.Request, source: Sse.EventSource,
                            opts?: Sse.EventStreamOptions): Types.Response
  local function bad(why: string?)
    if why ~= nil then
      source:close()
      error(why, 3)
    end
  end
  local given: Sse.EventStreamOptions = opts or {}
  bad(not_counted("heartbeat_ns", given.heartbeat_ns, 0))
  bad(not_counted("retry_ms", given.retry_ms, 0))
  bad(not_counted("max_age_ns", given.max_age_ns, 1))
  local app = req.app
  if app:stopping() then return refused(source, "the server is stopping") end
  if app.stream_count >= app.stream_limit then return refused(source, "too many open streams") end
  local retry_ms = given.retry_ms or DEFAULT_RETRY_MS
  local first: mut {string} = {}
  if retry_ms > 0 then first[1] = ("retry: %d\n\n"):format(retry_ms) end
  local initial: {Sse.Event} = given.initial or {}
  for _, ev in ipairs(initial) do
    local ok, text = pcall(format_event, ev)
    if not ok then bad(tostring(text)) end
    first[#first + 1] = text -- checked: any_use
  end
  local prologue = table.concat(first)
  if prologue == "" then prologue = ":\n\n" end
  local body: Body = {
    app = app, source = source, heartbeat_ns = given.heartbeat_ns or DEFAULT_HEARTBEAT_NS,
    on_close = given.on_close, pending = "", started = false, held = false, done = false, waiting = false,
    prologue = prologue, read = Body.read, close = Body.close,
  }
  local max_age_ns = given.max_age_ns
  if max_age_ns ~= nil then body.deadline = Clock.monotonic_ns() + max_age_ns end
  body.guard = Defer.new(function()
    if body.waiting then
      body.waiting = false
      finish(body, "client")
    end
  end)
  req.bodies[#req.bodies + 1] = body
  local headers: mut {string: string | {string}} = {
    ["Cache-Control"] = "no-cache, no-transform", ["X-Accel-Buffering"] = "no",
  }
  for name, value in pairs(given.headers or {}) do
    headers[name] = value
  end
  local res = Response.stream(body, "text/event-stream", { headers = headers })
  -- The server closes the stream as soon as its client goes.
  res.until_gone = true
  return res
end

-- The hub.

--- One published event, kept for replay.
local record Entry
  seq: integer
  event: Sse.Event
end

local record Sub is Sse.Subscription
  queue: Channel.Queue<Sse.Event>
  mut detach: function()
  next: function(Sub, timeout_ns?: integer): (Sse.Event | false) | (nil, Failure)
  close: function(Sub)
  closed: function(Sub): boolean
  dropped: function(Sub): integer
end

function Sub.next(self: Sub, timeout_ns?: integer): (Sse.Event | false) | (nil, Failure)
  return self.queue:receive(timeout_ns)
end

function Sub.close(self: Sub)
  self.queue:close()
  self.detach()
end

function Sub.closed(self: Sub): boolean return self.queue:closed() end
function Sub.dropped(self: Sub): integer return self.queue:dropped() end

--- A topic's subscriptions and replay ring (`first` to `last`, oldest first).
local record Topic
  subs: mut {Sub: boolean}
  ring: mut {integer: Entry}
  mut first: integer
  mut last: integer
  mut evicted: integer
end

local record State is Sse.Hub
  replay: integer
  queue_size: integer
  overflow: Channel.Overflow
  max_per_topic?: integer
  max_total?: integer
  max_event_bytes: integer
  topics: mut {string: Topic}
  mut total: integer
  mut seq: integer
  mut shut: boolean
  publish: function(State, topic: string, ev: Sse.Event): integer
  subscribe: function(State, topics: {string}, opts?: Sse.SubscribeOptions): (Sse.Subscription) | (nil, Failure)
  subscribers: function(State, topic?: string): integer
  close: function(State)
  attach: function(State, app: Types.App)
end

local function topic_of(self: State, name: string): Topic
  local topic = self.topics[name]
  if topic == nil then
    -- TODO: drop the ring of a topic nothing has published to for a while;
    -- a hub keyed by user or order keeps one ring per name it has seen.
    topic = { subs = {}, ring = {}, first = 1, last = 0, evicted = 0 }
    self.topics[name] = topic
  end
  return topic
end

--- The event the ring of `topic` holds at `at`, which lies from `first` to
--- `last`, where it holds one for each.
local function entry_at(topic: Topic, at: integer): Entry
  local entry = topic.ring[at]
  assert(entry, "sse: a topic's ring holds an event at each position from first to last")
  return entry
end

--- Forgets the topic `name` when it has no subscriber and holds no event,
--- so a name only ever subscribed to (or published to with no ring) costs
--- nothing once it is left.
local function release(self: State, name: string)
  local topic = self.topics[name]
  if topic ~= nil and next(topic.subs) == nil and topic.last < topic.first then
    self.topics[name] = nil
  end
end

function State.publish(self: State, name: string, ev: Sse.Event): integer
  if not name is string then error("sse: publish takes a topic name", 2) end
  format_event(ev)
  local ev_data = ev.data
  if ev_data ~= nil and #ev_data > self.max_event_bytes then
    error(("sse: the event's data (%d) is over the hub's max_event_bytes (%d)"):
        format(#ev_data, self.max_event_bytes), 2)
  end
  if self.shut then return 0 end
  self.seq = self.seq + 1
  local ev_id = ev.id
  -- Ids are a count that restarts at 1 with the process, so a Last-Event-ID
  -- from before a restart can match an unrelated event. That stays: the
  -- rings are lost with the process anyway, and an app whose clients must
  -- resume across restarts publishes ids of its own.
  local kept: Sse.Event = { id = if ev_id ~= nil and ev_id ~= "" then ev_id else tostring(self.seq) end, event = ev.event, data = ev.data,
    retry = ev.retry, comment = ev.comment }
  local topic = topic_of(self, name)
  if self.replay > 0 then
    topic.last = topic.last + 1
    topic.ring[topic.last] = { seq = self.seq, event = kept }
    while topic.last - topic.first + 1 > self.replay do
      topic.evicted = entry_at(topic, topic.first).seq
      topic.ring[topic.first] = nil
      topic.first = topic.first + 1
    end
  end
  local reached = 0
  local cut: mut {Sub} = {}
  for sub in pairs(topic.subs) do
    local sent, _ = sub.queue:try_send(kept)
    if sent == true then
      reached = reached + 1
    else
      cut[#cut + 1] = sub
    end
  end
  for _, sub in ipairs(cut) do
    sub.detach()
  end
  release(self, name)
  return reached
end

--- The events of the rings of `names` after the one with id `after`:
--- nil where no ring holds it.
local function replayed(self: State, names: {string}, after: string): mut {Sse.Event}?
  local found: integer? = nil
  for _, name in ipairs(names) do
    local topic = self.topics[name]
    if topic ~= nil then
      for at = topic.last, topic.first, -1 do
        local entry = entry_at(topic, at)
        if entry.event.id == after then
          if found == nil or entry.seq > found then found = entry.seq end
          break
        end
      end
    end
  end
  if found == nil then return nil end
  -- A topic that has dropped an event newer than `found` cannot replay
  -- what the client missed in it.
  for _, name in ipairs(names) do
    local topic = self.topics[name]
    if topic ~= nil and topic.evicted > found then return nil end
  end
  local later: mut {Entry} = {}
  for _, name in ipairs(names) do
    local topic = self.topics[name]
    if topic ~= nil then
      for at = topic.first, topic.last do
        local entry = entry_at(topic, at)
        if entry.seq > found then later[#later + 1] = entry end
      end
    end
  end
  table.sort(later, function(a: Entry, b: Entry): boolean return a.seq < b.seq end)
  local events: mut {Sse.Event} = {}
  for i, entry in ipairs(later) do
    events[i] = entry.event
  end
  return events
end

--- The id of the newest event the rings of `names` hold.
local function head_id(self: State, names: {string}): string?
  local best: Entry? = nil
  for _, name in ipairs(names) do
    local topic = self.topics[name]
    if topic ~= nil and topic.last >= topic.first then
      local entry = entry_at(topic, topic.last)
      if best == nil or entry.seq > best.seq then best = entry end
    end
  end
  return if best ~= nil then best.event.id else nil end
end

function State.subscribe(self: State, topics: {string}, opts?: Sse.SubscribeOptions): (Sse.Subscription) | (nil, Failure)
  if not topics is {string} or #topics == 0 then -- checked: is_on_record
    error("sse: subscribe takes a list of topic names", 2)
  end
  local names: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, name in ipairs(topics) do
    if not name is string then error("sse: subscribe takes a list of topic names", 2) end
    if seen[name] ~= true then
      seen[name] = true
      names[#names + 1] = name
    end
  end
  local after: string? = nil
  if opts ~= nil then
    if type(opts) ~= "table" then error("sse: subscribe takes a table of options", 2) end
    if type(opts.after) == "string" and opts.after ~= "" then after = opts.after end
  end
  if self.shut then return nil, Failure.new("closed") end
  if self.max_total ~= nil and self.total >= self.max_total then return nil, Failure.new("full") end
  if self.max_per_topic ~= nil then
    for _, name in ipairs(names) do
      if self:subscribers(name) >= self.max_per_topic then return nil, Failure.new("full") end
    end
  end
  local replay: mut {Sse.Event} = {}
  local gap = false
  if after ~= nil then
    local later = replayed(self, names, after)
    if later == nil then
      gap = true
      replay[1] = { event = "reset", data = "", id = head_id(self, names) }
    else
      replay = later
    end
  end
  local queue: Channel.Queue<Sse.Event> = Channel.new({
    capacity = self.queue_size + #replay, overflow = self.overflow })
  for _, ev in ipairs(replay) do
    assert(queue:try_send(ev))
  end
  -- `detach` closes over `sub`, which does not exist until its literal is built: the no-op is
  -- replaced before `sub` is handed out.
  local sub: Sub = { queue = queue, gap = gap, next = Sub.next, close = Sub.close,
    closed = Sub.closed, dropped = Sub.dropped, detach = function() end }
  local attached: boolean = true
  sub.detach = function()
    if attached ~= true then return end
    attached = false
    queue:close()
    self.total = self.total - 1
    for _, name in ipairs(names) do
      local topic = self.topics[name]
      if topic ~= nil then topic.subs[sub] = nil end
      release(self, name)
    end
  end
  self.total = self.total + 1
  for _, name in ipairs(names) do
    topic_of(self, name).subs[sub] = true
  end
  return sub
end

function State.subscribers(self: State, topic?: string): integer
  if topic == nil then return self.total end
  local found = self.topics[topic]
  if found == nil then return 0 end
  local n = 0
  for _ in pairs(found.subs) do
    n = n + 1
  end
  return n
end

function State.close(self: State)
  self.shut = true
  local all: mut {Sub} = {}
  local seen: mut {Sub: boolean} = {}
  for _, topic in pairs(self.topics) do
    for sub in pairs(topic.subs) do
      if seen[sub] ~= true then
        seen[sub] = true
        all[#all + 1] = sub
      end
    end
  end
  for _, sub in ipairs(all) do
    sub:close()
  end
end

function State.attach(self: State, app: Types.App)
  app:on_stop(function() self:close() end)
end

--- A hub with no subscribers and no events kept. Raises for an option out
--- of range.
local function new_hub(opts?: Sse.HubOptions): Sse.Hub
  local given: Sse.HubOptions = opts or {}
  counted("replay", given.replay, 0)
  counted("queue", given.queue, 1)
  counted("max_per_topic", given.max_per_topic, 1)
  counted("max_total", given.max_total, 1)
  counted("max_event_bytes", given.max_event_bytes, 1)
  local overflow = given.overflow or "close"
  if overflow ~= "close" and overflow ~= "drop_oldest" and overflow ~= "drop_newest" then
    error("sse: overflow must be \"close\", \"drop_oldest\" or \"drop_newest\"", 2)
  end
  local hub: State = {
    replay = given.replay or DEFAULT_REPLAY, queue_size = given.queue or DEFAULT_QUEUE,
    overflow = overflow, max_per_topic = given.max_per_topic, max_total = given.max_total,
    max_event_bytes = given.max_event_bytes or DEFAULT_EVENT_BYTES,
    topics = {}, total = 0, seq = 0, shut = false,
    publish = State.publish, subscribe = State.subscribe, subscribers = State.subscribers,
    close = State.close, attach = State.attach,
  }
  return hub
end

Sse.format_event = format_event
Sse.last_event_id = last_event_id
-- Reading a stream.

--- The byte order mark a stream may start with (U+FEFF in UTF-8).
local BOM <const> = "\239\187\191"

--- The data of each whole event in `text_in`, a stream's text from an
--- event's start.
local function events_of(text_in: string): {string}
  local out: mut {string} = {}
  local data: mut {string} = {}
  local function flush()
    if #data > 0 then
      local joined = table.concat(data, "\n")
      out[#out + 1] = joined
      data = {}
    end
  end
  -- A line ends at CRLF, LF or CR; an event, at a blank line, and one
  -- the stream ends inside is dropped, as the event stream format has it.
  local text = text_in:gsub("\r\n", "\n"):gsub("\r", "\n")
  for line in text:gmatch("([^\n]*)\n") do
    if line == "" then
      flush()
    else
      local field, value = line:match("^([^:]*):? ?(.*)$")
      if field == "data" and value ~= nil then data[#data + 1] = value end
    end
  end
  return out
end

--- The data of each whole event in `body`, a whole stream: an event's
--- `data:` lines joined by newlines. Comments and the other fields are
--- skipped, and so is an event with no `data:` line, or one the stream
--- ends inside.
function Sse.events(body: string): {string}
  -- A byte order mark that starts the stream is not its text.
  return events_of(if body:sub(1, #BOM) == BOM then body:sub(#BOM + 1) else body end)
end

--- A splitter, and what it holds of an event not yet whole.
local record Split
  feed: function(chunk: string): {string}?
  finish: function(): {string}
  held: function(): string
end

--- A splitter for at most `most` bytes an event.
local function splitting(most: integer): Split
  -- The chunks since the last whole event, their line ends made LF, and their size.
  local parts: mut {string} = {}
  local size = 0
  -- The last byte held, so a blank line split between two chunks is found.
  local last_byte = ""
  -- A CR that ended the last chunk, which may be the first half of a CRLF.
  local cr = false
  -- The bytes the stream starts with, held until they can be told from a byte order mark; nil once they are.
  local head: string? = ""
  local function feed(given: string): {string}?
    local chunk = given
    local h = head
    if h ~= nil then
      local start = h .. given
      if #start < #BOM and BOM:sub(1, #start) == start then
        head = start
        return {}
      end
      head = nil
      chunk = if start:sub(1, #BOM) == BOM then start:sub(#BOM + 1) else start end
    end
    local c = if cr then "\r" .. chunk else chunk end
    cr = c:sub(-1) == "\r"
    if cr then c = c:sub(1, -2) end
    c = c:gsub("\r\n", "\n"):gsub("\r", "\n")
    if c == "" then return {} end
    if (last_byte .. c):find("\n\n", 1, true) == nil then
      parts[#parts + 1] = c
      size = size + #c
      last_byte = c:sub(-1)
      if size > most then return nil end
      return {}
    end
    parts[#parts + 1] = c
    local text = table.concat(parts)
    local last = 0
    local at = 1
    while true do
      local found = text:find("\n\n", at, true)
      if found == nil then break end
      last = found + 1
      at = found + 1
    end
    local rest = text:sub(last + 1)
    parts = { rest }
    size = #rest
    last_byte = if rest ~= "" then rest:sub(-1) else "\n" end
    if size > most then return nil end
    return events_of(text:sub(1, last))
  end
  local function ended(): {string}
    if not cr then return {} end
    cr = false
    -- The held CR ends a line. The stream is over, so nothing is held to refuse.
    return feed("\n") or {}
  end
  local function held(): string
    return table.concat(parts)
  end
  return { feed = feed, finish = ended, held = held }
end

--- A reader of an event stream as it comes: each event's data once the
--- event is whole. Each chunk is looked at once, and what is held joined
--- only when an event ends, so a stream sent a byte at a time costs no
--- more than one sent whole. However the stream is cut into chunks, the
--- events are those [`Sse.events`] reads of it whole. Where more than
--- `max_bytes` (4 MiB when nil) of an event not yet whole is held,
--- `feed` returns nil. Raises for a `max_bytes` below 1.
function Sse.splitter(max_bytes?: integer): Sse.Splitter
  local most = max_bytes or DEFAULT_READ_BYTES
  if most < 1 then error("sse: splitter's max_bytes must be positive", 2) end
  local split = splitting(most)
  return { feed = split.feed, finish = split.finish }
end

--- Reads the event stream `read` gives, a chunk at a time (`false` at
--- its end, nil and a failure where it failed, as a [`Stream.Reader`]'s
--- `read` does), and hands each event's data to `act` as the event
--- ends. `act` returns true to read on, false to stop the read there
--- (the stream said all it will), or nil and a failure to stop it as
--- failed. More than `opts.max_bytes` held of an event fails the read. True,
--- or nil and the failure of the stream, of `act` or of the limit.
function Sse.read(read: function(): (string | false) | (nil, Failure),
                  act: function(data: string): (boolean) | (nil, Failure),
                  opts?: Sse.ReadOptions): (true) | (nil, Failure)
  local o = opts or {}
  local most = o.max_bytes or DEFAULT_READ_BYTES
  if most < 1 then error("sse: read's max_bytes must be positive", 2) end
  local split = splitting(most)
  local function each(datas: {string}): (boolean) | (nil, Failure)
    for _, data in ipairs(datas) do
      local more, why = act(data)
      if more == nil then return nil, why end
      if not more then return false end
    end
    return true
  end
  while true do
    local chunk, why = read()
    if chunk == nil then return nil, why end
    if chunk == false then break end
    local datas = split.feed(chunk)
    if datas == nil then
      return nil, Failure.new("sse: an event is longer than max_bytes, " .. tostring(most))
    end
    local more, bad = each(datas)
    if more == nil then return nil, bad end
    if not more then return true end
  end
  local more, bad = each(split.finish())
  if more == nil then return nil, bad end
  if more and o.partial == true then
    local rest = split.held()
    if rest:match("^%s*$") == nil then
      -- Cut short, it says nothing more than that the stream was.
      local _, _ = each(events_of(rest .. "\n\n"))
    end
  end
  return true
end

Sse.from_queue = from_queue
Sse.EventStream = event_stream
Sse.new_hub = new_hub

return Sse
