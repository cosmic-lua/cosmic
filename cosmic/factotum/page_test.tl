--- The keys for a web page ([`cosmic.factotum.page`]).

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Factotum = require("cosmic.factotum.srv")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Page = require("cosmic.factotum.page")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local EVENT <const> = Shape.record_of("cosmic.factotum.page.Event")

--- A writer that waits before each write, as one does whose page is slow to read.
local class Slow is Stream.Writer
  to: Stream.Writer

  function write(self, bytes: string): (true) | (nil, Failure)
    local slept, why = Clock.sleep(Clock.ms(1))
    if slept == nil then return nil, why end
    return self.to:write(bytes)
  end

  function close(self): (true) | (nil, Failure)
    return self.to:close()
  end

  function abort(self): (true) | (nil, Failure)
    return self.to:abort()
  end
end

--- Runs `body` beside the service for the keys of `tmp`. It gets a function that sends a request, and one that returns the next event.
--- `last` has the `id` of each event that comes after the end of the requests, sorted. Each write to the page waits first if `slow`.
local function with_page(tmp: string, body: function(Factotum.Keys, function(Page.Request), function(): Page.Event), last?: string, slow?: boolean)
  Poll.run(function()
    local keys = assert(Factotum.open(tmp .. "/keys.db"))
    local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local near = assert(Net.connect(listener.address))
    local far = assert(listener:accept())
    local slowly: Slow = { to = far }
    local output: Stream.Writer = if slow == true then slowly else far end
    local serving = Poll.spawn(function() assert(Page.serve(far, output, keys)) end)
    local lines = Stream.lines(near, 1 << 20)
    body(keys, function(request: Page.Request)
      assert(near:write(assert(Json.encode_any(request)) .. "\n"))
    end, function(): Page.Event
      local line = lines:next()
      assert(line ~= nil and line ~= false, "it ended")
      return assert(Shape.decode_into(line, EVENT.spec))
    end)
    assert(near:shutdown("write"))
    assert(serving:join())
    assert(far:close())
    local left: mut {string} = {}
    for line in lines:each() do
      left[#left + 1] = assert(Shape.decode_into(line, EVENT.spec)).id
    end
    table.sort(left)
    assert(table.concat(left, " ") == (last or ""), table.concat(left, " "))
    assert(near:close() and listener:close() and keys:close())
  end)
end

local function test_a_page_adds_uses_and_deletes_a_key(tmp: string)
  with_page(tmp, function(_: Factotum.Keys, ask: function(Page.Request), hear: function(): Page.Event)
    assert(#(hear().hosts!) == 0)
    ask({ id = "1", add = { host = "A.example", key = "sk-a" } })
    assert(hear().hosts![1]!.host == "a.example")
    local added = hear()
    assert(added.id == "1" and added.done == true)
    ask({ id = "2", add = { host = "a.example", key = "sk-hush" } })
    local refused = assert(hear().error)
    assert(refused:find("has a key already", 1, true) ~= nil and refused:find("hush", 1, true) == nil)
    ask({ id = "3", sign = { host = "a.example", method = "GET", headers = { ["x-api-key"] = "key:a.example" } } })
    assert(hear().headers!["x-api-key"] == "sk-a")
    ask({ id = "4", delete = "a.example" })
    assert(#(hear().hosts!) == 0 and hear().id == "4")
    ask({ id = "5" })
    assert(assert(hear().error):find("has one of", 1, true) ~= nil)
  end)
end

local function test_the_node_of_a_page_gets_the_auth_key(tmp: string)
  with_page(tmp, function(_: Factotum.Keys, ask: function(Page.Request), hear: function(): Page.Event)
    assert(#(hear().hosts!) == 0)
    ask({ id = "1", auth_key = "https://controlplane.tailscale.com" })
    local none = hear()
    assert(none.done == true and none.value == nil)
    ask({ id = "2", add = { host = "login.tailscale.com", key = "tskey-auth-1" } })
    local held = hear().hosts![1]!
    assert(held.host == "controlplane.tailscale.com" and held.proto == "tailnet")
    assert(hear().done == true)
    ask({ id = "3", auth_key = "https://controlplane.tailscale.com" })
    assert(hear().value == "tskey-auth-1")
    ask({ id = "4", auth_key = "http://controlplane.tailscale.com" })
    assert(hear().value == nil)
  end)
end

local function test_a_page_keeps_a_state_and_copies_all(tmp: string)
  with_page(tmp, function(_: Factotum.Keys, ask: function(Page.Request), hear: function(): Page.Event)
    local _ = hear()
    ask({ id = "1", state = "node" })
    local none = hear()
    assert(none.done == true and none.value == nil)
    ask({ id = "2", keep = { name = "node", value = "{}" } })
    assert(hear().done == true)
    ask({ id = "3", state = "node" })
    assert(hear().value == "{}")
    ask({ id = "4", copy = { path = tmp .. "/copy.db", key = ("A"):rep(43) .. "=" } })
    assert(hear().done == true)
    ask({ id = "5", copy = { path = tmp .. "/other.db", key = "not base64" } })
    assert(hear().error ~= nil)
  end)
  Poll.run(function()
    local copy = assert(Factotum.open(tmp .. "/copy.db", { key = ("\0"):rep(32) }))
    assert(copy:state("node") == "{}")
    assert(copy:close())
  end)
end

local function test_a_request_that_waits_for_a_key_ends_when_it_is_cancelled(tmp: string)
  with_page(tmp, function(keys: Factotum.Keys, ask: function(Page.Request), hear: function(): Page.Event)
    local _ = hear()
    local files = assert(Directory.serve(tmp .. "/factotum", keys.at))
    local needkey = assert(Fs.open_read(tmp .. "/factotum/needkey"))
    local function wants(id: string, host: string)
      ask({ id = id, sign = { host = host, method = "GET", headers = { authorization = "key:" .. host } } })
      local wanted = needkey:read(1000)
      assert(wanted == '{"proto":"header","host":"' .. host .. '"}\n')
    end
    wants("1", "a.example")
    wants("2", "b.example")
    ask({ id = "", cancel = "1" })
    local ended = hear()
    assert(ended.id == "1" and ended.error ~= nil)
    ask({ id = "3", add = { host = "b.example", key = "sk-b" } })
    local events: mut {string: Page.Event} = {}
    for _ = 1, 3 do
      local event = hear()
      events[event.id] = event
    end
    assert(events["2"]!.headers!["authorization"] == "sk-b" and events["3"]!.done == true)
    assert(needkey:close())
    files:close()
  end)
end

local function test_a_request_that_waits_ends_with_the_page(tmp: string)
  with_page(tmp, function(keys: Factotum.Keys, ask: function(Page.Request), hear: function(): Page.Event)
    local _ = hear()
    -- As a program that has needkey open.
    keys.readers[Service.log()] = true
    ask({ id = "1", sign = { host = "a.example", method = "GET", headers = { authorization = "key:a.example" } } })
    ask({ id = "2", add = { host = "b.example", key = "sk-b" } })
  end, " 1 2", true)
end
