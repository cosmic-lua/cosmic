--- What a person said into the microphone, as words: the sound goes to a company that the tab has a key for, one that
--- hears, and its answer is read here.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Oauth = require("cosmic.oauth")
local String = require("cosmic.string")

local record Hear
  --- A company that hears: its name in the store, and what people call it.
  record Company
    id: string
    name: string
  end

  --- A request as the page is to send it.
  record Request
    url: string
    headers: {string: string}
    --- The body, its bytes in base64.
    body: string
  end

  --- Those that hear, the one that is asked first in front. Anthropic has no model that does.
  COMPANIES: {Company}
end

Hear.COMPANIES = { { id = "openrouter", name = "OpenRouter" }, { id = "openai", name = "OpenAI" } }

--- The formats that browsers record in, as each company names them; and the ends of files that OpenAI knows them by.
local FORMATS <const>: {string: string} = { ["audio/webm"] = "webm", ["audio/mp4"] = "m4a", ["audio/ogg"] = "ogg" }

--- The request that has the company `id`, with its `key`, write down `sound`, bytes in base64 of the type `kind`, as a
--- browser names it (`audio/webm;codecs=opus`).
function Hear.request(id: string, key: string, kind: string, sound: string): (Hear.Request) | (nil, Failure)
  local format = FORMATS[(kind:match("^[^;%s]*") or ""):lower()]
  if format == nil then
    return nil, Failure.new("the browser records in a form that is not known here: " .. kind)
  end
  local bytes, why = Codec.unbase64(sound)
  if bytes == nil then return nil, why end
  if #bytes == 0 then return nil, Failure.new("nothing was recorded") end
  if id == "openrouter" then
    local body, bad = Json.encode({ model = "openai/whisper-large-v3-turbo", input_audio = { data = sound, format = format } })
    if body == nil then return nil, bad end
    return { url = "https://openrouter.ai/api/v1/audio/transcriptions", body = Codec.base64(body),
      headers = { authorization = "Bearer " .. key, ["content-type"] = "application/json" } }
  end
  if id ~= "openai" then return nil, Failure.new(id .. " has no model that hears") end
  local mark, no_mark = Oauth.random(16)
  if mark == nil then return nil, no_mark end
  local edge = "cosmic-" .. mark
  local function part(head: string, body: string): string
    return "--" .. edge .. "\r\ncontent-disposition: form-data; name=" .. head .. "\r\n\r\n" .. body .. "\r\n"
  end
  local form = part('"model"', "gpt-4o-mini-transcribe") ..
    part('"file"; filename="said.' .. format .. '"\r\ncontent-type: application/octet-stream', bytes) .. "--" .. edge .. "--\r\n"
  return { url = "https://api.openai.com/v1/audio/transcriptions", body = Codec.base64(form),
    headers = { authorization = "Bearer " .. key, ["content-type"] = "multipart/form-data; boundary=" .. edge } }
end

--- The words in the answer of the company called `name`: its `status` and its `body`.
function Hear.words(name: string, status: integer, body: string): (string) | (nil, Failure)
  local answer, _ = Json.decode_object(body)
  local text = Json.string_of(answer and answer["text"])
  if status == 200 and text ~= nil then
    local words = String.trim(text)
    if words == "" then return nil, Failure.new("no words were heard") end
    return words
  end
  local wrong = Json.object_of(answer and answer["error"])
  local said = Json.string_of(wrong and wrong["message"]) or ("it answered " .. tostring(status))
  return nil, Failure.new(name .. " did not write that down: " .. String.cut(String.as_utf8(said), 300))
end

return Hear
