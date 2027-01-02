--- @public
--- Image and audio attachments for prompts. [`Agent.Session.prompt`] takes them in `attachments`, and
--- `cosmic agent ask --image` and `--audio` load them from files. A model that supports the kind processes them
--- alongside the prompt text.
---
---     local Attachment = require("cosmic.agent.attachment")
---     local shot = assert(Attachment.from_file("screenshot.png"))
---     assert(agent:prompt("what is wrong with this page?", { shot }))
---
--- The kind is detected from the bytes ([`Mime.sniff`]), not the file name.
---
--- - Images: PNG, JPEG, GIF or WebP, up to 32 MiB on disk and 3.75 MiB when sent (5 MiB in base64, the common
---   provider limit). An image over 3.75 MiB or with a side over 2576 pixels is resized to at most 2576 pixels per
---   side as PNG or JPEG when that is smaller; Claude reads no more pixels than that, so it sees the same detail. For
---   an animation, resizing sends only the first frame. Decoding accepts at most 67108864 pixels and uses memory as
---   [`Image.decode`] does. Small text in a very long image cannot be read either way; split it into parts. A prompt
---   takes at most 20 images and 20 MiB total as sent.
--- - Audio: WAV, MP3, M4A, Ogg (Opus or Vorbis) or FLAC, up to 10 MiB. It is sent unchanged, and some models refuse
---   specific formats. A prompt takes at most 5 clips and 20 MiB total ([`Attachment.LIMITS`]).
---
--- The conversation stores an image as a Messages API `image` block in base64, and audio as an `input_audio` block
--- (OpenRouter's format). Each request resends them (the cache holds them), so many attachments increase input cost
--- in a long session. A request is limited to 32 MB, so a session keeps at most 24 MiB of attachments in base64
--- ([`Attachment.SESSION_MAX`]). A prompt that would exceed that limit fails; start a fresh session or send the
--- prompt without attachments.
---
--- [`cosmic.agent.openrouter`] sends an image as an `image_url` data URL; if a model does not accept images, the
--- provider returns an error. OpenRouter and Google ([`cosmic.agent.gemini`]) accept audio. The Messages API does
--- not, so a session using it refuses prompts with audio.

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
    --- Raw bytes to send (not base64): the original file or a resized image.
    data: Codec.Bytes
  end

  --- Per-prompt limits for one attachment kind.
  record Limits
    --- Maximum bytes for a single attachment.
    max_bytes: integer
    --- Maximum attachments of this kind in one prompt.
    max_count: integer
    --- Maximum total bytes for this kind in one prompt.
    max_total: integer
    --- Singular noun used in messages ("image", "clip").
    noun: string
    --- Human-readable `max_bytes` for refusal messages.
    size: string
    --- Error detail and conversion hint when a file does not match this kind.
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
  --- Maximum total base64 bytes of attachments in one session. Each request resends all of them, and a request is
  --- limited to 32 MB.
  SESSION_MAX: integer
end

Attachment.SESSION_MAX = 24 * 1024 * 1024

Attachment.LIMITS = {
  -- The API takes 5 MiB of base64, which is 3/4 of that in bytes.
  image = { max_bytes = (5 * 1024 * 1024 * 3) // 4, max_count = 20, max_total = 20 * 1024 * 1024, noun = "image",
    size = "3.75 MiB, which is 5 MiB in base64, the API limit",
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

--- OpenRouter audio format name for each media type.
local FORMATS <const>: {string: string} = { ["audio/wav"] = "wav", ["audio/mpeg"] = "mp3", ["audio/mp4"] = "m4a",
  ["audio/ogg"] = "ogg", ["audio/flac"] = "flac" }

--- Returns the limits for `kind`.
local function limits_of(kind: Attachment.Kind): Attachment.Limits
  return if kind == "audio" then Attachment.LIMITS.audio else Attachment.LIMITS.image end
end

--- Returns the refusal message for a file that does not match `kind` (or either kind when `kind` is nil).
local function not_of(kind?: Attachment.Kind): string
  if kind == "image" then return "not an image: " .. Attachment.LIMITS.image.convert end
  if kind == "audio" then return "not audio: " .. Attachment.LIMITS.audio.convert end
  return "neither an image (PNG, JPEG, GIF or WebP) nor audio (WAV, MP3, M4A, Ogg or FLAC)"
end

--- Maximum pixels per side for sent images. Claude 4.7 and newer read up to this size and downscale larger images
--- themselves; older models read 1568. Small text is lost at 1568, so this limit is used for all models.
local SIDE <const> = 2576

--- Maximum pixels per side accepted by the Messages API (3000 when a request carries more than 20 images).
local MAX_SIDE <const> = 8000

--- Maximum bytes for an image file on disk before resizing.
local MAX_FILE <const> = 32 * 1024 * 1024

--- Returns the failure for a file that exceeds `limits`.
local function too_big(limits: Attachment.Limits): Failure
  return Failure.new("the " .. limits.noun .. " is more than " .. String.counted(limits.max_bytes, "byte") .. " (" ..
      limits.size .. "): make it smaller")
end

--- Returns `item` ready to send, plus a failure if the image cannot be read or resized. A large image is replaced
--- only when the resized result is smaller than the original; an image that cannot be sent as-is may use the full
--- byte limit.
---
--- JPEGs are re-encoded as JPEG. Other formats use PNG to keep text sharp and preserve transparency, or a
--- high-quality JPEG. Lower-quality JPEG, or JPEG for a transparent image (composited over white), is used only when
--- the original cannot be sent as-is.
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
    -- PNG color type byte: 6 has an alpha channel, which opaque images omit.
    if not forced and png:byte(26) == 6 then return item, nil end
  end
  for _, quality in ipairs(if info.format == "jpeg" then { 85 } elseif forced then { 95, 85 } else { 95 } end) do
    local jpeg, jpeg_why = Image.encode(small, { format = "jpeg", quality = quality })
    if jpeg == nil then return item, jpeg_why end
    if #jpeg <= room then return { kind = "image", media_type = "image/jpeg", data = jpeg }, nil end
  end
  return item, nil
end

--- Returns an attachment from `data`, or nil and a failure. The media type is detected from the bytes. If `kind` is
--- given, the other kind is refused. Large images are resized as described in the module doc.
function Attachment.new(data: Codec.Bytes, kind?: Attachment.Kind): (Attachment.Item) | (nil, Failure)
  local sniffed = Mime.sniff(data)
  local found = if sniffed ~= nil then KINDS[sniffed] else nil end
  -- An MP4 file's track metadata can live at the end, which a file truncated at the read limit lacks.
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
      return nil, Failure.new("the image is more than " .. limits.size .. ", and it cannot be made smaller: " .. tostring(why))
    end
  end
  if #item.data > limits.max_bytes then
    return nil, too_big(limits)
  end
  return item
end

--- Reads `path` and returns an attachment using [`Attachment.new`], or nil and a failure.
function Attachment.from_file(path: string, kind?: Attachment.Kind): (Attachment.Item) | (nil, Failure)
  local most = if kind == "audio" then Attachment.LIMITS.audio.max_bytes else MAX_FILE end
  -- Read one byte past the limit to detect oversized files without reading the whole file.
  local data, why = Fs.read(path, most + 1)
  if data == nil then return nil, why end
  local item, item_why = Attachment.new(data, kind)
  if item == nil then return nil, Failure.about(item_why, path) end
  return item
end

--- Returns `item` as a conversation content block: an image as `{type = "image", source = {type = "base64", ...}}`
--- (Messages API form), or audio as `{type = "input_audio", input_audio = {data, format}}`.
function Attachment.block(item: Attachment.Item): {string: Json.Value}
  if item.kind == "audio" then
    return { type = "input_audio", input_audio = { data = Codec.base64(item.data), format = FORMATS[item.media_type] or "" } }
  end
  return { type = "image", source = { type = "base64", media_type = item.media_type, data = Codec.base64(item.data) } }
end

--- Calls `each` on every content block in `messages` (Messages API form), including blocks inside `tool_result`
--- content, stopping when `each` returns true. Returns true if `each` returned true. Tool results hold images shown
--- by a snippet ([`Host.show`]).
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

--- Returns true if any message in `messages` (Messages API form) contains an `input_audio` block.
function Attachment.holds_audio(messages: {Json.Value}): boolean
  return blocks(messages, function(block: {string: Json.Value}): boolean
    return block["type"] == "input_audio"
  end)
end

--- Returns the total base64 bytes of images and audio in `messages` (Messages API form), including tool results.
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

--- Checks whether `items` fit in a session alongside attachments already in `messages`. Returns true, or nil and a
--- failure if the total base64 size would exceed [`Attachment.SESSION_MAX`].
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

--- Checks whether `items` are valid for one prompt. Returns true, or nil and a failure if there are too many of a
--- kind, too many bytes, or an unsupported media type.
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
