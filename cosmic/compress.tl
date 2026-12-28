--- Compression and expansion in six formats: raw, zlib and gzip deflate, plus zstd, xz and bzip2. Four functions
--- cover them, each taking the format first: [`Compress.encode`] and [`Compress.decode`] for whole data, and
--- [`Compress.encoder`] and [`Compress.decoder`] for streams.
---
---     local packed = assert(Compress.encode("zstd", text, { level = 19 }))
---     local back = assert(Compress.decode("zstd", packed, { max_bytes = #text }))

-- The raw module behind the streaming codecs lives under the reserved `internal.cosmic.` namespace. See
-- cosmic/store.tl for why it is off the public surface.
local type raw_compress = require("internal.cosmic.compress")

local type Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Stream = require("cosmic.stream")

local raw = require("internal.cosmic.compress")

-- A codec of the core as a Stream.Transform.
local class Coder is Stream.Transform
  --- The core's codec this one stands over.
  raw: raw_compress.Stream

  --- Feeds `chunk` and returns the ready output, at most `max_bytes` bytes for a decoder (default 1 MiB). Returns nil
  --- and a Failure if a decoder refuses the data, or if the codec fails or runs out of memory. The stream is then
  --- finished, and a later `update` or `finish` raises.
  function update(self, chunk: Codec.Bytes, max_bytes?: integer): (Codec.Bytes) | (nil, Failure)
    return self.raw:update(chunk, max_bytes)
  end

  --- Signals the end of input and returns any remaining output. Returns nil and a Failure if a decoder's data ended
  --- early, or for the same reasons as `update`. Raises while `pending` is true.
  function finish(self): (Codec.Bytes) | (nil, Failure)
    return self.raw:finish()
  end

  --- Returns whether a decoder holds output that `update("")` gives out.
  function pending(self): boolean
    return self.raw:pending()
  end

  --- Returns whether a decoder has seen the end of the compressed data.
  function done(self): boolean
    return self.raw:done()
  end

  --- Returns the input fed after the end of the compressed data, or "" if none.
  function rest(self): Codec.Bytes
    return self.raw:rest()
  end

  function __close(self, _: any)
    local _held <close> = self.raw
  end
end

local function coder(raw_stream: raw_compress.Stream): Coder
  return { raw = raw_stream }
end

local record Compress
  --- The formats: bare "raw" deflate (RFC 1951, as zip stores it), "zlib" (RFC 1950), "gzip" (RFC 1952), "zstd" (RFC
  --- 8878), "xz" (the .xz container) and "bz2" (bzip2). Use "zstd" when you can choose the format: it is the fastest
  --- both ways. "xz" is the smallest.
  enum Format
    "raw"
    "zlib"
    "gzip"
    "zstd"
    "xz"
    "bz2"
  end

  --- An incremental transform that processes one chunk at a time. It is a [`Stream.Transform`], so
  --- [`Stream.transform`], [`Stream.transform_writer`] and [`Stream.run`] can drive it. Each constructor and every
  --- method that can fail returns its value, or nil and a [`Failure`].
  ---
  --- `update(chunk, max_bytes?)` feeds `chunk` and returns output, possibly "". A decoder returns at most `max_bytes`
  --- bytes per call (default 1 MiB), no matter how far the input expands. Unread input stays inside the stream and
  --- [`pending()`] turns true. While [`pending()`] is true, `update("")` returns the next piece without new input (it
  --- may return "" once if the limit fell right at the end). An encoder returns all of its output and is never
  --- pending. On corrupt data or a codec library failure (such as out of memory), `update` returns nil and a Failure,
  --- and finishes the stream.
  ---
  --- [`finish()`] signals the end of input and returns what is left: an encoder's last block and trailer, or for a
  --- decoder only what follows its drained output (in practice ""). It raises while [`pending()`] is true so its
  --- output stays bounded. Drain first:
  ---
  ---     local out = assert(s:update(chunk))   -- use out
  ---     while s:pending() do
  ---       out = assert(s:update(""))          -- use out
  ---     end
  ---     -- at end of input:
  ---     local last = assert(s:finish())       -- a small tail at most
  ---
  --- `finish` fails for the same reasons as `update`. A decoder's `finish` also fails if the compressed data ended
  --- early ("truncated ... stream"). `update` and `finish` raise after `finish`, after an error, after a raise inside
  --- `update` or `finish` (out of memory, where the codec may have taken input it cannot account for), or once the
  --- stream is closed. A stream is closeable: `local s <close> = assert(Compress.decoder("gzip"))` frees its codec at
  --- the end of the scope. [`rest()`] still works after closing.
  ---
  --- [`done()`] turns true once a decoder has seen the end of the compressed data. [`rest()`] returns the input bytes
  --- fed after that end, or "" if none. Raw deflate and zlib hold one stream, so both end as soon as that stream
  --- ends. gzip, xz, bzip2 and zstd allow concatenated members (for zstd, frames or skippable frames). After a member
  --- ends, the decoder waits for the next input. Bytes matching the format's magic start another member; any other
  --- byte ends the data and goes, in full, to [`rest()`], regardless of chunk boundaries. Until such a byte or
  --- `finish` arrives, [`done()`] stays false. At `finish`, partial magic bytes after at least one member count as
  --- trailing bytes, not truncation. The decoder skips xz stream padding (NUL bytes in multiples of four between and
  --- after streams). NUL bytes that are not a multiple of four are trailing bytes.
  type Stream = Coder

  --- How [`Compress.encode`] and [`Compress.encoder`] compress.
  record EncodeOptions
    --- Compression level on the format's scale. All formats except "zstd" use 1 to 9 (default 6, or 9 for "bz2",
    --- matching the `gzip`, `xz` and `bzip2` commands). "zstd" uses 1 to 19 (default 3, matching the `zstd` command).
    --- A level out of range raises. An "xz" encoder takes about 100 MB of memory at level 6 and about 800 MB at level
    --- 9, unless [`Compress.encode`] has less data than that window. A "bz2" encoder takes about 1 MB per level.
    level?: integer
  end

  --- How [`Compress.decode`] and [`Compress.decoder`] expand. An option
  --- the format does not read raises.
  record DecodeOptions
    --- For [`Compress.decode`] only: the maximum output size in bytes. Exceeding it fails instead of returning a
    --- result. A value under 0 raises.
    max_bytes?: integer
    --- For "xz" only: the maximum dictionary size in bytes that a stream's headers may request (default 256 MiB;
    --- `xz -9` needs a little over 64 MiB). A larger dictionary fails with "xz memory limit exceeded". A non-positive
    --- value raises.
    max_memory?: integer
    --- For "zstd" only: the largest window a frame's header may declare (default 128 MiB, which covers every level
    --- the `zstd` command writes without `--long` or `--ultra`). A larger window fails with "zstd window larger than
    --- the limit", regardless of chunk boundaries. A value under 1024 raises.
    max_window?: integer
  end
end

local record Range
  low: integer
  high: integer
end

-- Each format's lowest and highest level.
local levels <const>: {string: Range} = {
  raw = { low = 1, high = 9 }, zlib = { low = 1, high = 9 }, gzip = { low = 1, high = 9 },
  zstd = { low = 1, high = 19 }, xz = { low = 1, high = 9 }, bz2 = { low = 1, high = 9 },
}

--- Raises if `format` is not in [`Compress.Format`] (possible when a caller bypasses the type checker) or if
--- `opts.level` is out of range. Uses error level 3 to blame the caller of the public function, so each public
--- function must call this directly.
local function check_encode(format: Compress.Format, opts?: Compress.EncodeOptions)
  local range = levels[format]
  if range == nil then
    error("compress: unknown format " .. string.format("%q", format), 3)
  end
  if opts == nil then return end
  local level = opts.level
  if level ~= nil then
    if level < range.low or level > range.high then
      error(string.format("compress: %s level must be %d to %d, not %d",
        format, range.low, range.high, level), 3)
    end
  end
end

--- Like [`check_encode`], for decoding. Also raises if `opts` sets an option that `format` does not use.
local function check_decode(format: Compress.Format, opts?: Compress.DecodeOptions)
  if levels[format] == nil then
    error("compress: unknown format " .. string.format("%q", format), 3)
  end
  if opts == nil then return end
  if opts.max_memory ~= nil and format ~= "xz" then
    error("compress: max_memory is not an option of " .. format, 3)
  end
  if opts.max_window ~= nil and format ~= "zstd" then
    error("compress: max_window is not an option of " .. format, 3)
  end
  if opts.max_memory ~= nil and opts.max_memory <= 0 then
    error("compress: max_memory must be positive", 3)
  end
  if opts.max_window ~= nil and opts.max_window < 1024 then
    error("compress: max_window must be at least 1024", 3)
  end
end

local function deflate_family(format: Compress.Format): boolean
  return format == "raw" or format == "zlib" or format == "gzip"
end

-- Returns the core's encoder for `format`. When given, `size` is the total input length: zstd declares it in the
-- frame header, and xz uses it to avoid allocating a larger window.
local function raw_encoder(format: Compress.Format, opts?: Compress.EncodeOptions, size?: integer): (raw_compress.Stream) | (nil, Failure)
  local level = if opts ~= nil then opts.level else nil end
  if format == "zstd" then return raw.zstd_encoder(level, size) end
  if format == "xz" then return raw.xz_encoder(level, size) end
  if format == "bz2" then return raw.bz2_encoder(level) end
  return raw.deflater(format, level)
end

-- The core's decoder for `format`.
local function raw_decoder(format: Compress.Format, opts?: Compress.DecodeOptions): (raw_compress.Stream) | (nil, Failure)
  local max_memory = if opts ~= nil then opts.max_memory else nil end
  local max_window = if opts ~= nil then opts.max_window else nil end
  if deflate_family(format) then return raw.inflater(format) end
  if format == "zstd" then return raw.zstd_decoder(max_window) end
  if format == "xz" then return raw.xz_decoder(max_memory) end
  return raw.bz2_decoder()
end

--- Returns a streaming encoder for `format`, at `opts.level` ([`Compress.EncodeOptions`]). Each produces the same
--- output as its format's command, identically across runs regardless of how the input is split:
---
--- - "gzip": a ten-byte header (mtime 0, OS 255, no extra fields) and the CRC-32/ISIZE trailer.
--- - "zstd": one frame with a checksum of its content.
--- - "xz": one stream of one block, LZMA2 with no other filter, and its CRC-64.
--- - "bz2": one stream.
---
---     local gz <close> = assert(Compress.encoder("gzip", { level = 9 }))
function Compress.encoder(format: Compress.Format, opts?: Compress.EncodeOptions): (Compress.Stream) | (nil, Failure)
  check_encode(format, opts)
  local value, why = raw_encoder(format, opts)
  if value == nil then return nil, why end
  return coder(value)
end

--- Returns a streaming decoder for `format`, held to `opts` ([`Compress.DecodeOptions`]). Each reads every member of
--- a multi-member input and checks what its format carries:
---
--- - "gzip": the header (including FEXTRA, FNAME, FCOMMENT and FHCRC) and the CRC-32 and ISIZE trailer.
--- - "zstd": concatenated frames, including skippable frames, and each frame's checksum when present.
--- - "xz": streams and stream padding, using LZMA2 with optional delta filters or one BCJ filter before it. A BCJ
---   filter combined with any other filter is refused (a combination `xz` writes only when asked). Verifies CRC32,
---   CRC64 and SHA-256 checks, and accepts none (`xz --check=none`). A stream with a reserved check type is refused
---   because it cannot be verified.
--- - "bz2": concatenated streams. Randomized blocks from bzip2 0.9.0 (1998) and older are refused.
function Compress.decoder(format: Compress.Format, opts?: Compress.DecodeOptions): (Compress.Stream) | (nil, Failure)
  if opts ~= nil and opts.max_bytes ~= nil then
    error("compress: max_bytes is an option of Compress.decode, not of a decoder", 2)
  end
  check_decode(format, opts)
  local value, why = raw_decoder(format, opts)
  if value == nil then return nil, why end
  return coder(value)
end

--- Returns `data` compressed whole in `format`, as [`Compress.encoder`] writes it. An "xz" stream uses a dictionary
--- no larger than `data` needs. A "zstd" frame declares `#data` as its content size and keeps its window to 8 MiB
--- (2^23). That matches decoders that refuse any other frame, such as the portable artifact's decode stub.
---
---     local packed = assert(Compress.encode("gzip", page))
function Compress.encode(format: Compress.Format, data: Codec.Bytes, opts?: Compress.EncodeOptions): (Codec.Bytes) | (nil, Failure)
  check_encode(format, opts)
  local made, why = raw_encoder(format, opts, #data)
  if made == nil then return nil, why end
  -- Freed here: a zstd encoder holds megabytes that the collector does not count.
  local encoder <close> = coder(made)
  local out, trouble = Stream.run(encoder, data)
  if out == nil then return nil, trouble end
  return out
end

--- Returns `data` expanded whole from `format`, as [`Compress.decoder`] reads it. Fails if the output exceeds
--- `opts.max_bytes` bytes, or if bytes follow the end of the compressed data.
---
---     local text = assert(Compress.decode("gzip", body, { max_bytes = 1 << 20 }))
function Compress.decode(format: Compress.Format, data: Codec.Bytes, opts?: Compress.DecodeOptions): (Codec.Bytes) | (nil, Failure)
  if opts ~= nil and opts.max_bytes ~= nil and opts.max_bytes < 0 then
    error("compress: max_bytes must be at least 0", 2)
  end
  check_decode(format, opts)
  local made, why = raw_decoder(format, opts)
  if made == nil then return nil, why end
  local decoder = coder(made)
  local max_bytes = if opts ~= nil then opts.max_bytes else nil end
  local out, trouble = Stream.run(decoder, data, max_bytes)
  if out == nil then return nil, trouble end
  if decoder:rest() ~= "" then
    return nil, Failure.new("compress: trailing bytes after the compressed data")
  end
  return out
end

return Compress
