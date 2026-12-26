--- The page of a conversation ([`cmd.cosmic.tabos.talk`]), played for a test: a person who types what the test says.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Talk = require("cmd.cosmic.tabos.talk")

--- Who sits there.
local record Person
  --- What they type, a line for each question; they give the command up at the first question after these.
  typed?: {string}
  --- What each of their passkeys gives, and what it is called.
  secret?: string
  title?: string
  --- Whether a passkey seals what the browser keeps, and else whether one is offered.
  locked?: boolean
  offered?: boolean
  --- What fails, by what is done, with why.
  refuses?: {string: string}
  --- What runs in the windows, each time that is asked: the last one stays.
  runs?: {{Talk.Running}}
end

--- What came of it.
local record Played
  talk: Talk.Conversation
  --- What the page was to do, in order: `say` and the text, `ask`, how, and the question, and else the name and what came with it as JSON.
  did: mut {string}
end

local record TalkFixture
  type Person = Person
  type Played = Played
end

--- A conversation with `person`.
function TalkFixture.play(person: Person): Played
  local did: mut {string} = {}
  local locked, offered, typed, looks = person.locked == true, person.offered == true, 0, 0
  local function page(what: string, with: {string: Json.Value}): ({string: Json.Value}) | (nil, Failure)
    local text = Json.string_of(with["text"]) or Json.string_of(with["question"]) or ""
    if what == "say" then
      did[#did + 1] = "say " .. text
    elseif what == "ask" then
      did[#did + 1] = "ask " .. (if with["hidden"] == true then "hidden " elseif with["by_hand"] == true then "by hand " elseif with["words"] == true then "words " else "" end) .. text
    elseif what ~= "state" and what ~= "time" and what ~= "runs" then
      local more = assert(Json.encode(with))
      did[#did + 1] = what .. " " .. more
    end
    local why = (person.refuses or {})[what]
    if why ~= nil then return nil, Failure.new(why) end
    if what == "ask" then
      typed = typed + 1
      local line = (person.typed or {})[typed]
      if line == nil then return nil, Failure.new("stopped") end
      return { typed = line }
    elseif what == "state" then
      return { locked = locked, offered = offered and not locked }
    elseif what == "passkey" then
      if with["which"] == "own" then locked = true end
      return { secret = Codec.base64(person.secret or ("1"):rep(32)), title = person.title or "" }
    elseif what == "lock" or what == "seal" then
      locked = true
    elseif what == "leave open" then
      offered = false
    elseif what == "time" then
      return { text = "noon" }
    elseif what == "let" then
      return { yes = true }
    elseif what == "runs" then
      local all = person.runs or {}
      looks = looks + 1
      local out: mut {Json.Value} = {}
      for i, one in ipairs(all[math.min(looks, #all)] or {}) do
        out[i] = { window = one.window, runs = one.runs }
      end
      return { runs = Json.array(out) }
    end
    return {}
  end
  return { talk = Talk.new(page), did = did }
end

return TalkFixture
