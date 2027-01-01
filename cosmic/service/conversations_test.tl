--- The files of a service with conversations, and the test of them ([`cosmic.service.conversations`]).

local Clock = require("cosmic.clock")
local Conversations = require("cosmic.service.conversations")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local String = require("cosmic.string")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- What a service does wrong, or "" for one that does all as it must.
local type Fault = string

local record Talk
  id: string
  mut state: string
  said: mut {string}
end

local AT <const> = "2027-01-01T00:00:00Z"

--- Returns a service that keeps its conversations in memory, with the fault `fault`.
local function service(fault: Fault): Service.At
  local talks: mut {Talk} = {}
  local happened = Service.log()

  local function tell(talk: Talk, op: string)
    if fault == "no event " .. op then return end
    -- Each service can have more changes and more fields.
    happened:append('{"op":"more","id":"x"}\n' .. assert(Json.encode({ op = op, id = talk.id, more = true })) .. "\n")
  end
  local function taking(reads: function(): string, takes: function(text: string): (true) | (nil, Failure)): Service.At
    return Service.file({ read = reads, write = takes, append = takes })
  end
  local function lines_of(talk: Talk): string
    local out: mut {string} = {}
    for i, text in ipairs(talk.said) do
      out[i] = assert(Json.encode({ text = text, at = if fault == "said time" then "now" else AT end, by = "+Claude" })) .. "\n"
    end
    return table.concat(out)
  end
  local function files_of(talk: Talk): Service.At
    return Service.folder({
      said = (if fault == "text by writes" then taking else Service.posts end)(function(): string
        return lines_of(talk)
      end, function(text: string): (true) | (nil, Failure)
        local words = String.trim(text)
        if words == "" and fault ~= "empty text" then return true end
        if fault == "text by lines" then
          for line in words:gmatch("[^\n]+") do
            talk.said[#talk.said + 1] = line
          end
        else
          talk.said[#talk.said + 1] = words
        end
        if words ~= "three" or fault ~= "no event for >" then tell(talk, "said") end
        return true
      end),
      ctl = Service.control(function(): string
        return "more yes\n" .. (if fault == "ctl says nothing" then "" else "state " .. talk.state .. "\n" end)
      end, function(name: string, value: string): (true) | (nil, Failure)
        if name ~= "state" or (value ~= "open" and value ~= "closed") then
          if fault == "ctl refuses and closes" then talk.state = "closed" end
          if fault == "ctl takes all" then return true end
          return nil, Failure.new("use: state open or state closed")
        end
        if fault ~= "ctl stays closed" or value == "closed" then talk.state = value end
        tell(talk, value)
        return true
      end),
    })
  end

  return Service.folder({
    index = Service.file({ read = function(): string
      local out: mut {string} = {}
      for _, talk in ipairs(talks) do
        if talk.state == "open" or fault == "index has closed" then
          out[#out + 1] = assert(Json.encode({ id = if fault == "id is a number" then 7285 else talk.id end, state = talk.state, at = AT, more = { 1 } })) .. "\n"
        end
      end
      return table.concat(out)
    end }),
    new = Service.exchange(function(text: string): (Service.Log) | (nil, Failure)
      local draft, why = Json.decode_object(text)
      if draft == nil and fault ~= "new takes all" and fault ~= "refused is kept" then
        return nil, why
      end
      for _, talk in ipairs(talks) do
        -- As GitHub does for two pull requests of one branch.
        if talk.state == "open" and fault ~= "refused is kept" then
          return nil, Failure.new("there is one already")
        end
      end
      local talk: Talk = { id = tostring(#talks + 7285), state = "open", said = {} }
      if #talks == 0 or fault ~= "second is lost" then talks[#talks + 1] = talk end
      if draft == nil and fault == "refused is kept" then return nil, why end
      tell(talk, "new")
      local answer = Service.log()
      if fault == "no answer" then return answer end
      answer:append(talk.id)
      -- The answer comes in two pieces.
      local _ = Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(20)))
        if fault ~= "id without end" then answer:append("\n") end
        answer:finish()
      end)
      return answer
    end, function(): Service.Log? return nil end),
    event = Service.file({ mode = 0x124, open = function(_: Directory.How): Directory.Open
      local given = if fault == "old events" then 0 else happened.size end
      return { read = function(_: integer, count: integer): (string) | (nil, Failure)
        local part, why = happened:read(given, count)
        if part == nil then return nil, why end
        given = given + #part
        return part
      end }
    end }),
  }, {
    names = function(): {string}
      local out: mut {string} = {}
      for _, talk in ipairs(talks) do
        if talk.state == "open" or fault == "closed is listed" then out[#out + 1] = talk.id end
      end
      return out
    end,
    find = function(name: string): Service.At?
      for _, talk in ipairs(talks) do
        if talk.id == name and (talk.state == "open" or fault ~= "closed is gone") then
          return files_of(talk)
        end
      end
      return nil
    end,
  })
end

--- Returns what [`Conversations.check`] says of a service with the fault `fault`, or nil if it passes.
local function said_of(tmp: string, fault: Fault): string?
  local why: string? = nil
  Poll.run(function()
    local _files <close> = assert(Directory.serve(tmp .. "/" .. fault:gsub("[^%w]", "-") .. "-files", service(fault)))
    local ok, raised = pcall(Conversations.check, tmp .. "/" .. fault:gsub("[^%w]", "-") .. "-files", '{"text":"hello"}', if fault:find("^no ") ~= nil then Clock.seconds(1) else nil end)
    if not ok then why = tostring(raised) end
  end)
  return why
end

local function test_a_service_that_has_more_passes(tmp: string)
  local why = said_of(tmp, "")
  assert(why == nil, why)
end

local function test_each_fault_is_found(tmp: string)
  for _, case in ipairs({
      { "said time", "7285/said: `at` is not a time" },
      { "empty text", "7285/said: has not the right texts after white space alone" },
      { "text by lines", "7285/said: has not the right texts after a text of two lines" },
      { "text by writes", "7285/said: has not the right texts after a text in two writes" },
      { "ctl says nothing", "7285/ctl: has no line `state open`" },
      { "ctl takes all", '7285/ctl: takes "state none-of-these' },
      { "ctl refuses and closes", "7285/ctl: has no line `state open`" },
      { "ctl stays closed", "7285/ctl: has no line `state open`" },
      { "index has closed", "index: 7285 is listed and its `state` is not open" },
      { "id is a number", "index: the `id` of a line is not a string" },
      { "new takes all", 'new: takes "this is no JSON"' },
      { "refused is kept", "new: has made a conversation that it refused" },
      { "second is lost", "new: makes no conversation for a program that reads no id" },
      { "no answer", "new: timed out" },
      { "id without end", 'new: the answer "7285" is not an id on a line' },
      { "old events", "event: has `new` of 7285 before `closed` of 7285" },
      { "no event new", "event: has no line `new` for 7285" },
      { "no event said", "event: has no line `said` for 7285" },
      { "no event for >", "event: has no line `said` for 7285" },
      { "closed is listed", "7285: is closed and in the listing" },
      { "closed is gone", "7285/ctl: " },
  }) do
    local why = said_of(tmp, case[1]!)
    assert(why ~= nil and String.starts_with(why, case[2]!), ("%s: %s"):format(case[1]!, tostring(why)))
  end
end
