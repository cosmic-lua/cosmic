--- Holds [`cmd.cosmic.tabos.hear`]: what goes to a company that hears, and what is read from its answer.

local Codec = require("cosmic.codec")
local Hear = require("cmd.cosmic.tabos.hear")
local Json = require("cosmic.json")

local SOUND <const> = "\0\1\r\n--cosmic\255"

local function test_a_sound_goes_to_openrouter_as_json()
  local asked = assert(Hear.request("openrouter", "sk-or-1", "audio/webm;codecs=opus", Codec.base64(SOUND)))
  assert(asked.url == "https://openrouter.ai/api/v1/audio/transcriptions" and asked.headers["authorization"] == "Bearer sk-or-1")
  local body = assert(Json.decode_object(assert(Codec.unbase64(asked.body))))
  local audio = assert(Json.object_of(body["input_audio"]))
  assert(audio["format"] == "webm" and audio["data"] == Codec.base64(SOUND))
end

local function test_a_sound_goes_to_openai_as_a_form()
  local asked = assert(Hear.request("openai", "sk-1", "audio/mp4", Codec.base64(SOUND)))
  local edge = assert(asked.headers["content-type"]!:match("^multipart/form%-data; boundary=(cosmic%-[%w_-]+)$"))
  local body = assert(Codec.unbase64(asked.body))
  assert(body:find('name="file"; filename="said.m4a"\r\ncontent-type: application/octet-stream\r\n\r\n' .. SOUND .. "\r\n--" .. edge .. "--\r\n", 1, true) ~= nil, body)
  assert(body:sub(1, #edge + 2) == "--" .. edge and body:find('name="model"\r\n\r\ngpt-4o-mini-transcribe\r\n', 1, true) ~= nil, body)
end

local function test_what_cannot_be_heard_is_told()
  local function why(id: string, kind: string, sound: string): string
    local got, failed = Hear.request(id, "k", kind, sound)
    assert(got == nil)
    return tostring(failed)
  end
  assert(why("openai", "audio/x-odd", "AAAA"):find("a form that is not known here: audio/x-odd", 1, true) ~= nil)
  assert(why("openai", "audio/webm", "") == "nothing was recorded")
  assert(why("anthropic", "audio/webm", "AAAA"):find("no model that hears", 1, true) ~= nil)
end

local function test_the_answer_is_read()
  assert(Hear.words("OpenAI", 200, '{"text":" Draw a clock. "}') == "Draw a clock.")
  local function why(status: integer, body: string): string
    local got, failed = Hear.words("OpenRouter", status, body)
    assert(got == nil)
    return tostring(failed)
  end
  assert(why(200, '{"text":" "}') == "no words were heard")
  assert(why(402, '{"error":{"message":"Insufficient credits"}}') == "OpenRouter did not write that down: Insufficient credits")
  assert(why(502, "<html>") == "OpenRouter did not write that down: it answered 502")
end
