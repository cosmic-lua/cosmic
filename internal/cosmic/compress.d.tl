-- Streaming compression codecs at the Lua boundary, as the core
-- provides them. cosmic/compress.tl documents the contract. Every
-- fallible function returns the value, or nil and a Failure
-- (core/fail.h's cosmic_failure).
--- @kind binding

local type Codec = require("cosmic.codec")
local type Failure = require("cosmic.failure")

local record compress
  -- A codec, which cosmic.compress wraps as a Stream.Transform.
  record Stream
    userdata

    -- Feeds a chunk, returning at most `max_bytes` bytes of output (a
    -- decoder's default 1 MiB; an encoder returns everything). nil and a
    -- Failure on corrupt data, or where the codec's library fails (it can
    -- be out of memory); the stream is finished after an error, and after
    -- a raise inside the call (Lua out of memory). Raises when
    -- `max_bytes` is not positive, and on a finished stream.
    update: function(Stream, chunk: Codec.Bytes, max_bytes?: integer): (Codec.Bytes) | (nil, Failure)
    -- No more input: returns the remaining output, which for a decoder
    -- is only what follows its drained output (in practice ""). Raises
    -- while [`pending()`] is true, and on a finished stream. nil and a
    -- Failure as `update` gives, or if a decoder's compressed stream ended
    -- early.
    finish: function(Stream): (Codec.Bytes) | (nil, Failure)
    -- Deflater only, raising on any other: the output held back, ending at
    -- a byte's edge with an empty stored block (00 00 ff ff), so that all
    -- the input so far can be decoded. The stream goes on.
    flush: function(Stream): string
    -- Decoder only: whether the end of the compressed data was seen.
    done: function(Stream): boolean
    -- Decoder only: whether the last call stopped at its output limit,
    -- so `update("")` has more to give.
    pending: function(Stream): boolean
    -- Decoder only: input bytes fed after the end of the stream, "" if
    -- none.
    rest: function(Stream): Codec.Bytes
    -- `local s <close> = ...`: the stream is finished and its codec
    -- freed; [`rest()`] still works.
    __close: function(Stream, any)
  end

  -- Both raise on a format other than "raw", "zlib" or "gzip"; the
  -- deflater also on a level outside 1 to 9, on `window_bits` outside 9
  -- to 15 (the default). No match reaches further back than
  -- 2 ^ `window_bits` bytes.
  inflater: function(format: string): (Stream) | (nil, Failure)
  deflater: function(format: string, level?: integer, window_bits?: integer): (Stream) | (nil, Failure)
  -- Both raise on a level outside 1 to 9 (default 6 for xz, 9 for bz2); the
  -- xz encoder also on a negative `size`. A `size` is the most input that
  -- follows, which spares it memory; more input fails.
  xz_encoder: function(level?: integer, size?: integer): (Stream) | (nil, Failure)
  bz2_encoder: function(level?: integer): (Stream) | (nil, Failure)
  -- Raises when `max_memory` is not positive.
  xz_decoder: function(max_memory?: integer): (Stream) | (nil, Failure)
  bz2_decoder: function(): (Stream) | (nil, Failure)
  -- Raises when `max_window` is under 1024.
  zstd_decoder: function(max_window?: integer): (Stream) | (nil, Failure)
  -- Raises on a level outside 1 to 19 or a negative `size`. With a `size`,
  -- the frame declares it as its content size, its window is held to
  -- core/unzstd.h's limit, and input of another size fails.
  zstd_encoder: function(level?: integer, size?: integer): (Stream) | (nil, Failure)
  -- The running CRC-32 (IEEE) of `data`; pass the previous value as `crc`
  -- to continue it. Raises when `crc` is outside 0 to 0xffffffff.
  crc32: function(data: string, crc?: integer): integer
end

return compress
