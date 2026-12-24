--- @public
--- What a prompt carries beside its words: an image or a sound, as
--- [`Agent.Session.prompt`] takes them in its `attachments`, and `cosmic
--- agent ask --image` and `--audio` load them from files. A model that
--- takes the kind reads or hears it with the prompt's words.
---
---     local Attachment = require("cosmic.agent.attachment")
---     local shot = assert(Attachment.from_file("screenshot.png"))
---     assert(agent:prompt("what is wrong with this page?", { shot }))
---
--- The kind is found by the bytes ([`Mime.sniff`]), not by the name. An
--- image is PNG, JPEG, GIF or WebP, and at most 32 MiB; what is sent of it
--- is at most 3.75 MiB (5 MiB in base64, the most every provider takes for
--- one). One with a side over 2576 pixels, or over 3.75 MiB, is sent with
--- no side over 2576, as a PNG or a JPEG, where that is fewer bytes: Claude
--- reads no more pixels than that, so it sees the same. Of an animation
--- that sends the first frame, and it takes an image of at most 67108864
--- pixels, and memory as [`Image.decode`] does. Small text in a very long
--- picture can not be read either way: cut it in parts. A prompt takes at
--- most 20 images and 20 MiB of them as they are sent. A sound is WAV, MP3,
--- M4A, Ogg (Opus or Vorbis) or FLAC, and at most 10 MiB; it is sent as it
--- is, and some models refuse a format. A prompt takes at most 5 sounds and
--- 20 MiB of them ([`Attachment.LIMITS`]).
---
--- The conversation keeps an image as the Messages API writes it, a
--- block of type `image` with its bytes in base64, and a sound as a block
--- of type `input_audio` (the form OpenRouter takes); each request sends
--- them again (the cache holds them), so a long session that carries many
--- costs more input. A request takes at most 32 MB, so a session keeps at
--- most 24 MiB of them in base64 ([`Attachment.SESSION_MAX`]): a prompt
--- whose attachments would pass that is refused, and a fresh session (or
--- a prompt without them) goes on. [`cosmic.agent.openrouter`] sends an
--- image as an `image_url` of a data URL; a model there that takes no images is
--- refused by the provider, and the error says so. Only OpenRouter takes
--- sound: the Messages API takes none, so a session on it refuses a prompt
--- that carries one.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Image = require("cosmic.image")
local Json = require("cosmic.json")
local Mime = require("cosmic.mime")
local String = require("cosmic.string")

local record Attachment
  --- What an attachment is: a picture the model reads, or a sound it hears.
  enum Kind
    "image"
    "audio"
  end

  --- An attachment: its bytes and what they are.
  record Item
    --- Its kind, from its media type.
    kind: Attachment.Kind
    --- `image/png`, `image/jpeg`, `image/gif`, `image/webp`, `audio/wav`, `audio/mpeg`, `audio/mp4`, `audio/ogg`
    --- or `audio/flac`.
    media_type: string
    --- The bytes to send (not base64): the file's, or those of a large
    --- image made smaller.
    data: string
  end

  --- What one kind may be, in one prompt.
  record Limits
    --- The most bytes one may be.
    max_bytes: integer
    --- The most one prompt may carry.
    max_count: integer
    --- The most bytes those of one prompt may be, all together.
    max_total: integer
    --- The kind's name for one, in messages ("image", "clip").
    noun: string
    --- How much `max_bytes` is, in words, for a message that refuses one.
    size: string
    --- What to do with a file that is not of the kind.
    convert: string
  end

  --- The limits of each kind.
  record Kinds
    --- An image's.
    image: Attachment.Limits
    --- A sound's.
    audio: Attachment.Limits
  end

  --- The limits of each kind.
  LIMITS: Attachment.Kinds
  --- The most bytes of base64 the images and sounds of one session may be, all together: each request sends them
  --- all again, and a request takes at most 32 MB.
  SESSION_MAX: integer
end

Attachment.SESSION_MAX = 24 * 1024 * 1024

Attachment.LIMITS = {
  -- The API takes 5 MiB of base64, which is 3/4 of that in bytes.
  image = { max_bytes = (5 * 1024 * 1024 * 3) // 4, max_count = 20, max_total = 20 * 1024 * 1024, noun = "image",
    size = "3.75 MiB, which is 5 MiB in base64, the API's most",
    convert = "it is none of PNG, JPEG, GIF or WebP (convert it, for example to PNG)" },
  audio = { max_bytes = 10 * 1024 * 1024, max_count = 5, max_total = 20 * 1024 * 1024, noun = "clip",
    size = "10 MiB", convert = "it is none of WAV, MP3, M4A, Ogg (Opus or Vorbis) or FLAC (convert it, for example with `ffmpeg -i in.wma out.mp3`)" },
}

--- The kind of each media type an attachment may be.
local KINDS <const>: {string: Attachment.Kind} = {
  ["image/png"] = "image", ["image/jpeg"] = "image", ["image/gif"] = "image", ["image/webp"] = "image",
  ["audio/wav"] = "audio", ["audio/mpeg"] = "audio", ["audio/mp4"] = "audio", ["audio/ogg"] = "audio",
  ["audio/flac"] = "audio",
}

--- The format OpenRouter names a sound of each media type by.
local FORMATS <const>: {string: string} = { ["audio/wav"] = "wav", ["audio/mpeg"] = "mp3", ["audio/mp4"] = "m4a",
  ["audio/ogg"] = "ogg", ["audio/flac"] = "flac" }

--- The limits of `kind`.
local function limits_of(kind: Attachment.Kind): Attachment.Limits
  return if kind == "audio" then Attachment.LIMITS.audio else Attachment.LIMITS.image end
end

--- What a file not of `kind` (or of neither, where nil) is called in a refusal.
local function not_of(kind?: Attachment.Kind): string
  if kind == "image" then return "not an image: " .. Attachment.LIMITS.image.convert end
  if kind == "audio" then return "not audio: " .. Attachment.LIMITS.audio.convert end
  return "neither an image (PNG, JPEG, GIF or WebP) nor audio (WAV, MP3, M4A, Ogg or FLAC)"
end

--- The most pixels of a side that are sent. The Claude models from 4.7 on read this many, and make a larger image
--- smaller themselves; the older ones read 1568. Small text is lost at 1568, so it is this for all of them.
local SIDE <const> = 2576

--- The most pixels of a side that the Messages API takes; 3000 where a request carries over 20 images.
local MAX_SIDE <const> = 8000

--- The most bytes an image's file may be, which is made smaller before it is sent.
local MAX_FILE <const> = 32 * 1024 * 1024

--- What a file past `limits` is refused with.
local function too_big(limits: Attachment.Limits): Failure
  return Failure.new("the " .. limits.noun .. " is more than " .. String.counted(limits.max_bytes, "byte") .. " (" ..
      limits.size .. "): make it smaller")
end

--- `item` as it is sent, and why it could not be made smaller, where it could not be read. A large one is made
--- smaller where that is fewer bytes than the file, and else it stays as it is; one that can not be sent as it is
--- may take all that the limit allows. A photo that is a JPEG is a JPEG again. Any other is a PNG, which keeps text
--- sharp and what is transparent, or a JPEG with the colour of each pixel. A plain JPEG, or one of a picture that is
--- not opaque, which is then over white, is only for a file that can not be sent as it is.
local function shrunk(item: Attachment.Item): (Attachment.Item, Failure?)
  local most = Attachment.LIMITS.image.max_bytes
  local info, info_why = Image.info(item.data)
  if info == nil then return item, info_why end
  local longest = math.max(info.width, info.height)
  if longest <= SIDE and #item.data <= most then return item, nil end
  local whole, why = Image.decode(item.data)
  if whole == nil then return item, why end
  local scale = math.min(1.0, SIDE / longest)
  local small, small_why = Image.resize(whole, math.max(1, math.floor((whole.width * scale) + 0.5)),
    math.max(1, math.floor((whole.height * scale) + 0.5)))
  if small == nil then return item, small_why end
  local forced = longest > MAX_SIDE or #item.data > most
  local room = if forced then most else #item.data - 1 end
  if info.format ~= "jpeg" then
    local png, png_why = Image.encode(small)
    if png == nil then return item, png_why end
    if #png <= room then return { kind = "image", media_type = "image/png", data = png }, nil end
    -- The kind of a PNG's pixels: 6 has an alpha, which one that is all opaque is written without.
    if not forced and png:byte(26) == 6 then return item, nil end
  end
  for _, quality in ipairs(if info.format == "jpeg" then { 85 } elseif forced then { 95, 85 } else { 95 } end) do
    local jpeg, jpeg_why = Image.encode(small, { format = "jpeg", quality = quality })
    if jpeg == nil then return item, jpeg_why end
    if #jpeg <= room then return { kind = "image", media_type = "image/jpeg", data = jpeg }, nil end
  end
  return item, nil
end

--- The attachment `data` is, or nil and why: its media type is read from its bytes. Where `kind` is given, an
--- attachment of the other kind is refused. A large image is made smaller, as the module says.
function Attachment.new(data: string, kind?: Attachment.Kind): (Attachment.Item) | (nil, Failure)
  local sniffed = Mime.sniff(data)
  local found = if sniffed ~= nil then KINDS[sniffed] else nil end
  -- What an MP4 file holds may be told at its end, which a file cut at the limit lacks.
  local sound = Attachment.LIMITS.audio
  if sniffed == nil and kind ~= "image" and #data > sound.max_bytes and data:sub(5, 8) == "ftyp" then
    return nil, too_big(sound)
  end
  if sniffed == nil or found == nil or (kind ~= nil and found ~= kind) then
    return nil, Failure.new(not_of(kind))
  end
  local limits = limits_of(found)
  local item: Attachment.Item = { kind = found, media_type = sniffed, data = data }
  if found == "image" then
    if #data > MAX_FILE then
      return nil, Failure.new("the image is more than 32 MiB: make it smaller")
    end
    local why: Failure? = nil
    item, why = shrunk(item)
    if why ~= nil and #item.data > limits.max_bytes then
      return nil, Failure.new("the image is more than " .. limits.size .. ", and it can not be made smaller: " .. tostring(why))
    end
  end
  if #item.data > limits.max_bytes then
    return nil, too_big(limits)
  end
  return item
end

--- The attachment the file at `path` is, or nil and why, as [`Attachment.new`] reads its bytes.
function Attachment.from_file(path: string, kind?: Attachment.Kind): (Attachment.Item) | (nil, Failure)
  local most = if kind == "audio" then Attachment.LIMITS.audio.max_bytes else MAX_FILE end
  -- One byte past the most tells a file that is too big without reading all of it.
  local data, why = Fs.read(path, most + 1)
  if data == nil then return nil, why end
  local item, item_why = Attachment.new(data, kind)
  if item == nil then return nil, Failure.about(item_why, path) end
  return item
end

--- The attachment as the content block the conversation keeps: an image as the Messages API's
--- `{type = "image", source = {type = "base64", ...}}`, a sound as `{type = "input_audio", input_audio = {data, format}}`.
function Attachment.block(item: Attachment.Item): Json.Value
  if item.kind == "audio" then
    return { type = "input_audio", input_audio = { data = Codec.base64(item.data), format = FORMATS[item.media_type] or "" } }
  end
  return { type = "image", source = { type = "base64", media_type = item.media_type, data = Codec.base64(item.data) } }
end

--- Calls `each` with each content block of the conversation's `messages` (the Messages API's form), and with each
--- block inside a `tool_result`'s content, until `each` returns true: true where it did. A tool result holds text
--- alone today, but one that holds an image (an MCP server's, say) is counted as it comes.
local function blocks(messages: {Json.Value}, each: function(block: {string: Json.Value}): boolean): boolean
  local function walk(content?: Json.Value): boolean
    for _, b in ipairs(Json.array_of(content) or {}) do
      local block = Json.object_of(b)
      if block ~= nil then
        if each(block) then return true end
        if block["type"] == "tool_result" and walk(block["content"]) then return true end
      end
    end
    return false
  end
  for _, entry in ipairs(messages) do
    local message = Json.object_of(entry)
    if walk(message and message["content"]) then return true end
  end
  return false
end

--- Whether any of the conversation's `messages` (the Messages API's form) holds an `input_audio` block: a sound.
function Attachment.holds_audio(messages: {Json.Value}): boolean
  return blocks(messages, function(block: {string: Json.Value}): boolean
    return block["type"] == "input_audio"
  end)
end

--- The bytes of base64 the images and sounds of the conversation's `messages` (the Messages API's form) hold, those
--- of a tool's result included.
function Attachment.carried(messages: {Json.Value}): integer
  local total = 0
  local _ = blocks(messages, function(block: {string: Json.Value}): boolean
    local kind = block["type"]
    local held: Json.Value? = nil
    if kind == "image" then
      local source = Json.object_of(block["source"])
      held = source and source["data"]
    elseif kind == "input_audio" then
      local heard = Json.object_of(block["input_audio"])
      held = heard and heard["data"]
    end
    if held is string then total = total + #held end
    return false
  end)
  return total
end

--- Whether `items` may join a session whose `messages` already carry images or sounds: true, or nil and why, where
--- all of them in base64 would pass [`Attachment.SESSION_MAX`].
function Attachment.fits_session(messages: {Json.Value}, items: {Attachment.Item}): (true) | (nil, Failure)
  if #items == 0 then return true end
  local held = Attachment.carried(messages)
  local adding = 0
  for _, item in ipairs(items) do
    adding = adding + ((#item.data + 2) // 3) * 4
  end
  if held + adding <= Attachment.SESSION_MAX then return true end
  if held == 0 then
    return nil, Failure.new("the images and clips are " .. String.counted(adding, "byte") .. " in base64, and a session keeps " ..
        "at most " .. String.counted(Attachment.SESSION_MAX, "byte") .. " of them, since each request sends them all " ..
        "again and a request takes at most 32 MB: send fewer or smaller ones")
  end
  return nil, Failure.new("the session already carries " .. String.counted(held, "byte") .. " of images and clips in base64, " ..
      "and these add " .. String.counted(adding, "byte") .. ": a session keeps at most " ..
      String.counted(Attachment.SESSION_MAX, "byte") .. ", since each request sends them all again and a request " ..
      "takes at most 32 MB; start a fresh session for them with cosmic agent ask, or go on without them")
end

--- Whether `items` may go with one prompt: true, or nil and why (too many of a kind, too many bytes, or a media
--- type no kind takes).
function Attachment.check(items: {Attachment.Item}): (true) | (nil, Failure)
  local counts: mut {string: integer} = {}
  for _, item in ipairs(items) do
    counts[item.kind] = (counts[item.kind] or 0) + 1
  end
  local kinds: {Attachment.Kind} = { "image", "audio" }
  for _, kind in ipairs(kinds) do
    local limits, count = limits_of(kind), counts[kind] or 0
    if count > limits.max_count then
      return nil, Failure.new("a prompt takes at most " .. String.counted(limits.max_count, limits.noun) .. ", not " ..
          tostring(count))
    end
  end
  local totals: mut {string: integer} = {}
  for i, item in ipairs(items) do
    local kind = KINDS[item.media_type]
    if kind == nil or kind ~= item.kind then
      return nil, Failure.new("attachment " .. tostring(i) .. " is " .. item.media_type .. ": use image/png, image/jpeg, " ..
          "image/gif, image/webp, audio/wav, audio/mpeg, audio/mp4, audio/ogg or audio/flac")
    end
    local limits = limits_of(kind)
    if #item.data > limits.max_bytes then
      return nil, Failure.new(limits.noun .. " " .. tostring(i) .. " is " .. String.counted(#item.data, "byte") .. "; the most is " ..
          String.counted(limits.max_bytes, "byte"))
    end
    local total = (totals[kind] or 0) + #item.data
    totals[kind] = total
    if total > limits.max_total then
      return nil, Failure.new("the " .. limits.noun .. "s are more than " .. String.counted(limits.max_total, "byte") ..
          " in all")
    end
  end
  return true
end

return Attachment
