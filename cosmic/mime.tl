--- Content types by file name, and the gzip and zstd worth sending, for the
--- files a web program serves. The build stores the result beside each
--- embedded asset, so this module loads only [`cosmic.compress`] and a
--- program that never loads [`cosmic.web`] carries the same types.

local type Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local type Failure = require("cosmic.failure")

local record Mime
end

local TEXT <const> = "; charset=utf-8"

--- Lowercase extension to Content-Type.
local TYPES <const>: {string:string} = {
  html = "text/html" .. TEXT, htm = "text/html" .. TEXT,
  css = "text/css" .. TEXT,
  js = "text/javascript" .. TEXT, mjs = "text/javascript" .. TEXT,
  json = "application/json" .. TEXT, map = "application/json" .. TEXT,
  txt = "text/plain" .. TEXT,
  xml = "application/xml" .. TEXT, xsl = "application/xml" .. TEXT,
  xhtml = "application/xhtml+xml" .. TEXT,
  svg = "image/svg+xml" .. TEXT,
  webmanifest = "application/manifest+json",
  csv = "text/csv" .. TEXT,
  md = "text/markdown" .. TEXT,
  png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg", gif = "image/gif",
  webp = "image/webp", avif = "image/avif", ico = "image/vnd.microsoft.icon",
  bmp = "image/bmp",
  woff = "font/woff", woff2 = "font/woff2", ttf = "font/ttf", otf = "font/otf",
  wasm = "application/wasm", pdf = "application/pdf", zip = "application/zip",
  gz = "application/gzip",
  mp3 = "audio/mpeg", mp4 = "video/mp4", webm = "video/webm", ogg = "audio/ogg",
  wav = "audio/wav", m4a = "audio/mp4", flac = "audio/flac", opus = "audio/ogg",
}

--- Whether bytes of `content_type` shrink under gzip: text, and the
--- structured types and fonts that are not already compressed.
local COMPRESSIBLE <const>: {string:boolean} = {
  svg = true, json = true, map = true, xml = true, webmanifest = true, wasm = true,
  ttf = true, otf = true, bmp = true, ico = true,
}

--- The lowercase extension of the last component of `path`, without its dot;
--- nil for a name with none (a leading dot alone is no extension).
local function extension(path: string): string?
  local ext = path:match("[^/]+%.([^./]*)$")
  if ext == nil or ext == "" then return nil end
  return ext:lower()
end

--- The Content-Type for a file called `path`, by its extension, in any
--- case: "text/css; charset=utf-8" for "css/app.CSS". Text, JSON (but a
--- `.webmanifest`), JavaScript, SVG and XML carry `charset=utf-8`; a
--- name with no known extension is "application/octet-stream". Content
--- is never sniffed.
function Mime.of(path: string): string
  local ext = extension(path)
  return (if ext ~= nil then TYPES[ext] else nil end) or "application/octet-stream"
end

--- Whether each stream that the Ogg file `data` begins with is Opus or Vorbis: a video holds a stream of pictures too,
--- first or not.
local function ogg_sound(data: string): boolean
  local sound = false
  local at = 1
  -- Each stream's first page, which has the flag 2 and holds one packet, comes ahead of every other page.
  while data:sub(at, at + 3) == "OggS" and ((data:byte(at + 5) or 0) & 2) ~= 0 do
    local segments = data:byte(at + 26) or 0
    local packet = at + 27 + segments
    if data:sub(packet, packet + 7) ~= "OpusHead" and data:sub(packet, packet + 6) ~= "\1vorbis" then
      return false
    end
    sound = true
    at = packet
    for i = 1, segments do
      at = at + (data:byte(packet - i) or 0)
    end
  end
  return sound
end

--- Whether `data`, a whole MP4 file, is of sound alone. The brand of an M4A file (`M4A`, `M4B`) is trusted. For any
--- other brand the kinds of the tracks are read, since a phone's recording often has the brand of a video.
local function mp4_sound(data: string): boolean
  local brand = data:sub(9, 12)
  if brand == "M4A " or brand == "M4B " then return true end
  local sound = false
  local at = data:find("hdlr", 13, true)
  while at ~= nil do
    -- A version and flags, then four bytes that are 0, stand ahead of the kind.
    local kind = data:sub(at + 12, at + 15)
    if kind == "vide" then return false end
    if kind == "soun" then sound = true end
    at = data:find("hdlr", at + 4, true)
  end
  return sound
end

--- The media type the bytes of `data` say it is, whatever its name: `image/png`, `image/jpeg`, `image/gif`,
--- `image/webp`, `audio/wav`, `audio/mpeg` (MP3, with an ID3 tag or from its first frame), `audio/flac`, `audio/ogg`
--- (Opus or Vorbis) or `audio/mp4` (M4A: an MP4 file of sound alone); nil for anything else. The first bytes are
--- enough but for two: an MP4 file of another brand than M4A's, whose tracks may be described at its end, and FLAC
--- behind an ID3 tag, which is MP3 where the tag is cut. So pass a sound whole.
---
---     assert(Mime.sniff("\137PNG\r\n\26\n...") == "image/png")
function Mime.sniff(data: Codec.Bytes): string?
  if data:sub(1, 8) == "\137PNG\r\n\26\n" then return "image/png" end
  if data:sub(1, 3) == "\255\216\255" then return "image/jpeg" end
  local head = data:sub(1, 6)
  if head == "GIF87a" or head == "GIF89a" then return "image/gif" end
  if data:sub(1, 4) == "RIFF" then
    local form = data:sub(9, 12)
    if form == "WEBP" then return "image/webp" end
    if form == "WAVE" then return "audio/wav" end
  end
  if data:sub(1, 3) == "ID3" then
    -- Some programs put this tag, 10 bytes and a length of four 7-bit bytes, ahead of FLAC too.
    local a, b, c, d = data:byte(7, 10)
    local tag = ((a or 0) << 21) | ((b or 0) << 14) | ((c or 0) << 7) | (d or 0)
    return if data:sub(11 + tag, 14 + tag) == "fLaC" then "audio/flac" else "audio/mpeg" end
  end
  if data:sub(1, 4) == "fLaC" then return "audio/flac" end
  if data:sub(1, 4) == "OggS" then
    return if ogg_sound(data) then "audio/ogg" else nil end
  end
  if data:sub(5, 8) == "ftyp" then return if mp4_sound(data) then "audio/mp4" else nil end end
  -- A frame without a tag starts with eleven set bits, then a version (not the reserved 1) and a layer
  -- (not 0, which ADTS AAC has).
  local first, second = data:byte(1, 2)
  if first == 255 and second ~= nil and second >= 224 and ((second >> 3) & 3) ~= 1 and ((second >> 1) & 3) ~= 0 then
    return "audio/mpeg"
  end
  return nil
end

--- Whether a file of `content_type` can carry script a browser runs when it
--- is opened as a page: SVG, XML (an XSLT stylesheet or an inline XHTML
--- namespace runs script) and XHTML. A server sends such a file under a
--- `Content-Security-Policy: sandbox`. Case and the whitespace around the
--- type are ignored, as a browser ignores them. `content_type` is a
--- Content-Type, with or without parameters.
function Mime.scripted(content_type: string): boolean
  -- Each pattern is anchored, so a run of blanks is read once.
  local kind = (assert(content_type:match("^[^;]*")):match("^.*%S") or ""):gsub("^%s+", ""):lower()
  return kind == "image/svg+xml" or kind == "application/xml" or kind == "text/xml" or
    kind == "application/xhtml+xml"
end

--- The most bytes of a file that are not worth compressing.
local MIN_BYTES <const> = 1024

--- The level the zstd of a file is written at. The projection writer keeps
--- each file's compressed pair by its bytes and the rules
--- (`compressed` in [`internal.build.work`]), so a file is compressed once per content
--- and a warm write pays nothing for it: on 10.6 MB of text in 693 files
--- (loaded machine) a write took 22.3 s cold and 0.5 s warm at level 12, and
--- 51.4 s cold and 0.6 s warm at level 19. Level 19 costs 2.3 times level 12
--- once, for the 10 points of size the earlier measurement on 5.9 MB of
--- source gave it (24% under gzip against 14%). Changing the level moves the
--- rules' digest and so compresses every file once more.
local ZSTD_LEVEL <const> = 19

--- Whether a file called `path` with contents `data` is worth sending
--- compressed: the type is text or another format not compressed already,
--- and `data` is over 1 KiB.
local function compressible(path: string, data: Codec.Bytes): boolean
  local ext = extension(path)
  if ext == nil or #data <= MIN_BYTES then return false end
  local kind = TYPES[ext]
  return kind ~= nil and (kind:sub(1, 5) == "text/" or COMPRESSIBLE[ext] == true)
end

--- `packed` when it is at least 10% smaller than `data`, else false.
local function worth(packed: Codec.Bytes, data: Codec.Bytes): Codec.Bytes | false
  if #packed * 10 > #data * 9 then return false end
  return packed
end

--- The gzip of `data`, the contents of a file called `path`, when that is
--- worth sending in its place: the type is text or another format not
--- compressed already, `data` is over 1 KiB and the gzip is at least 10%
--- smaller. Level 9 and a header with no time make the bytes a function of
--- `data` alone, so a reproducible build stays so. False where gzip is
--- not worth it, and nil with the encoder's [`Failure`] where it failed,
--- which a caller that keeps the result must not keep.
function Mime.gzip(path: string, data: Codec.Bytes): (Codec.Bytes | false) | (nil, Failure)
  if not compressible(path, data) then return false end
  local packed, trouble = Compress.encode("gzip", data, { level = 9 })
  if packed == nil then return nil, trouble end
  return worth(packed, data)
end

--- The zstd of `data`, the contents of a file called `path`, when that is
--- worth sending in its place: the same rule as [`Mime.gzip`] (a type not
--- compressed already, over 1 KiB, at least 10% smaller). One frame at a
--- fixed level and no dictionary, so for the same zstd build the bytes are
--- those of `data` alone and a reproducible build stays so. False where
--- zstd is not worth it, and nil with the encoder's [`Failure`] where it
--- failed.
function Mime.zstd(path: string, data: Codec.Bytes): (Codec.Bytes | false) | (nil, Failure)
  if not compressible(path, data) then return false end
  local encoder, trouble = Compress.encoder("zstd", { level = ZSTD_LEVEL })
  if encoder == nil then return nil, trouble end
  local head, head_trouble = encoder:update(data)
  if head == nil then return nil, head_trouble end
  local tail, tail_trouble = encoder:finish()
  if tail == nil then return nil, tail_trouble end
  return worth(head .. tail, data)
end

return Mime
