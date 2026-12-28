--- Server-sent events for [`cosmic.web`]. [`Sse.EventStream`] responds to a request with a stream of events.
--- [`Sse.Hub`] fans events out to many client streams, with a replay ring for a browser that reconnects.
--- [`cosmic.http.sse`] writes one event in the wire format and reads a stream.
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
--- A stream is a chunked `text/event-stream` reply whose body is read as it is sent. The hub never makes a publisher
--- wait. A subscriber that cannot keep up is settled by its overflow policy, and a slow client costs only its own
--- queue. Everything runs in the tasks of one [`Poll.run`], so nothing here is locked.
--- @public

local Channel = require("cosmic.channel")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Html = require("cosmic.html")
local HttpSse = require("cosmic.http.sse")
local Json = require("cosmic.json")
local Response = require("cosmic.web.response")
local Stream = require("cosmic.stream")
local Types = require("cosmic.web.types")
local Failure = require("cosmic.failure")
local Share = require("internal.cosmic.web_share")

local record Sse
  --- One event ([`HttpSse.Event`]). A field with a line ending where the wire format cannot carry it raises in
  --- [`HttpSse.format`].
  type Event = HttpSse.Event

  --- Where a stream gets its events from.
  interface EventSource
    --- Returns the next event, waiting at most `timeout_ns` (no limit when nil). Returns `false` at the end of the
    --- stream. Returns nil and a [`Failure`] of kind "timeout" when no event arrives in time. Returns nil and another
    --- Failure when it fails, which also ends the stream. The stream asks with a timeout of at most its next
    --- heartbeat or its end (`max_age_ns`), and no timeout when it has neither. The server closes the stream of a
    --- client that leaves ([`cosmic.http.server.Reply`]'s `until_gone`), which closes the source and wakes the wait.
    --- A source whose `close` does not wake its `next` holds such a stream open until the server kills its task.
    next: function(EventSource, timeout_ns?: integer): (Event | false) | (nil, Failure)
    --- Ends the source. A waiting `next` wakes and returns the end. Safe to call twice, and never waits (the stream
    --- calls it from the app's stop and from a killed task's `<close>`).
    close: function(EventSource)
  end

  --- What [`Sse.EventStream`] takes.
  record EventStreamOptions
    --- Nanoseconds between heartbeat comments when no event is sent (15 seconds when nil, 0 sends none), so a proxy
    --- in between keeps the connection open. A client that leaves is detected at once without heartbeats.
    heartbeat_ns?: integer
    --- The `retry:` sent first, in milliseconds (3000 when nil; 0 sends
    --- none).
    retry_ms?: integer
    --- Events sent before the first of the source.
    initial?: {Event}
    --- Headers added to the response, replacing one of the same name; a
    --- list writes one line per element.
    headers?: {string: string | {string}}
    --- The longest the stream lives, in nanoseconds (no limit when nil). The stream ends cleanly at that point, and
    --- the browser reconnects with its `Last-Event-ID`. Use this to rotate streams on a deploy and check a session
    --- again.
    max_age_ns?: integer
    --- Called once when the stream ends, for a log line or a counter. `why` is one of:
    ---
    --- - "end": the source or `max_age_ns` ended the stream, or the app is stopping.
    --- - "client": the client left, or the server closed the stream unfinished because the task was killed. A client
    ---   leaving is seen at once (within about 250 ms on macOS), and a half-close of its sending side counts as
    ---   leaving.
    --- - "failed: <why>": the source failed.
    on_close?: function(why: string)
  end

  --- A hub's subscription to some topics: an [`Sse.EventSource`] holding
  --- the events published since it began, in order.
  interface Subscription is EventSource
    --- True when `after` was not in the replay ring (older than the ring holds, or from before a restart). The
    --- subscription's first event is then a synthetic `reset`, signaling the page to fetch its state anew.
    gap: boolean
    --- Whether the subscription is over: closed, or cut off by its
    --- overflow policy. Its queued events are still delivered.
    closed: function(Subscription): boolean
    --- How many events its overflow policy discarded.
    dropped: function(Subscription): integer
  end

  --- Fan-out of events to the subscriptions of topics.
  interface Hub is Types.Closable
    --- Delivers `ev` to every subscription of `topic`, keeping it in the topic's replay ring, and returns how many
    --- subscriptions it reached. Never waits. An event with no id or an empty id gets the hub's next id (a count, as
    --- text). An empty id would reset the client's id, so the event could not be resumed after. Raises for an event
    --- [`HttpSse.format`] refuses or one whose data is over `max_event_bytes`, as both are program faults.
    publish: function(Hub, topic: string, ev: Event): integer
    --- Returns a subscription to `topics`. When `opts.after` (the request's [`Sse.last_event_id`]) is still in one of
    --- the topics' replay rings, the subscription starts after that event. Otherwise, `gap` is set and the
    --- subscription starts with a `reset` event. Without `after`, it starts with the next publish. Returns nil and a
    --- [`Failure`] when over a limit (message "full") or when the hub is closed ("closed").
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
    --- Policy when a queue is full: "close" (the default), "drop_oldest" (for a view that wants only the latest), or
    --- "drop_newest". With "close", the subscription is cut off once it delivers what it holds, and the browser
    --- reconnects and replays. "block" is not offered because it would make a publisher wait.
    overflow?: Channel.Overflow
    --- Subscriptions per topic (no limit when nil).
    max_per_topic?: integer
    --- Subscriptions in all (no limit when nil).
    max_total?: integer
    --- The most bytes of data one event may hold (65536 when nil).
    max_event_bytes?: integer
    --- How long, in nanoseconds, a topic's replay ring is kept with no subscribers and no publishes (an hour when
    --- nil). This is counted from the last publish or the leaving of the last subscriber, whichever is later. Without
    --- this limit, a hub keyed by user or order would keep a ring for each name it has seen. A client whose `after`
    --- is older than the newest event of a dropped ring gets a gap, whatever its topics. The hub does not know which
    --- topics that ring was for.
    idle_ns?: integer
    --- The monotonic clock in nanoseconds, for a test.
    now?: function(): integer
  end

  --- What [`Sse.Hub.subscribe`] takes.
  record SubscribeOptions
    --- The id of the last event the client saw: untrusted text, compared
    --- to ids by equality alone.
    after?: string
  end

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
local DEFAULT_IDLE_NS <const> = Clock.seconds(3600)
local LAST_EVENT_ID_BYTES <const> = 1024

local HEARTBEAT <const> = HttpSse.format({ comment = "ping" })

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
  --- The client's key in the app's `client_streams`, whose count holds
  --- this stream from its response to its end; nil where the request's
  --- client is not counted.
  client?: string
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
  Share.leave(app, self.client)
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
    -- can overshoot it by the few the server has yet to start. A client's
    -- share is taken at the response instead, so that no burst of its own
    -- overshoots it.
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
  local beat_at = Clock.deadline(if self.heartbeat_ns > 0 then self.heartbeat_ns else nil end)
  while self.pending == "" do
    local timeout = Clock.left(beat_at)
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
      -- The guard covers only a wait in `source:next`. A task killed there would otherwise leave the stream open,
      -- because the server closes a body only once it has sent or abandoned the reply. A wait that returns clears
      -- `waiting` first, so the guard then does nothing.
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
      local ok, text = pcall(HttpSse.format, ev)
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

--- Returns an error message if `value` is under `least`, or nil when `value` is nil or at least `least`.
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

--- Returns a streaming SSE response for `req`, fed by `source`. The stream takes ownership of `source` and closes it
--- when the stream ends, however it ends. The response is 200 with `Content-Type: text/event-stream`,
--- `Cache-Control: no-cache, no-transform`, and `X-Accel-Buffering: no`. It is chunked because a stream has no
--- length. The first chunk holds `retry:` and the `initial` events at once, so the proxy sees the reply begin.
---
--- Closes `source` and returns a 503 with `Retry-After: 5` instead when:
---
--- - the app already has `max_streams` open (half the server's connections by default),
--- - the request's client already has `max_streams_per_client` open, or
--- - the app is stopping.
---
--- The stream ends cleanly when the app begins to stop. If a task is killed at the grace, a `<close>` guard releases
--- the stream. Compression middleware must leave `text/event-stream` alone.
---
--- The stream takes its slot of `max_streams` when the server starts to read it, and its client's share when it is
--- made. A response a handler or middleware drops instead is closed, with its source, once the request is done. A
--- raise for a bad option closes `source` too.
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
  local client = Share.client_key(req)
  local full = Share.refusal(app, client, "streams")
  if full ~= nil then return refused(source, full) end
  local retry_ms = given.retry_ms or DEFAULT_RETRY_MS
  local first: mut {string} = {}
  if retry_ms > 0 then first[1] = HttpSse.format({ retry_ms = retry_ms }) end
  local initial: {Sse.Event} = given.initial or {}
  for _, ev in ipairs(initial) do
    local ok, text = pcall(HttpSse.format, ev)
    if ok then first[#first + 1] = text else bad(tostring(text)) end
  end
  local prologue = table.concat(first)
  if prologue == "" then prologue = ":\n\n" end
  local body: Body = {
    app = app, client = client, source = source, heartbeat_ns = given.heartbeat_ns or DEFAULT_HEARTBEAT_NS,
    on_close = given.on_close, pending = "", started = false, held = false, done = false, waiting = false,
    prologue = prologue, read = Body.read, close = Body.close,
  }
  local max_age_ns = given.max_age_ns
  body.deadline = Clock.deadline(max_age_ns)
  body.guard = Defer.new(function()
    if body.waiting then
      body.waiting = false
      finish(body, "client")
    end
  end)
  req.bodies[#req.bodies + 1] = body
  -- Released by `finish`, which the request's end runs for a body never read.
  Share.take(app, client)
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
  --- When the topic was last published to, or left by its last
  --- subscriber, by the hub's clock.
  mut touched: integer
end

local record State is Sse.Hub
  replay: integer
  queue_size: integer
  overflow: Channel.Overflow
  max_per_topic?: integer
  max_total?: integer
  max_event_bytes: integer
  idle_ns: integer
  now: function(): integer
  --- When [`sweep`] next looks for idle rings.
  mut sweep_at: integer
  --- The newest seq of an event in a ring [`sweep`] dropped, 0 for none.
  mut dropped: integer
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
    topic = { subs = {}, ring = {}, first = 1, last = 0, evicted = 0, touched = self.now() }
    self.topics[name] = topic
  end
  return topic
end

--- Returns the event in `topic`'s ring at `at` (from `first` to `last`, where every slot holds an event).
local function entry_at(topic: Topic, at: integer): Entry
  local entry = topic.ring[at]
  assert(entry, "sse: a topic's ring holds an event at each position from first to last")
  return entry
end

--- Forgets the topic `name` when it has no subscriber and holds no event. A topic only subscribed to (or published to
--- with no ring) then costs nothing.
local function release(self: State, name: string)
  local topic = self.topics[name]
  if topic ~= nil and next(topic.subs) == nil and topic.last < topic.first then
    self.topics[name] = nil
  end
end

--- Drops each topic and its ring after the hub's `idle_ns` with no subscriber and no publish. Records the newest
--- dropped event in `dropped`, which [`replayed`] checks on resume. Runs at most twice per `idle_ns`. A ring stays
--- from `idle_ns` to one and a half times `idle_ns`, and sweep work spreads over the time between.
local function sweep(self: State)
  local now = self.now()
  if now < self.sweep_at then return end
  local half = math.max(self.idle_ns // 2, 1)
  self.sweep_at = if now > math.maxinteger - half then math.maxinteger else now + half end
  for name, topic in pairs(self.topics) do
    if next(topic.subs) == nil and now - topic.touched >= self.idle_ns then
      local newest = topic.evicted
      if topic.last >= topic.first then
        newest = math.max(newest, entry_at(topic, topic.last).seq)
      end
      self.dropped = math.max(self.dropped, newest)
      self.topics[name] = nil
    end
  end
end

function State.publish(self: State, name: string, ev: Sse.Event): integer
  if not name is string then error("sse: publish takes a topic name", 2) end
  HttpSse.format(ev)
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
    retry_ms = ev.retry_ms, comment = ev.comment }
  local topic = topic_of(self, name)
  topic.touched = self.now()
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
  -- After the event is stored, so the topic it went to is not idle.
  sweep(self)
  return reached
end

--- Returns the events in the rings of `names` after the event with id `after`, or nil if no ring holds it.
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
  if found == nil or self.dropped > found then return nil end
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

--- Returns the id of the newest event in the rings of `names`.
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
  if type(topics) ~= "table" or #topics == 0 then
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
  sweep(self)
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
      if topic ~= nil then
        topic.subs[sub] = nil
        if next(topic.subs) == nil then topic.touched = self.now() end
      end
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

--- Returns a new hub with no subscribers and no stored events. Raises if an option is out of range.
local function new_hub(opts?: Sse.HubOptions): Sse.Hub
  local given: Sse.HubOptions = opts or {}
  counted("replay", given.replay, 0)
  counted("queue", given.queue, 1)
  counted("max_per_topic", given.max_per_topic, 1)
  counted("max_total", given.max_total, 1)
  counted("max_event_bytes", given.max_event_bytes, 1)
  counted("idle_ns", given.idle_ns, 1)
  if given.now ~= nil and type(given.now) ~= "function" then
    error("sse: now must be a function", 2)
  end
  local now = given.now or Clock.monotonic_ns
  local overflow = given.overflow or "close"
  if overflow ~= "close" and overflow ~= "drop_oldest" and overflow ~= "drop_newest" then
    error("sse: overflow must be \"close\", \"drop_oldest\" or \"drop_newest\"", 2)
  end
  local hub: State = {
    replay = given.replay or DEFAULT_REPLAY, queue_size = given.queue or DEFAULT_QUEUE,
    overflow = overflow, max_per_topic = given.max_per_topic, max_total = given.max_total,
    max_event_bytes = given.max_event_bytes or DEFAULT_EVENT_BYTES,
    idle_ns = given.idle_ns or DEFAULT_IDLE_NS, now = now, sweep_at = now(), dropped = 0,
    topics = {}, total = 0, seq = 0, shut = false,
    publish = State.publish, subscribe = State.subscribe, subscribers = State.subscribers,
    close = State.close, attach = State.attach,
  }
  return hub
end

Sse.last_event_id = last_event_id
Sse.from_queue = from_queue
Sse.EventStream = event_stream
Sse.new_hub = new_hub

return Sse
