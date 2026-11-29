--- @public
--- A sound a prompt carries: what [`Agent.Session.prompt`] takes as its
--- `audio`, and `cosmic agent ask --audio` loads from a file. A model
--- that takes audio hears it with the prompt's words. Only
--- [`cosmic.agent.openrouter`] sends it: the Messages API takes no audio, so
--- a session on that provider refuses a prompt that carries it.
---
---     local Audio = require("cosmic.agent.audio")
---     local clip = assert(Audio.from_file("memo.wav"))
---     assert(agent:prompt("what does the speaker ask for?", nil, { clip }))
---
--- A clip is WAV or MP3, found by its first bytes, not by its name, and at
--- most 10 MiB. A prompt takes at most 5 clips and 20 MiB in all. The
--- conversation keeps a clip as a block of type `input_audio` with its
--- bytes in base64 (the form OpenRouter takes), and each request sends it
--- again, so a long session that carries many clips costs more input.

local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local String = require("cosmic.string")

local record Audio
  --- A clip: its bytes and what they are.
  record Clip
    --- `wav` or `mp3`.
    format: string
    --- The file's bytes, as they are (not base64).
    data: string
  end

  --- The most bytes one clip may be.
  MAX_BYTES: integer
  --- The most clips one prompt may carry.
  MAX_COUNT: integer
  --- The most bytes the clips of one prompt may be, all together.
  MAX_TOTAL: integer
  --- The clip the file at `path` is, or nil and why.
  from_file: function(path: string): Audio.Clip?, string
  --- The clip `data` is, or nil and why: its format is read from its first bytes.
  new: function(data: string): Audio.Clip?, string
  --- The clip as the content block the conversation keeps: `{type = "input_audio", input_audio = {data, format}}`.
  block: function(clip: Audio.Clip): Json.Value
  --- Whether any of the conversation's `messages` (the Messages API's form) holds an `input_audio` block.
  held: function(messages: {Json.Value}): boolean
  --- Whether a prompt may carry `clips`: true, or false and why (too many, too long in bytes, or not WAV or MP3).
  check: function(clips: {Audio.Clip}): boolean, string
end

Audio.MAX_BYTES = 10 * 1024 * 1024
Audio.MAX_COUNT = 5
Audio.MAX_TOTAL = 20 * 1024 * 1024

--- What the first bytes of `data` say it is, `wav` or `mp3`, or nil.
local function sniff(data: string): string?
  if data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WAVE" then return "wav" end
  if data:sub(1, 3) == "ID3" then return "mp3" end
  -- A frame without a tag starts with eleven set bits, then a version (not the reserved 1) and a layer
  -- (not 0, which ADTS AAC has).
  local first, second = data:byte(1, 2)
  if first == 255 and second ~= nil and second >= 224 and (second >> 3) & 3 ~= 1 and (second >> 1) & 3 ~= 0 then
    return "mp3"
  end
  return nil
end

--- The clip `data` is, or nil and why: its format is read from its first bytes.
function Audio.new(data: string): Audio.Clip?, string
  local format = sniff(data)
  if format == nil then
    return nil, "not audio: it is neither WAV nor MP3 (convert it, for example with `ffmpeg -i in.m4a out.mp3`)"
  end
  if #data > Audio.MAX_BYTES then
    return nil, "the clip is more than " .. String.counted(Audio.MAX_BYTES, "byte") .. " (10 MiB): make it shorter"
  end
  return { format = format, data = data }, ""
end

--- The clip the file at `path` is, or nil and why.
function Audio.from_file(path: string): Audio.Clip?, string
  -- One byte past the most tells a file that is too big without reading all of it.
  local data, why = Fs.read(path, Audio.MAX_BYTES + 1)
  if data == nil then return nil, tostring(why) end
  local clip, clip_why = Audio.new(data)
  if clip == nil then return nil, path .. ": " .. clip_why end
  return clip, ""
end

--- The clip as the content block the conversation keeps.
function Audio.block(clip: Audio.Clip): Json.Value
  return { type = "input_audio", input_audio = { data = Codec.base64(clip.data), format = clip.format } }
end

--- Whether any of `messages` holds an `input_audio` block.
function Audio.held(messages: {Json.Value}): boolean
  for _, item in ipairs(messages) do
    local message, _ = Json.to_object(item)
    local content = message and message["content"]
    local blocks = Json.array_of(content)
    if blocks ~= nil then
      for _, b in ipairs(blocks) do
        local block, _ = Json.to_object(b)
        if block ~= nil and block["type"] == "input_audio" then return true end
      end
    end
  end
  return false
end

--- Whether a prompt may carry `clips`: true, or false and why (too many, too long in bytes, or not WAV or MP3).
function Audio.check(clips: {Audio.Clip}): boolean, string
  if #clips > Audio.MAX_COUNT then
    return false, "a prompt takes at most " .. String.counted(Audio.MAX_COUNT, "clip") .. ", not " .. tostring(#clips)
  end
  local total = 0
  for i, clip in ipairs(clips) do
    if clip.format ~= "wav" and clip.format ~= "mp3" then
      return false, "clip " .. tostring(i) .. " is " .. clip.format .. ": use wav or mp3"
    end
    if #clip.data > Audio.MAX_BYTES then
      return false, "clip " .. tostring(i) .. " is " .. String.counted(#clip.data, "byte") .. "; the most is " ..
        String.counted(Audio.MAX_BYTES, "byte")
    end
    total = total + #clip.data
  end
  if total > Audio.MAX_TOTAL then
    return false, "the clips are " .. String.counted(total, "byte") .. " in all; the most is " ..
      String.counted(Audio.MAX_TOTAL, "byte")
  end
  return true, ""
end

return Audio
