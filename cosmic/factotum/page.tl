--- @public
--- The keys of a person in a web page. The page makes the requests of its programs itself, so it asks here for the key of
--- each one. `cosmic keys serve` runs this in a process of its own, beside the machine with the programs, because those could
--- otherwise read the memory that has the keys. The module `keys.mjs`, which `cosmic pack --page` writes, is its client.
---
--- The page speaks with it by messages, one JSON object on each line. A request ([`Page.Request`]) has an `id` and one action,
--- and an event ([`Page.Event`]) answers it with the same `id`:
---
---     {"id": "1", "sign": {"host": "api.example.com", "method": "GET", "headers": {"x-api-key": "key:api.example.com"}}}
---     {"id": "1", "headers": {"x-api-key": "sk-..."}}
---
---     {"id": "2", "delete": "api.example.com"}
---     {"id": "2", "done": true}
---     {"id": "", "hosts": [{"host": "github.com", "proto": "oauth"}]}
---
--- An event with `hosts` comes at the start, and after each change of the keys.
---
--- A machine whose programs a client shows has its keys itself ([`cosmic.machine`]). That client asks by the same requests, within its
--- own messages ([`Page.client`]).
---
--- In a page, the files of the keys ([`Factotum.Keys.at`]) are at the port [`Page.PORT`]. The page leads its programs there.

local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local type Factotum = require("cosmic.factotum.srv")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")

local record Page
  --- A request over https that the page makes.
  record Asked
    --- The host, with a port if that is not 443.
    host: string
    --- Its method, in upper case.
    method: string
    --- Its headers, by lowercased name. Those that can carry a key are enough.
    headers: {string: string}
  end

  --- A key that the person typed.
  record Added
    --- The host, with a port if that is not 443.
    host: string
    --- The key itself.
    key: string
  end

  --- A secret state of another part of the page, such as the node of its tailnet.
  record State
    --- Its name, which is none of a host.
    name: string
    --- The state; nil to delete it.
    value?: string
  end

  --- Another database file for all that is here.
  record Copied
    --- The path of the new file.
    path: string
    --- The 32 bytes that encrypt it, in base64; nil for none.
    key?: string
  end

  --- What the page asks. One of the fields beside `id` is set.
  record Request
    --- The page's name for the request.
    id: string
    --- Puts the keys into the headers of a request ([`Factotum.Keys.signed`]).
    sign?: Page.Asked
    --- Adds a key ([`Factotum.Keys.add`]).
    add?: Page.Added
    --- Deletes the key or the sign-in of this host ([`Factotum.Keys.delete`]).
    delete?: string
    --- Reads the state with this name ([`Factotum.Keys.state`]).
    state?: string
    --- Reads the auth key for the control server with this URL ([`Factotum.Keys.auth_key`]).
    auth_key?: string
    --- Keeps a state ([`Factotum.Keys.keep`]).
    keep?: Page.State
    --- Copies all to a new database ([`Factotum.Keys.copy`]).
    copy?: Page.Copied
    --- Ends the request with this `id`, whose program does not wait for the key any more.
    cancel?: string
  end

  --- An answer, or the list of the hosts.
  record Event
    --- That of the request; "" for `hosts`.
    id: string
    --- The headers to send, for `sign`.
    headers?: {string: string}
    --- The state or the auth key, for `state` and `auth_key`, if there is one.
    value?: string
    --- Whether the request is done, for the others.
    done?: boolean
    --- Why it is not done. This has no secret.
    error?: string
    --- The hosts that have a key or a sign-in.
    hosts?: {Factotum.Held}
  end

  --- What takes the requests.
  record Client
    --- Takes a request, which is a line of JSON, and returns at once.
    hear: function(line: string)
    --- Waits until what was asked is done, and `send` has the answers. A request that waits for a key ends with an error. Returns nil and a Failure if this is cancelled.
    finish: function(): (true) | (nil, Failure)
    --- Ends all requests.
    stop: function()
  end

  --- The port for the files of the keys, at the loopback that the page has for this program alone.
  PORT: integer
end

Page.PORT = 1

local REQUEST <const> = Shape.record_of("Page.Request")

--- Does what `request` asks with `keys`, if that only gets the answer that it is done.
local function does(keys: Factotum.Keys, request: Page.Request): (true) | (nil, Failure)
  local add, delete, keep, copy = request.add, request.delete, request.keep, request.copy
  if add ~= nil then return keys:add(add.host, add.key) end
  if delete ~= nil then
    local was, still = keys:delete(delete)
    if was == nil then return nil, still end
    return true
  end
  if keep ~= nil then return keys:keep(keep.name, keep.value) end
  if copy ~= nil then
    local text = copy.key
    if text == nil then return keys:copy(copy.path) end
    local key, garbled = Codec.unbase64(text)
    if key == nil then return nil, garbled end
    return keys:copy(copy.path, key)
  end
  return nil, Failure.new("a request has one of sign, add, delete, state, auth_key, keep, copy and cancel")
end

--- Does what `request` asks with `keys`, and returns the event that answers it.
local function answer(keys: Factotum.Keys, request: Page.Request): (Page.Event) | (nil, Failure)
  local id, sign, state, server = request.id, request.sign, request.state, request.auth_key
  if sign ~= nil then
    local headers, unsigned = keys:signed(sign.host, sign.method, sign.headers)
    if headers == nil then return nil, unsigned end
    return { id = id, headers = headers }
  end
  --- Gives `value`, which is false if there is none.
  local function gives(value: string | false): Page.Event
    return { id = id, done = true, value = if value == false then nil else value end }
  end
  if state ~= nil then
    local value, unread = keys:state(state)
    if value == nil then return nil, unread end
    return gives(value)
  end
  if server ~= nil then
    local key, unread = keys:auth_key(server)
    if key == nil then return nil, unread end
    return gives(key)
  end
  local done, why = does(keys, request)
  if done == nil then return nil, why end
  return { id = id, done = true }
end

--- Takes requests for `keys` in a task of [`Poll.run`], and gives each event to `send` as JSON. A call of `send` begins when the last one has
--- returned, and a cancel does not end it. Does not close the keys.
function Page.client(keys: Factotum.Keys, send: function(event: string)): Page.Client
  local turn = Poll.lock("the keys of a page: outside a task")
  local function tell(event: Page.Event)
    local text = assert(Json.encode_any(event))
    -- The page waits for the answer to a request that is cancelled too, and a part of a line would garble the next one.
    Poll.shielded(function()
      if turn:acquire() == nil then return end
      local _ <close> = Defer.new(function() turn:release() end)
      send(text)
    end)
  end

  local tasks: mut {string: Poll.Task} = {}
  --- The number of lines that were no requests.
  local wrong = 0
  --- The requests that can wait for a key.
  local signs: mut {string: Poll.Task} = {}
  local last: string? = nil
  --- Tells the hosts if they changed, and returns whether they did.
  local function lists(): boolean
    local held, unread = keys:hosts()
    if held == nil then
      if not keys.closed then tell({ id = "", error = unread.message }) end
      return false
    end
    local text = ""
    for _, one in ipairs(held) do
      text = text .. one.proto .. " " .. one.host .. " "
    end
    if text == last then return false end
    last = text
    tell({ id = "", hosts = Json.array(held) })
    return true
  end
  local listing = Poll.spawn(function()
    while true do
      -- They can change while the page takes the list.
      if not lists() and keys.changed:wait() == nil then return end
    end
  end)
  local function hear(line: string)
    local request, unread = Shape.decode_into(line, REQUEST.spec)
    if request == nil then
      -- This call does not wait for a page that does not read.
      wrong = wrong + 1
      local name = "wrong " .. tostring(wrong)
      tasks[name] = Poll.spawn(function()
        tell({ id = "", error = unread.message })
        tasks[name] = nil
      end)
      return
    end
    local cancel = request.cancel
    if cancel ~= nil then
      local task = signs[cancel]
      if task ~= nil then task:cancel() end
      return
    end
    -- One can wait for a key that a later one adds.
    local task = Poll.spawn(function()
      local event, why = answer(keys, request)
      -- The page has the new list by the time of the answer.
      if request.add ~= nil or request.delete ~= nil then local _ = lists() end
      tell(if event ~= nil then event else { id = request.id, error = why.message } end)
      tasks[request.id], signs[request.id] = nil, nil
    end)
    tasks[request.id] = task
    if request.sign ~= nil then signs[request.id] = task end
  end
  return {
    hear = hear,
    finish = function(): (true) | (nil, Failure)
      -- Nobody adds a key now. What else was asked is done.
      for _, task in pairs(signs) do
        task:cancel()
      end
      local id, task = next(tasks)
      while id ~= nil and task ~= nil do
        local joined, cancelled = task:join()
        if joined == nil then return nil, cancelled end
        tasks[id] = nil
        id, task = next(tasks)
      end
      return true
    end,
    stop = function()
      listing:kill()
      for _, task in pairs(tasks) do
        task:kill()
      end
    end,
  }
end

--- Serves `keys` to the page: reads requests from `input` and writes events to `output` until `input` ends, in a task of
--- [`Poll.run`]. A read from `input` with no data must wait with [`Poll.wait`], as one of [`Machine.host`] does. It does not
--- close the keys. `files` is the address for the files of the keys, which any program that reaches it can use; nil for none.
--- Returns nil and a Failure if `input` fails, if nothing can listen at `files`, or if its task is cancelled.
function Page.serve(input: Stream.Reader, output: Stream.Writer, keys: Factotum.Keys, files?: Net.Address): (true) | (nil, Failure)
  local offered: Directory.Served? = nil
  if files ~= nil then
    local served, unserved = Directory.listen(files, keys.at)
    if served == nil then return nil, unserved end
    offered = served
  end
  local _ <close> = Defer.new(function()
    if offered ~= nil then offered:close() end
  end)
  local client = Page.client(keys, function(event: string)
    -- A page that is gone ends `input` too.
    local _, _ = output:write(event .. "\n")
  end)
  local _ <close> = Defer.new(client.stop)
  local lines = Stream.lines(input, math.maxinteger)
  for line in lines:each() do
    client.hear(line)
  end
  local finished, cancelled = client.finish()
  if finished == nil then return nil, cancelled end
  local trouble = lines:failure()
  if trouble ~= nil then return nil, trouble end
  return true
end

return Page
