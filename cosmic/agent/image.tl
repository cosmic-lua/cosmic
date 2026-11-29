--- @public
--- An image a prompt carries: what [`Agent.Session.prompt`] takes as its
--- `images`, and `cosmic agent ask --image` loads from a file. A model
--- that takes images reads it with the prompt's words.
---
---     local Image = require("cosmic.agent.image")
---     local picture = assert(Image.from_file("screenshot.png"))
---     assert(agent:prompt("what is wrong with this page?", { picture }))
---
--- An image is PNG, JPEG, GIF or WebP, found by its first bytes, not by
--- its name, and at most 3.75 MiB (5 MiB in base64, the most the Messages
--- API takes for one image). A prompt takes at most 20 images and 20 MiB
--- in all. The conversation keeps the image as the Messages API
--- writes it, a block of type `image` with its bytes in base64, and each
--- request sends it again (the cache holds it), so a long session that
--- carries many images costs more input. [`cosmic.agent.openrouter`]
--- sends it as an `image_url` of a data URL; a model there that takes no
--- images is refused by the provider, and the error says so.

local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local String = require("cosmic.string")

local record Image
  --- An image: its bytes and what they are.
  record Picture
    --- `image/png`, `image/jpeg`, `image/gif` or `image/webp`.
    media_type: string
    --- The file's bytes, as they are (not base64).
    data: string
  end

  --- The most bytes one image may be.
  MAX_BYTES: integer
  --- The most images one prompt may carry.
  MAX_COUNT: integer
  --- The most bytes the images of one prompt may be, all together.
  MAX_TOTAL: integer
  --- The image the file at `path` is, or nil and why.
  from_file: function(path: string): Image.Picture?, string
  --- The image `data` is, or nil and why: its type is read from its first bytes.
  new: function(data: string): Image.Picture?, string
  --- The image as the Messages API's content block: `{type = "image", source = {type = "base64", ...}}`.
  block: function(image: Image.Picture): Json.Value
  --- Whether `images` may go with one prompt: true, or false and why.
  check: function(images: {Image.Picture}): boolean, string
end

-- The API takes 5 MiB of base64, which is 3/4 of that in bytes.
Image.MAX_BYTES = 5 * 1024 * 1024 * 3 // 4
Image.MAX_COUNT = 20
Image.MAX_TOTAL = 20 * 1024 * 1024

--- What the first bytes of `data` say it is, as a media type, or nil.
local function sniff(data: string): string?
  if data:sub(1, 8) == "\137PNG\r\n\26\n" then return "image/png" end
  if data:sub(1, 3) == "\255\216\255" then return "image/jpeg" end
  local head = data:sub(1, 6)
  if head == "GIF87a" or head == "GIF89a" then return "image/gif" end
  if data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then return "image/webp" end
  return nil
end

--- The image `data` is, or nil and why: its type is read from its first bytes.
function Image.new(data: string): Image.Picture?, string
  local kind = sniff(data)
  if kind == nil then
    return nil, "not an image: it is none of PNG, JPEG, GIF or WebP (convert it, for example to PNG)"
  end
  if #data > Image.MAX_BYTES then
    return nil, "the image is more than " .. String.counted(Image.MAX_BYTES, "byte") ..
      " (3.75 MiB, which is 5 MiB in base64, the API's most): make it smaller"
  end
  return { media_type = kind, data = data }, ""
end

--- The image the file at `path` is, or nil and why.
function Image.from_file(path: string): Image.Picture?, string
  -- One byte past the most tells a file that is too big without reading all of it.
  local data, why = Fs.read(path, Image.MAX_BYTES + 1)
  if data == nil then return nil, tostring(why) end
  local image, image_why = Image.new(data)
  if image == nil then return nil, path .. ": " .. image_why end
  return image, ""
end

--- The image as the Messages API's content block.
function Image.block(image: Image.Picture): Json.Value
  return { type = "image", source = { type = "base64", media_type = image.media_type, data = Codec.base64(image.data) } }
end

--- Whether `images` may go with one prompt: true, or false and why.
function Image.check(images: {Image.Picture}): boolean, string
  if #images > Image.MAX_COUNT then
    return false, "a prompt takes at most " .. String.counted(Image.MAX_COUNT, "image") .. ", not " .. tostring(#images)
  end
  local total = 0
  for i, image in ipairs(images) do
    local kind = image.media_type
    if kind ~= "image/png" and kind ~= "image/jpeg" and kind ~= "image/gif" and kind ~= "image/webp" then
      return false, "image " .. tostring(i) .. " is " .. kind .. ": use image/png, image/jpeg, image/gif or image/webp"
    end
    if #image.data > Image.MAX_BYTES then
      return false, "image " .. tostring(i) .. " is " .. String.counted(#image.data, "byte") .. "; the most is " ..
        String.counted(Image.MAX_BYTES, "byte")
    end
    total = total + #image.data
  end
  if total > Image.MAX_TOTAL then
    return false, "the images are " .. String.counted(total, "byte") .. " in all; the most is " ..
      String.counted(Image.MAX_TOTAL, "byte")
  end
  return true, ""
end

return Image
