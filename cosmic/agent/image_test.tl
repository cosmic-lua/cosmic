--- The image a prompt carries: how a file or bytes are read, and the block the Messages API takes.

local agent_fixture = require("build.agent_fixture")
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Image = require("cosmic.agent.image")
local Json = require("cosmic.json")
local Test = require("cosmic.test")

Test.policy{ env = { "TMPDIR" } }

local PNG <const> = "\137PNG\r\n\26\n" .. "rest"

local function has(text: string, part: string): boolean
  return text:find(part, 1, true) ~= nil
end

local function test_the_first_bytes_say_what_an_image_is()
  assert(assert(Image.new(PNG)).media_type == "image/png")
  assert(assert(Image.new("\255\216\255\224jfif")).media_type == "image/jpeg")
  assert(assert(Image.new("GIF89a....")).media_type == "image/gif")
  assert(assert(Image.new("GIF87a....")).media_type == "image/gif")
  assert(assert(Image.new("RIFF\0\0\0\0WEBPVP8 ")).media_type == "image/webp")
  local none, why = Image.new("hello")
  assert(none == nil and has(why, "PNG, JPEG, GIF or WebP"), why)
  local wave, wave_why = Image.new("RIFF\0\0\0\0WAVEfmt ")
  assert(wave == nil and has(wave_why, "not an image"), wave_why)
end

local function test_an_image_that_is_too_big_is_refused()
  local big, why = Image.new(PNG .. string.rep("x", Image.MAX_BYTES))
  assert(big == nil and has(why, "3.75 MiB"), why)
end

local function test_a_file_is_read_with_its_path_in_the_error()
  local dir = agent_fixture.scratch()
  local path = dir .. "/a.png"
  assert(Fs.write(path, PNG))
  local image = assert(Image.from_file(path))
  assert(image.media_type == "image/png" and image.data == PNG)
  local text = dir .. "/b.txt"
  assert(Fs.write(text, "words"))
  local none, why = Image.from_file(text)
  assert(none == nil and has(why, text) and has(why, "not an image"), why)
  local gone, gone_why = Image.from_file(dir .. "/none.png")
  assert(gone == nil and has(gone_why, "none.png"), gone_why)
end

local function test_the_block_holds_the_bytes_in_base64()
  local image = assert(Image.new(PNG))
  local text = assert(Json.encode(Image.block(image)))
  assert(text == '{"source":{"data":"' .. Codec.base64(PNG) .. '","media_type":"image/png","type":"base64"},"type":"image"}',
    text)
end

local function test_a_prompt_takes_at_most_twenty_images()
  local image = assert(Image.new(PNG))
  local many: mut {Image.Picture} = {}
  for i = 1, Image.MAX_COUNT do
    many[i] = image
  end
  assert(Image.check(many))
  many[#many + 1] = image
  local fits, why = Image.check(many)
  assert(not fits and has(why, "at most 20"), why)
  local odd, odd_why = Image.check({ { media_type = "image/bmp", data = "x" } })
  assert(not odd and has(odd_why, "image/bmp"), odd_why)
end

local function test_a_prompt_sends_its_images_after_the_words()
  local k = agent_fixture.kept({ agent_fixture.text_reply("a cat") })
  local s = k.session
  local ok, why = s:prompt("what is this?", { (assert(Image.new(PNG))) })
  assert(ok, why)
  local first = agent_fixture.sent(k.api, 1)
  local text = assert(Json.encode(first))
  assert(has(text, '"content":[{"text":"what is this?","type":"text"},{"source":{"data":"' .. Codec.base64(PNG) ..
      '","media_type":"image/png","type":"base64"},"type":"image"}]'), text)
  -- The words alone stay a string, with or without an empty list of images.
  local plain = agent_fixture.kept({ agent_fixture.text_reply("ok") })
  assert(plain.session:prompt("hi", {}))
  assert(has(assert(Json.encode(agent_fixture.sent(plain.api, 1))), '"content":"hi"'))
end

local function test_too_many_images_end_the_prompt_before_anything_is_kept()
  local k = agent_fixture.kept({ agent_fixture.text_reply("never") })
  local image = assert(Image.new(PNG))
  local many: mut {Image.Picture} = {}
  for i = 1, Image.MAX_COUNT + 1 do
    many[i] = image
  end
  local ok, why = k.session:prompt("look", many)
  assert(not ok and has(why, "at most 20"), why)
  assert(#k.session.messages == 0 and #k.api.sent == 0)
end
