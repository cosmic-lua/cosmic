--- The screen of a person as files ([`cosmic.draw.srv`]).

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Draw = require("cosmic.draw.srv")
local Entries = require("cosmic.service.entries")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- Runs `does` with a screen whose files are at a path. `told` gets what comes to the screen.
local function served(tmp: string, does: function(at: string, screen: Draw.Screen, told: mut {string}))
  Poll.run(function()
    local screen = Draw.screen()
    local told: mut {string} = {}
    screen.draws = function(id: string, lines: {string})
      told[#told + 1] = id .. " " .. table.concat(lines, "|")
    end
    screen.gone = function(id: string) told[#told + 1] = id .. " gone" end
    -- Not every sandbox of a test lets it have a Unix socket.
    local files <close> = assert(Directory.listen(Net.tcp("127.0.0.1", 0), screen:files()))
    local _mounted <close> = assert(Directory.mount(tmp .. "/draw", files.server!.listener.address))
    does(tmp .. "/draw", screen, told)
  end)
end

--- Opens a new id. Returns the id, its `ctl` and its `data`.
local function new(at: string): string, integer, integer
  local ctl = assert(sys.open(at .. "/clone", sys.O_RDONLY))
  local id = assert(sys.read(ctl, 100)):sub(1, 8)
  return id, ctl, assert(sys.open(at .. "/" .. id .. "/data", sys.O_RDWR))
end

local function test_a_program_draws_and_reads_what_the_person_does(tmp: string)
  served(tmp, function(at: string, screen: Draw.Screen, told: mut {string})
    local id, ctl, data = new(at)
    assert(table.concat(assert(Fs.list(at .. "/" .. id)), " ") == "ctl data")
    assert(sys.write(data, '{"a":1}\n{"b":'))
    assert(sys.write(data, '"x"}\n'))
    assert(told[1] == id .. ' {"a":1}' and told[2] == id .. ' {"b":"x"}', table.concat(told, "\n"))
    local came: mut {string} = {}
    local reading = Poll.spawn(function()
      while true do
        local got = assert(sys.read(data, 6))
        if got == "" then return end
        came[#came + 1] = got
      end
    end)
    assert(Clock.sleep(Clock.ms(20)))
    assert(#came == 0)
    screen:act(id, '{"n":1}')
    screen:act(id, '{"n":2}')
    screen:act("nobody12", '{"n":3}')
    screen:leave(id)
    screen:act(id, '{"n":4}')
    assert(reading:join())
    assert(table.concat(came) == '{"n":1}\n{"n":2}\n', table.concat(came))
    assert(sys.close(data))
    assert(#told == 2)
    assert(sys.close(ctl))
    -- The close of a file that was only read does not wait for the answer.
    while #told == 2 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(told[3] == id .. " gone" and #told == 3)
    assert(table.concat(assert(Fs.list(at)), " ") == "README clone")
  end)
end

local function test_what_cannot_be_drawn(tmp: string)
  served(tmp, function(at: string, _: Draw.Screen, told: mut {string})
    local id, ctl, data = new(at)
    for text, why in pairs({ ["{\n"] = "a line to draw", ["[1]\n"] = "must be a JSON object", ["\n"] = "a line to draw" }) do
      local put, refused = sys.write(data, text)
      assert(put == nil and refused:find(why, 1, true) ~= nil, tostring(refused))
    end
    local closed, _ = sys.close(data)
    assert(not closed)
    local wrote, unended = Fs.write(at .. "/" .. id .. "/data", '{"a":1}')
    assert(wrote == nil and unended.message:find("has no line break", 1, true) ~= nil, tostring(unended))
    assert(sys.close(ctl))
    -- It drew nothing, so the screen does not hear of it.
    assert(#told == 0)
  end)
end

local function test_its_entries_are_as_in_each_service(tmp: string)
  served(tmp, function(at: string, _: Draw.Screen, _: mut {string})
    Entries.check(at, {})
  end)
end
