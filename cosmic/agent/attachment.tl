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
--- The kind is found by the first bytes ([`Mime.sniff`]), not by the
--- name. An image is PNG, JPEG, GIF or WebP, and at most 3.75 MiB (5 MiB
--- in base64, the most the Messages API takes for one); a prompt takes at
--- most 20 images and 20 MiB of them. A sound is WAV or MP3, and at most
--- 10 MiB; a prompt takes at most 5 sounds and 20 MiB of them
--- ([`Attachment.LIMITS`]).
---
--- The conversation keeps an image as the Messages API writes it, a
--- block of type `image` with its bytes in base64, and a sound as a block
--- of type `input_audio` (the form OpenRouter takes); each request sends
--- them again (the cache holds them), so a long session that carries many
--- costs more input. [`cosmic.agent.openrouter`] sends an image as an
--- `image_url` of a data URL; a model there that takes no images is
--- refused by the provider, and the error says so. Only OpenRouter takes
--- sound: the Messages API takes none, so a session on it refuses a prompt
--- that carries one.

local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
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
    --- `image/png`, `image/jpeg`, `image/gif`, `image/webp`, `audio/wav` or `audio/mpeg`.
    media_type: string
    --- The file's bytes, as they are (not base64).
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
end

Attachment.LIMITS = {
  -- The API takes 5 MiB of base64, which is 3/4 of that in bytes.
  image = { max_bytes = 5 * 1024 * 1024 * 3 // 4, max_count = 20, max_total = 20 * 1024 * 1024, noun = "image",
    size = "3.75 MiB, which is 5 MiB in base64, the API's most",
    convert = "it is none of PNG, JPEG, GIF or WebP (convert it, for example to PNG)" },
  audio = { max_bytes = 10 * 1024 * 1024, max_count = 5, max_total = 20 * 1024 * 1024, noun = "clip",
    size = "10 MiB", convert = "it is neither WAV nor MP3 (convert it, for example with `ffmpeg -i in.m4a out.mp3`)" },
}

--- The kind of each media type an attachment may be.
local KINDS <const>: {string: Attachment.Kind} = {
  ["image/png"] = "image", ["image/jpeg"] = "image", ["image/gif"] = "image", ["image/webp"] = "image",
  ["audio/wav"] = "audio", ["audio/mpeg"] = "audio",
}

--- The format OpenRouter names a sound of each media type by.
local FORMATS <const>: {string: string} = { ["audio/wav"] = "wav", ["audio/mpeg"] = "mp3" }

--- The limits of `kind`.
local function limits_of(kind: Attachment.Kind): Attachment.Limits
  return if kind == "audio" then Attachment.LIMITS.audio else Attachment.LIMITS.image end
end

--- What a file not of `kind` (or of neither, where nil) is called in a refusal.
local function not_of(kind?: Attachment.Kind): string
  if kind == "image" then return "not an image: " .. Attachment.LIMITS.image.convert end
  if kind == "audio" then return "not audio: " .. Attachment.LIMITS.audio.convert end
  return "neither an image (PNG, JPEG, GIF or WebP) nor audio (WAV or MP3)"
end

--- The attachment `data` is, or nil and why: its media type is read from its first bytes. Where `kind` is given, an
--- attachment of the other kind is refused.
function Attachment.new(data: string, kind?: Attachment.Kind): Attachment.Item?, string
  local sniffed = Mime.sniff(data)
  local found = if sniffed ~= nil then KINDS[sniffed] else nil end
  if sniffed == nil or found == nil or (kind ~= nil and found ~= kind) then
    return nil, not_of(kind)
  end
  local limits = limits_of(found)
  if #data > limits.max_bytes then
    return nil, "the " .. limits.noun .. " is more than " .. String.counted(limits.max_bytes, "byte") .. " (" ..
      limits.size .. "): make it smaller"
  end
  return { kind = found, media_type = sniffed, data = data }, ""
end

--- The attachment the file at `path` is, or nil and why, as [`Attachment.new`] reads its bytes.
function Attachment.from_file(path: string, kind?: Attachment.Kind): Attachment.Item?, string
  local most = if kind ~= nil then limits_of(kind).max_bytes
    else math.max(Attachment.LIMITS.image.max_bytes, Attachment.LIMITS.audio.max_bytes) end
  -- One byte past the most tells a file that is too big without reading all of it.
  local data, why = Fs.read(path, most + 1)
  if data == nil then return nil, tostring(why) end
  local item, item_why = Attachment.new(data, kind)
  if item == nil then return nil, path .. ": " .. item_why end
  return item, ""
end

--- The attachment as the content block the conversation keeps: an image as the Messages API's
--- `{type = "image", source = {type = "base64", ...}}`, a sound as `{type = "input_audio", input_audio = {data, format}}`.
function Attachment.block(item: Attachment.Item): Json.Value
  if item.kind == "audio" then
    return { type = "input_audio", input_audio = { data = Codec.base64(item.data), format = FORMATS[item.media_type] or "" } }
  end
  return { type = "image", source = { type = "base64", media_type = item.media_type, data = Codec.base64(item.data) } }
end

--- Whether any of the conversation's `messages` (the Messages API's form) holds an `input_audio` block: a sound.
function Attachment.holds_audio(messages: {Json.Value}): boolean
  for _, entry in ipairs(messages) do
    local message, _ = Json.to_object(entry)
    local blocks = Json.array_of(message and message["content"])
    for _, b in ipairs(blocks or {}) do
      local block, _ = Json.to_object(b)
      if block ~= nil and block["type"] == "input_audio" then return true end
    end
  end
  return false
end

--- Whether `items` may go with one prompt: true, or false and why (too many of a kind, too many bytes, or a media
--- type no kind takes).
function Attachment.check(items: {Attachment.Item}): boolean, string
  local counts: mut {string: integer} = {}
  for _, item in ipairs(items) do
    counts[item.kind] = (counts[item.kind] or 0) + 1
  end
  local kinds: {Attachment.Kind} = { "image", "audio" }
  for _, kind in ipairs(kinds) do
    local limits, count = limits_of(kind), counts[kind] or 0
    if count > limits.max_count then
      return false, "a prompt takes at most " .. String.counted(limits.max_count, limits.noun) .. ", not " ..
        tostring(count)
    end
  end
  local totals: mut {string: integer} = {}
  for i, item in ipairs(items) do
    local kind = KINDS[item.media_type]
    if kind == nil or kind ~= item.kind then
      return false, "attachment " .. tostring(i) .. " is " .. item.media_type .. ": use image/png, image/jpeg, " ..
        "image/gif, image/webp, audio/wav or audio/mpeg"
    end
    local limits = limits_of(kind)
    if #item.data > limits.max_bytes then
      return false, limits.noun .. " " .. tostring(i) .. " is " .. String.counted(#item.data, "byte") .. "; the most is " ..
        String.counted(limits.max_bytes, "byte")
    end
    local total = (totals[kind] or 0) + #item.data
    totals[kind] = total
    if total > limits.max_total then
      return false, "the " .. limits.noun .. "s are more than " .. String.counted(limits.max_total, "byte") ..
        " in all"
    end
  end
  return true, ""
end

return Attachment
