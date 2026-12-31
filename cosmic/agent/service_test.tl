--- An agent service, by its files.

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Service = require("cosmic.agent.service")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- Runs `body` with a service that answers with `answer`, mounted at `tmp`/n.
local function mounted(tmp: string, answer: Service.Answer, body: function(string))
  Poll.run(function()
    local socket = Net.unix(tmp .. "/s.sock")
    local server <close> = assert(Directory.listen(socket, Service.files(answer)))
    local mount <close> = assert(Directory.mount(tmp .. "/n", socket))
    body(tmp .. "/n")
    mount:close()
    server:close()
  end)
end

--- Begins a conversation, and returns its directory.
local function begin(at: string): string
  local id = assert(Fs.read(at .. "/new/ctl")):match("^id (%l%w%w%w%w%w%w%w)\n$")
  return at .. "/" .. assert(id)
end

--- The lines of the log from byte `from` on that end with the last of `ends` ends of answers, and where the next begins.
local function log_of(talk: string, from: integer, ends: integer): {string}, integer
  local fd = assert(sys.open(talk .. "/log", sys.O_RDONLY))
  local text = ""
  local left = ends
  while left > 0 do
    -- A byte at a time, to stop after the right line.
    text = text .. assert(sys.pread(fd, 1, from + #text))
    if text:find('"kind":"end"[^\n]*\n$') ~= nil then left = left - 1 end
  end
  assert(sys.close(fd))
  local out: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    local got = assert(Json.decode_object(line))
    assert(Json.string_of(got["at"]))
    local words: mut {string} = { tostring(got["line"]), tostring(got["kind"]) }
    for _, name in ipairs({ "id", "name", "text", "why" }) do
      local value = Json.string_of(got[name])
      if value ~= nil then words[#words + 1] = value end
    end
    out[#out + 1] = table.concat(words, " ")
  end
  return out, from + #text
end

local function test_an_echo(tmp: string)
  mounted(tmp, function(text: string, reply: function(string))
    reply("You said: ")
    reply(text)
  end, function(at: string)
    assert(table.concat(assert(Fs.list(at)), " ") == "new")
    local talk = begin(at)
    assert(table.concat(assert(Fs.list(talk)), " ") == "cons ctl log")
    assert(Fs.read(talk .. "/cons") == "")
    assert(Fs.write(talk .. "/cons", "hello\n"))
    assert(Fs.read(talk .. "/cons") == "You said: hello")
    -- One program asks twice, and gets the answer to its own text.
    local fd = assert(sys.open(talk .. "/cons", sys.O_RDWR))
    for _, word in ipairs({ "one", "two" }) do
      assert(sys.write(fd, word))
      local got = ""
      while true do
        local more = assert(sys.read(fd, 100))
        if more == "" then break end
        got = got .. more
      end
      assert(got == "You said: " .. word, got)
    end
    assert(sys.close(fd))
    local lines, next_at = log_of(talk, 0, 2)
    assert(table.concat(lines, "|") == "1 ask hello|2 reply You said: |3 reply hello|4 end|5 ask one|6 reply You said: |7 reply one|8 end",
      table.concat(lines, "|"))
    lines = log_of(talk, next_at, 1)
    assert(table.concat(lines, "|") == "9 ask two|10 reply You said: |11 reply two|12 end", table.concat(lines, "|"))
    -- A text can begin a conversation too.
    assert(Fs.write(at .. "/new/cons", "third"))
    assert(#assert(Fs.list(at)) == 3)
  end)
end

local function test_the_settings_the_tools_and_a_failure(tmp: string)
  mounted(tmp, function(text: string, reply: function(string), talk: Service.Talk)
    if text == "raise" then error("a fault", 0) end
    talk:call("c1", "run", { code = text })
    talk:result("c1", "no", true)
    reply(talk.settings["model"] or "no model")
    assert(nil, Failure.new("out of words"))
  end, function(at: string)
    local talk = begin(at)
    assert(Fs.write(talk .. "/ctl", "model opus\neffort high\n"))
    assert(Fs.read(talk .. "/ctl") == "id " .. talk:sub(-8) .. "\neffort high\nmodel opus\n")
    local _, why = Fs.write(talk .. "/ctl", "dance\n")
    assert(tostring(why):find("ctl takes stop", 1, true) ~= nil, tostring(why))
    assert(Fs.write(talk .. "/cons", "go"))
    local _, failed = Fs.read(talk .. "/cons")
    assert(tostring(failed):find("out of words", 1, true) ~= nil, tostring(failed))
    assert(Fs.write(talk .. "/cons", "raise"))
    local lines = log_of(talk, 0, 2)
    assert(table.concat(lines, "|", 1, 6) == "1 ask go|2 call c1 run|3 result c1 no|4 reply opus|5 end out of words|6 ask raise", table.concat(lines, "|"))
    assert(lines[7] == "7 end a fault", lines[7])
  end)
end

local function test_a_stop_ends_one_answer(tmp: string)
  mounted(tmp, function(text: string, reply: function(string))
    reply(text)
    if text == "slow" then local _, _ = Clock.sleep(Clock.seconds(30)) end
  end, function(at: string)
    local talk = begin(at)
    assert(Fs.write(talk .. "/cons", "slow"))
    local cons = assert(Fs.open_read(talk .. "/cons"))
    assert(cons:read(100) == "slow")
    assert(Fs.write(talk .. "/cons", "next"))
    assert(Fs.write(talk .. "/ctl", "stop\n"))
    local _, why = cons:read(100)
    assert(tostring(why):find("stopped", 1, true) ~= nil, tostring(why))
    assert(cons:close())
    assert(Fs.read(talk .. "/cons") == "next")
    local lines = log_of(talk, 0, 2)
    assert(table.concat(lines, "|") == "1 ask slow|2 reply slow|3 end stopped|4 ask next|5 reply next|6 end", table.concat(lines, "|"))
  end)
end
