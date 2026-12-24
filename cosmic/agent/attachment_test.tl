--- What a prompt carries beside its words: how a file or bytes are read, the block the conversation keeps, the limits
--- of each kind, and the provider that refuses a sound.

local agent_fixture = require("internal.build.agent_fixture")
local Attachment = require("cosmic.agent.attachment")
local Bench = require("cosmic.bench")
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Image = require("cosmic.image")
local Json = require("cosmic.json")
local Rand = require("cosmic.rand")
local Test = require("cosmic.test")

Test.policy{ env = { "TMPDIR" } }

local PNG <const> = "\137PNG\r\n\26\n" .. "rest"
local WAV <const> = "RIFF\0\0\0\0WAVEfmt "

local function has(text: string, part: string): boolean
  return text:find(part, 1, true) ~= nil
end

local function test_the_first_bytes_say_what_an_attachment_is()
  local png = assert(Attachment.new(PNG))
  assert(png.kind == "image" and png.media_type == "image/png")
  assert(assert(Attachment.new("\255\216\255\224jfif")).media_type == "image/jpeg")
  assert(assert(Attachment.new("GIF89a....")).media_type == "image/gif")
  assert(assert(Attachment.new("GIF87a....")).media_type == "image/gif")
  assert(assert(Attachment.new("RIFF\0\0\0\0WEBPVP8 ")).media_type == "image/webp")
  local wav = assert(Attachment.new(WAV))
  assert(wav.kind == "audio" and wav.media_type == "audio/wav")
  assert(assert(Attachment.new("ID3\4\0\0rest")).media_type == "audio/mpeg")
  assert(assert(Attachment.new("\255\251\144\0rest")).media_type == "audio/mpeg")
  local none, why = Attachment.new("hello")
  assert(none == nil and has(tostring(why), "neither an image") and has(tostring(why), "nor audio"), why)
  local aac, aac_why = Attachment.new("\255\241\80\128rest", "audio")
  assert(aac == nil and has(tostring(aac_why), "not audio") and has(tostring(aac_why), "none of WAV, MP3, M4A, Ogg (Opus or Vorbis) or FLAC"), aac_why)
end

local function test_a_kind_asked_for_refuses_the_other()
  local wave, wave_why = Attachment.new(WAV, "image")
  assert(wave == nil and has(tostring(wave_why), "not an image") and has(tostring(wave_why), "PNG, JPEG, GIF or WebP"), wave_why)
  local png, png_why = Attachment.new(PNG, "audio")
  assert(png == nil and has(tostring(png_why), "not audio"), png_why)
  assert(assert(Attachment.new(PNG, "image")).kind == "image")
end

local function test_one_that_is_too_big_is_refused()
  local big, why = Attachment.new(PNG .. string.rep("x", Attachment.LIMITS.image.max_bytes))
  assert(big == nil and has(tostring(why), "3.75 MiB"), why)
  local long, long_why = Attachment.new(WAV .. string.rep("x", Attachment.LIMITS.audio.max_bytes))
  assert(long == nil and has(tostring(long_why), "10 MiB"), long_why)
  -- An image as big as a sound may be is still too big.
  local wide, wide_why = Attachment.new(PNG .. string.rep("x", Attachment.LIMITS.image.max_bytes + 10))
  assert(wide == nil and has(tostring(wide_why), "image"), wide_why)
end

--- A picture of `width` by `height`, of one colour.
local function picture(width: integer, height: integer): Image.Pixels
  return { width = width, height = height, rgba = string.rep("\30\60\90\255", width * height) }
end

local function test_a_large_image_is_made_smaller()
  -- As a retina screen of 3840 by 2160 is: no side over 2576, and the same shape.
  local shot = assert(Attachment.new(assert(Image.encode(picture(3840, 2160)))))
  local info = assert(Image.info(shot.data))
  assert(shot.media_type == "image/png" and info.format == "png" and info.width == 2576 and info.height == 1449,
    ("%d x %d"):format(info.width, info.height))
  assert(assert(Image.decode(shot.data)).rgba:sub(1, 4) == "\30\60\90\255")
  -- A photo stays a JPEG.
  local photo = assert(Attachment.new(assert(Image.encode(picture(1000, 3000), { format = "jpeg" }))))
  local size = assert(Image.info(photo.data))
  assert(photo.media_type == "image/jpeg" and size.format == "jpeg" and size.width == 859 and size.height == 2576)
  -- A line keeps a pixel of its short side.
  local line = assert(Image.info(assert(Attachment.new(assert(Image.encode(picture(9000, 1))))).data))
  assert(line.width == 2576 and line.height == 1)
end

local function test_an_image_that_fits_is_sent_as_it_is()
  for _, side in ipairs({ 10, 2576 }) do
    local bytes = assert(Image.encode(picture(side, 20)))
    assert(assert(Attachment.new(bytes)).data == bytes, tostring(side))
  end
end

local function test_an_image_of_too_many_bytes_is_sent_as_a_jpeg()
  local bytes = assert(Image.encode({ width = 1200, height = 900, rgba = assert(Rand.entropy(1 << 20)):rep(5):sub(1, 1200 * 900 * 4) }))
  assert(#bytes > Attachment.LIMITS.image.max_bytes, tostring(#bytes))
  local path = agent_fixture.scratch() .. "/photo.png"
  assert(Fs.write(path, bytes))
  local sent = assert(Attachment.from_file(path, "image"))
  local info = assert(Image.info(sent.data))
  assert(sent.media_type == "image/jpeg" and info.width == 1200 and info.height == 900)
  assert(#sent.data <= Attachment.LIMITS.image.max_bytes)
  assert(Attachment.check({ sent }))
end

--- What is sent is never more bytes than the file, where that can go as it is.
local function test_an_image_that_would_grow_is_sent_as_it_is()
  -- A JPEG of so low a quality that a new one is larger.
  local noise = { width = 2600, height = 400, rgba = assert(Rand.entropy(1 << 20)):rep(4):sub(1, 2600 * 400 * 4) }
  local poor = assert(Image.encode(noise, { format = "jpeg", quality = 5 }))
  assert(assert(Attachment.new(poor)).data == poor)
  -- With a side the API takes, it stays; with a longer one it is made smaller, though that is more bytes.
  for _, long in ipairs({ 8000, 8001 }) do
    -- Black and white columns, whose edges become many greys.
    local row = assert(Rand.entropy(long)):gsub(".", function(byte: string): string
      return if byte < "\128" then "\0\0\0\255" else "\255\255\255\255" end
    end)
    local lines = { width = long, height = 60, rgba = row:rep(60) }
    local bytes = assert(Image.encode(lines))
    local sent = assert(Attachment.new(bytes)).data
    assert((sent == bytes) == (long == 8000), tostring(long))
    if long == 8001 then assert(#sent > #bytes and assert(Image.info(sent)).width == 2576) end
  end
end

--- A picture that could be sent as it is never becomes a JPEG that draws what is transparent over white, or one
--- without the colour of each pixel.
local function test_a_picture_that_is_no_photo_keeps_what_it_shows()
  local bytes = assert(Rand.entropy(1 << 20)):rep(4)
  local clear = assert(Image.encode({ width = 2700, height = 300, rgba = bytes:sub(1, 2700 * 300 * 4) }))
  local sent = assert(Attachment.new(clear))
  assert(#clear <= Attachment.LIMITS.image.max_bytes and sent.media_type == "image/png")
  local opaque = { width = 2700, height = 300, rgba = (bytes:sub(1, 2700 * 300 * 4):gsub("(...).", "%1\255")) }
  local shown = assert(Attachment.new(assert(Image.encode(opaque))))
  local small = assert(Image.resize(opaque, 2576, 286))
  assert(shown.media_type == "image/png" or shown.data == assert(Image.encode(small, { format = "jpeg", quality = 95 })))
end

local function test_a_damaged_image_past_the_limit_says_so()
  local bytes = assert(Image.encode({ width = 1200, height = 1200, rgba = assert(Rand.entropy(1 << 20)):rep(6):sub(1, 1200 * 1200 * 4) }))
  local none, why = Attachment.new(bytes:sub(1, #bytes - 100000))
  assert(none == nil and has(tostring(why), "can not be made smaller: image: "), why)
end

local function test_an_image_file_over_32_mib_is_refused()
  local none, why = Attachment.new(PNG .. string.rep("x", 32 * 1024 * 1024), "image")
  assert(none == nil and tostring(why) == "the image is more than 32 MiB: make it smaller", why)
end

local function test_an_mp4_past_the_limit_is_too_big_not_no_sound()
  -- Its tracks are told past the limit, where the read ends.
  local path = agent_fixture.scratch() .. "/long.m4a"
  assert(Fs.write(path, "\0\0\0\16ftypisom\0\0\0\0" .. string.rep("x", Attachment.LIMITS.audio.max_bytes) ..
      "hdlr\0\0\0\0\0\0\0\0soun"))
  local long, why = Attachment.from_file(path, "audio")
  assert(long == nil and has(tostring(why), "10 MiB") and not has(tostring(why), "not audio"), why)
  local any, any_why = Attachment.from_file(path)
  assert(any == nil and tostring(any_why) == tostring(why), any_why)
  local shot, shot_why = Attachment.from_file(path, "image")
  assert(shot == nil and has(tostring(shot_why), "not an image"), shot_why)
end

local function test_a_file_is_read_with_its_path_in_the_error()
  local dir = agent_fixture.scratch()
  local path = dir .. "/a.png"
  assert(Fs.write(path, PNG))
  local image = assert(Attachment.from_file(path))
  assert(image.media_type == "image/png" and image.data == PNG)
  assert(Fs.write(dir .. "/a.wav", WAV))
  assert(assert(Attachment.from_file(dir .. "/a.wav", "audio")).kind == "audio")
  local text = dir .. "/b.txt"
  assert(Fs.write(text, "words"))
  local none, why = Attachment.from_file(text, "image")
  assert(none == nil and has(tostring(why), text) and has(tostring(why), "not an image"), why)
  local gone, gone_why = Attachment.from_file(dir .. "/none.png")
  assert(gone == nil and has(tostring(gone_why), "none.png"), gone_why)
end

local function test_the_block_holds_the_bytes_in_base64()
  local image = assert(Json.encode(Attachment.block((assert(Attachment.new(PNG))))))
  assert(image == '{"source":{"data":"' .. Codec.base64(PNG) .. '","media_type":"image/png","type":"base64"},"type":"image"}',
    image)
  local sound = assert(Json.encode(Attachment.block((assert(Attachment.new(WAV))))))
  assert(sound == '{"input_audio":{"data":"' .. Codec.base64(WAV) .. '","format":"wav"},"type":"input_audio"}', sound)
end

local function test_each_sound_is_named_by_the_format_openrouter_takes()
  local sounds: {string: string} = {
    wav = WAV, mp3 = "ID3\4\0\0rest", flac = "fLaC\0\0\0\34", m4a = "\0\0\0\28ftypM4A \0\0\2\0",
    ogg = "OggS\0\2" .. string.rep("\0", 20) .. "\1\19OpusHead\1",
  }
  for format, data in pairs(sounds) do
    local item = assert(Attachment.new(data, "audio"))
    assert(Attachment.check({ item }))
    local text = assert(Json.encode(Attachment.block(item)))
    assert(has(text, '"format":"' .. format .. '"'), text)
  end
end

local function test_a_prompt_takes_at_most_twenty_images_and_five_clips()
  local image = assert(Attachment.new(PNG))
  local clip = assert(Attachment.new(WAV))
  local many: mut {Attachment.Item} = {}
  for i = 1, Attachment.LIMITS.image.max_count do
    many[i] = image
  end
  for _ = 1, Attachment.LIMITS.audio.max_count do
    many[#many + 1] = clip
  end
  assert(Attachment.check(many))
  many[#many + 1] = image
  local fits, why = Attachment.check(many)
  assert(not fits and has(tostring(why), "at most 20 images"), why)
  table.remove(many)
  many[#many + 1] = clip
  local loud, loud_why = Attachment.check(many)
  assert(not loud and has(tostring(loud_why), "at most 5 clips"), loud_why)
  local odd, odd_why = Attachment.check({ { kind = "image", media_type = "image/bmp", data = "x" } })
  assert(not odd and has(tostring(odd_why), "image/bmp"), odd_why)
  local mixed, mixed_why = Attachment.check({ { kind = "audio", media_type = "image/png", data = "x" } })
  assert(not mixed and has(tostring(mixed_why), "image/png"), mixed_why)
  local half: Attachment.Item = { kind = "audio", media_type = "audio/wav",
    data = WAV .. string.rep("x", Attachment.LIMITS.audio.max_bytes - #WAV) }
  local total, total_why = Attachment.check({ half, half, half })
  assert(not total and has(tostring(total_why), "in all"), total_why)
end

local function test_a_prompt_sends_its_attachments_after_the_words()
  local k = agent_fixture.kept({ agent_fixture.text_reply("a cat") })
  local ok, why = k.session:prompt("what is this?", { (assert(Attachment.new(PNG))) })
  assert(ok, why)
  local text = assert(Json.encode(agent_fixture.sent(k.api, 1)))
  assert(has(text, '"content":[{"text":"what is this?","type":"text"},{"source":{"data":"' .. Codec.base64(PNG) ..
      '","media_type":"image/png","type":"base64"},"type":"image"}]'), text)
  -- The words alone stay a string, with or without an empty list.
  local plain = agent_fixture.kept({ agent_fixture.text_reply("ok") })
  assert(plain.session:prompt("hi", {}))
  assert(has(assert(Json.encode(agent_fixture.sent(plain.api, 1))), '"content":"hi"'))
end

local function test_too_many_end_the_prompt_before_anything_is_kept()
  local k = agent_fixture.kept({ agent_fixture.text_reply("never") })
  local image = assert(Attachment.new(PNG))
  local many: mut {Attachment.Item} = {}
  for i = 1, Attachment.LIMITS.image.max_count + 1 do
    many[i] = image
  end
  local ok, why = k.session:prompt("look", many)
  assert(not ok and has(tostring(why), "at most 20"), why)
  assert(#k.session.messages == 0 and #k.api.sent == 0)
end

local function test_the_messages_api_takes_no_audio_and_keeps_nothing()
  local k = agent_fixture.kept({ agent_fixture.text_reply("never") })
  local ok, why = k.session:prompt("listen", { (assert(Attachment.new(WAV))) })
  assert(not ok and has(tostring(why), "takes no audio") and has(tostring(why), "--provider openrouter"), why)
  assert(#k.session.messages == 0 and #k.api.sent == 0)
  -- A session that already holds audio is refused before a request, not by the API each turn.
  local audio = Attachment.block((assert(Attachment.new(WAV))))
  local held = agent_fixture.kept({ agent_fixture.text_reply("never") }, {
    { role = "user", content = Json.array({ { type = "text", text = "listen" }, audio }) } })
  assert(held.session.holds_audio)
  local again, again_why = held.session:prompt("and now?")
  assert(not again and has(tostring(again_why), "holds audio") and has(tostring(again_why), "--provider openrouter") and
      has(tostring(again_why), "with cosmic agent ask") and not has(tostring(again_why), "--continue"), again_why)
  assert(#held.api.sent == 0)
  -- An image is no audio, on any provider.
  local plain = agent_fixture.kept({ agent_fixture.text_reply("ok") })
  assert(plain.session:prompt("hi", { (assert(Attachment.new(PNG))) }))
  assert(not plain.session.holds_audio)
end

local function test_a_session_past_its_total_refuses_more_and_keeps_nothing()
  local k = agent_fixture.kept({ agent_fixture.text_reply("ok") })
  -- The session already carries nearly all it may: one more image passes the total.
  local big = string.rep("A", Attachment.SESSION_MAX - 8)
  table.insert(k.session.messages, { role = "user", content = Json.array({ { type = "text", text = "look" },
    { type = "image", source = { type = "base64", media_type = "image/png", data = big } } }) })
  table.insert(k.session.messages, { role = "assistant", content = Json.array({ { type = "text", text = "seen" } }) })
  assert(Attachment.carried(k.session.messages) == #big)
  local ok, why = k.session:prompt("and this?", { (assert(Attachment.new(PNG))) })
  assert(not ok and has(tostring(why), "already carries") and has(tostring(why), "with cosmic agent ask") and not has(tostring(why), "--continue") and has(tostring(why), "32 MB"), why)
  assert(#k.session.messages == 2 and #k.api.sent == 0)
  -- Words alone add nothing, so they go on.
  local words, words_why = k.session:prompt("and now?")
  assert(words, words_why)
  assert(#k.api.sent == 1)
end

local function test_one_prompt_past_the_total_is_told_to_send_less()
  local image = assert(Attachment.new(PNG))
  local exact = Attachment.SESSION_MAX - ((#PNG + 2) // 3) * 4
  local held: {Json.Value} = { { role = "user", content = Json.array({
    { type = "input_audio", input_audio = { data = string.rep("A", exact), format = "wav" } } }) } }
  assert(Attachment.carried(held) == exact)
  -- At the total exactly, it fits.
  assert(Attachment.fits_session(held, { image }))
  local fresh, fresh_why = Attachment.fits_session({}, { { kind = "image", media_type = "image/png",
    data = string.rep("x", Attachment.SESSION_MAX) } })
  assert(not fresh and has(tostring(fresh_why), "send fewer") and not has(tostring(fresh_why), "--continue"), fresh_why)
end

local function test_an_image_in_a_tool_result_counts_toward_the_total()
  local data = string.rep("A", 100)
  local held: {Json.Value} = { { role = "user", content = Json.array({ { type = "tool_result", tool_use_id = "t1",
    content = Json.array({ { type = "text", text = "shot" },
      { type = "image", source = { type = "base64", media_type = "image/png", data = data } } }) } }) } }
  assert(Attachment.carried(held) == #data)
  assert(not Attachment.holds_audio(held))
  local heard: {Json.Value} = { { role = "user", content = Json.array({ { type = "tool_result", tool_use_id = "t2",
    content = Json.array({ { type = "input_audio", input_audio = { data = data, format = "wav" } } }) } }) } }
  assert(Attachment.holds_audio(heard) and Attachment.carried(heard) == #data)
  -- A tool result of text alone, as the agent writes them today, beside an image the user sent.
  local beside: {Json.Value} = { { role = "user", content = Json.array({
    { type = "tool_result", tool_use_id = "t3", content = "ok" },
    { type = "image", source = { type = "base64", media_type = "image/png", data = data } } }) } }
  assert(Attachment.carried(beside) == #data and not Attachment.holds_audio(beside))
end

-- A session gone on with asks this of its whole conversation, so it reads it and copies none
-- of it: a copy of each message made the agent loop quadratic (22 ms a request at 1000 messages).
local function bench_holds_audio_of_1000_messages(b: Bench.B)
  local history = agent_fixture.history(500, 100)
  b.reset()
  for _ = 1, b.n do
    assert(not Attachment.holds_audio(history))
  end
end
