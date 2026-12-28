--- Inputs for the fuzz properties of `cosmic codec` (cmd/cosmic/codec.tl): text for a decoder to judge, and chunk
--- sizes to feed it to the streaming coders. Both codec fuzz tests draw from here.
local Fuzz = require("cosmic.fuzz")

local record Sources
  --- Returns text drawn from `src`: raw bytes half the time, otherwise characters a decoder must judge.
  text: function(src: Fuzz.Source): string
  --- Returns chunk sizes drawn from `src`, including empty chunks, packed one byte each so shrinking can cut any of
  --- them.
  cuts: function(src: Fuzz.Source): string
end

--- Characters a decoder has to judge: every alphabet's, both cases of
--- hex, padding, whitespace, and the bytes at either end.
local TEXT <const> = "0123456789abcdefABCDEFxyzXYZ+/-_==\n \t\r\0\xff"

function Sources.text(src: Fuzz.Source): string
  if src:int(0, 1) == 0 then
    return Fuzz.bytes(src, 64)
  end
  local out: mut {string} = {}
  while Fuzz.more(src, #out, 64) do
    local at = src:int(1, #TEXT)
    out[#out + 1] = TEXT:sub(at, at)
  end
  return table.concat(out)
end

function Sources.cuts(src: Fuzz.Source): string
  local sizes: mut {string} = {}
  while Fuzz.more(src, #sizes, 24) do
    sizes[#sizes + 1] = string.char(src:int(0, 9))
  end
  return table.concat(sizes)
end

return Sources
