--- The sound a prompt carries: how a file or bytes are read, the block the conversation keeps, and the provider that refuses it.

local agent_fixture = require("build.agent_fixture")
local Audio = require("cosmic.agent.audio")
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Test = require("cosmic.test")

Test.policy{ env = { "TMPDIR" } }

local WAV <const> = "RIFF\0\0\0\0WAVEfmt "

local function has(text: string, part: string): boolean
  return text:find(part, 1, true) ~= nil
end

local function test_the_first_bytes_say_what_a_clip_is()
  assert(assert(Audio.new(WAV)).format == "wav")
  assert(assert(Audio.new("ID3\4\0\0rest")).format == "mp3")
  assert(assert(Audio.new("\255\251\144\0rest")).format == "mp3")
  local aac, aac_why = Audio.new("\255\241\80\128rest")
  assert(aac == nil and has(aac_why, "not audio"), aac_why)
  local none, why = Audio.new("hello")
  assert(none == nil and has(why, "neither WAV nor MP3"), why)
  local png, png_why = Audio.new("\137PNG\r\n\26\nrest")
  assert(png == nil and has(png_why, "not audio"), png_why)
end

local function test_a_clip_that_is_too_big_is_refused()
  local big, why = Audio.new(WAV .. string.rep("x", Audio.MAX_BYTES))
  assert(big == nil and has(why, "10 MiB"), why)
end

local function test_a_file_is_read_with_its_path_in_the_error()
  local dir = agent_fixture.scratch()
  local path = dir .. "/a.wav"
  assert(Fs.write(path, WAV))
  local clip = assert(Audio.from_file(path))
  assert(clip.format == "wav" and clip.data == WAV)
  local text = dir .. "/b.txt"
  assert(Fs.write(text, "words"))
  local none, why = Audio.from_file(text)
  assert(none == nil and has(why, text) and has(why, "not audio"), why)
end

local function test_the_block_holds_the_bytes_in_base64()
  local text = assert(Json.encode(Audio.block((assert(Audio.new(WAV))))))
  assert(text == '{"input_audio":{"data":"' .. Codec.base64(WAV) .. '","format":"wav"},"type":"input_audio"}', text)
end

local function test_a_prompt_takes_at_most_five_clips_and_twenty_mib()
  local clip = assert(Audio.new(WAV))
  local many: mut {Audio.Clip} = {}
  for i = 1, Audio.MAX_COUNT do
    many[i] = clip
  end
  assert(Audio.check(many))
  many[#many + 1] = clip
  local fits, why = Audio.check(many)
  assert(not fits and has(why, "at most 5"), why)
  local odd, odd_why = Audio.check({ { format = "ogg", data = "x" } })
  assert(not odd and has(odd_why, "ogg"), odd_why)
  local half = { format = "wav", data = WAV .. string.rep("x", Audio.MAX_BYTES - #WAV) }
  local total, total_why = Audio.check({ half, half, half })
  assert(not total and has(total_why, "in all"), total_why)
end

local function test_the_messages_api_takes_no_audio_and_keeps_nothing()
  local k = agent_fixture.kept({ agent_fixture.text_reply("never") })
  local ok, why = k.session:prompt("listen", nil, { (assert(Audio.new(WAV))) })
  assert(not ok and has(why, "takes no audio") and has(why, "--provider openrouter"), why)
  assert(#k.session.messages == 0 and #k.api.sent == 0)
  -- A session that already holds audio is refused before a request, not by the API each turn.
  local held = agent_fixture.kept({ agent_fixture.text_reply("never") })
  local audio = Audio.block((assert(Audio.new(WAV))))
  held.session.messages[1] = { role = "user", content = Json.array({ { type = "text", text = "listen" }, audio }) }
  assert(Audio.held(held.session.messages))
  local again, again_why = held.session:prompt("and now?")
  assert(not again and has(again_why, "holds audio") and has(again_why, "--provider openrouter"), again_why)
  assert(#held.api.sent == 0)
  -- No clips is no audio, on any provider.
  local plain = agent_fixture.kept({ agent_fixture.text_reply("ok") })
  assert(plain.session:prompt("hi", nil, {}))
end
