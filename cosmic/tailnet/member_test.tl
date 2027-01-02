--- [`cosmic.tailnet.member`] while it does not get into its tailnet: no control server answers here. node_test has a member that joins.

local Clock = require("cosmic.clock")
local Control = require("cosmic.tailnet.control")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Member = require("cosmic.tailnet.member")
local Poll = require("cosmic.poll")
local Proxy = require("cosmic.net.proxy")
local Tailnet = require("cosmic.tailnet")
local Test = require("cosmic.test")

Test.policy{ timeout = 30 }

--- A state that several members share, as those of several programs do.
local record Disk
  --- Each text that was stored.
  texts: mut {string}
  --- Who has taken it.
  mut owner?: Member.State
  --- How long a write takes.
  mut slow_ns: integer
  --- Why no write works, or "".
  mut full: string
end

local class Mine is Member.State
  disk: Disk

  function read(self): (string | false) | (nil, Failure)
    local text = self.disk.texts[#self.disk.texts]
    if text == nil then return false end
    return text
  end

  function write(self, text: string): (true) | (nil, Failure)
    self.disk.texts[#self.disk.texts + 1] = text
    if self.disk.slow_ns > 0 then
      local slept, ended = Clock.sleep(self.disk.slow_ns)
      if slept == nil then return nil, ended end
    end
    if self.disk.full ~= "" then return nil, Failure.new(self.disk.full) end
    return true
  end

  function take(self): (boolean) | (nil, Failure)
    if self.disk.owner ~= nil then return false end
    self.disk.owner = self
    return true
  end

  function release(self)
    self.disk.owner = nil
  end
end

local function disk(text?: string): Disk
  return { texts = if text ~= nil then { text } else {} end, owner = nil, slow_ns = 0, full = "" }
end

--- Returns a member with its state on `on`. Its control server refuses, after `wait_ns`.
local function member(on: Disk, wait_ns?: integer, names?: mut {string}): Member.Membership
  local state: Mine = { disk = on }
  return Member.new({ state = state, adapt = function(how: Tailnet.Options): Tailnet.Options
    if names ~= nil then names[#names + 1] = how.hostname! end
    return { ...how, control = function(_: Control.Options): (Control.Client) | (nil, Failure)
      if wait_ns ~= nil then
        local slept, why = Clock.sleep(wait_ns)
        if slept == nil then return nil, why end
      end
      return nil, Failure.new("no server" .. (if how.auth_key ~= nil then " takes " .. how.auth_key! else "" end))
    end }
  end })
end

local function last(on: Disk): {string: Json.Value}
  return assert(Json.decode_object(on.texts[#on.texts] or "{}"))
end

--- A person leaves while the join still stores its keys. No node then goes on to join, and no key comes back.
local function test_to_leave_ends_a_join_that_waits()
  for _, verb in ipairs({ "down", "logout" }) do
    Poll.run(function()
      local on = disk()
      on.slow_ns = Clock.ms(50)
      local one <close> = member(on)
      local failed = ""
      local up = Poll.spawn(function()
        local done, why = one:up({ name = "desk" })
        failed = if done == nil then why.message else "" end
      end)
      while #on.texts == 0 do assert(Clock.sleep(Clock.ms(1))) end
      assert(if verb == "down" then one:down() else one:logout() end)
      assert(up:join())
      assert(failed == "another command ended this join", failed)
      local count = #on.texts
      assert(Clock.sleep(Clock.ms(200)))
      assert(#on.texts == count and assert(one:status()).backend_state == "Stopped")
      assert(if verb == "logout" then next(last(on)) == nil else last(on)["chosen.on"] == "" and last(on)["chosen.name"] == "desk" end, on.texts[count])
    end)
  end
end

--- The machine leaves, and joins again before that is stored. The second command counts, and the state stays with this program.
local function test_to_join_while_a_leave_is_stored()
  Poll.run(function()
    local on = disk()
    local one <close> = member(on)
    local _, _ = one:up({ name = "desk" })
    on.slow_ns = Clock.ms(30)
    local down = Poll.spawn(function() assert(one:down()) end)
    assert(Clock.sleep(Clock.ms(5)))
    local _, _ = one:up({})
    assert(down:join())
    assert(assert(one:status()).backend_state == "Starting" and last(on)["chosen.on"] == "yes")
    assert(on.owner ~= nil, "another program can be the same node")
    assert(one:logout())
    assert(next(last(on)) == nil and on.owner == nil, on.texts[#on.texts])
  end)
end

--- A state that is not stored is no silent loss: the command fails, and the status tells why.
local function test_a_state_that_is_not_stored()
  Poll.run(function()
    local on = disk()
    on.full = "the storage is full"
    local one <close> = member(on)
    local done, why = one:up({})
    assert(done == nil and why.message:find("the storage is full", 1, true) ~= nil, tostring(why))
    local now = assert(one:status())
    while #now.health == 0 do
      assert(Clock.sleep(Clock.ms(5)))
      now = assert(one:status())
    end
    assert(now.backend_state == "Starting" and now.health[1]!:find("^the last try to join failed") ~= nil, now.health[1])
  end)
end

--- `authkey=` with no key asks for the approval of a person. The next start must know that, until an `up` without it.
local function test_the_choice_of_no_key_is_kept()
  Poll.run(function()
    local on = disk()
    local one <close> = member(on)
    for _, key in ipairs({ "", "tskey-auth-x" }) do
      local done, why = one:up({ authkey = key })
      assert(done == nil and why.message:find("no server", 1, true) ~= nil, tostring(why))
      assert(last(on)["chosen.keyless"] == (if key == "" then "yes" else "" end), on.texts[#on.texts])
      assert(on.texts[#on.texts]!:find("tskey", 1, true) == nil, "the auth key is stored")
      -- Each program reads the status, and a server can repeat the key.
      local trouble = assert(one:status()).health[1]!
      assert(trouble:find("no server takes " .. (if key == "" then "" else "KEY" end) .. "$") ~= nil, trouble)
      assert(one:down())
    end
  end)
end

--- A start joins again by the name that the person chose. Meanwhile only what can be in the tailnet waits, and the dial says why it failed.
--- What is outside goes to the network of the program.
local function test_a_later_start_joins_again()
  local names: mut {string} = {}
  Poll.run(function()
    local one <close> = member(disk('{"chosen.on":"yes","chosen.name":"desk","chosen.suffix":"example.ts.net"}'), Clock.ms(20), names)
    one:start()
    assert(assert(one:status()).backend_state == "Starting")
    local dial = one:router():dialer()
    for _, host in ipairs({ "example.com", "10.1.2.3", "127.0.0.1" }) do
      local conn, why = dial(host, 80, Clock.seconds(5))
      assert(conn == nil and why.kind == Proxy.outside(host).kind, tostring(why))
    end
    local waits = Poll.spawn(function()
      local conn, why = dial("mack", 80, Clock.seconds(5))
      assert(conn == nil and why!.message:find("has not joined its tailnet yet: ", 1, true) ~= nil, tostring(why))
    end)
    assert(Clock.sleep(Clock.ms(100)))
    assert(names[1] == "desk", names[1])
    -- This ends the wait.
    one:close()
    waits:kill()
  end)
end

--- The state that the older node of use.cosmic.as kept: the choices have the names of today, and the keys of the node stay.
local function test_the_state_of_the_older_node()
  Poll.run(function()
    local on = disk('{"machine":"key","page.on":"yes","page.name":"desk","page.suffix":"last.ts.net","chosen.suffix":"first.ts.net"}')
    local one <close> = member(on)
    one:start()
    assert(Clock.sleep(Clock.ms(20)))
    assert(assert(one:status()).backend_state == "Starting")
    assert(one:down())
    local now = last(on)
    assert(now["machine"] == "key" and now["chosen.on"] == "" and now["chosen.name"] == "desk" and now["chosen.suffix"] == "last.ts.net", on.texts[#on.texts])
    for name in pairs(now) do
      assert(name:find("^page%.") == nil, name)
    end
  end)
end

--- One program at a time is the node. The other tells why it waits, and ends its own wait without an end for the first.
local function test_two_members_with_one_state()
  Poll.run(function()
    local on = disk()
    on.texts[1] = '{"chosen.exit":"gate","chosen.exit_address":"100.64.0.9"}'
    local first <close> = member(on)
    local second <close> = member(on)
    local _, _ = first:up({})
    local done, why = second:down()
    assert(done == nil and why.message:find("another program with the same keys", 1, true) ~= nil, tostring(why))
    second:start()
    assert(Clock.sleep(Clock.ms(20)))
    local now = assert(second:status())
    assert(now.health[1]!:find("another program with the same keys", 1, true) ~= nil, now.health[1])
    -- Its programs have the network of the computer meanwhile, also if an exit node was chosen.
    for _, host in ipairs({ "example.com", "printer" }) do
      local conn, lost = second:router():dialer()(host, 80, Clock.seconds(1))
      assert(conn == nil and lost!.kind == Proxy.outside(host).kind and lost!.code == Proxy.outside(host).code, tostring(lost))
    end
    done, why = second:logout()
    assert(done == nil and why.message:find("another program with the same keys", 1, true) ~= nil, tostring(why))
    assert(second:down())
    assert(last(on)["chosen.on"] == "yes" and on.owner ~= nil)
    -- The first leaves for good, so the second one has nothing to join.
    second:start()
    assert(first:down())
    local limit = Clock.monotonic_ns() + Clock.seconds(10)
    while assert(second:status()).backend_state ~= "Stopped" do
      assert(Clock.monotonic_ns() < limit, "the second still tries to join")
      assert(Clock.sleep(Clock.ms(20)))
    end
    assert(on.owner == nil)
  end)
end
