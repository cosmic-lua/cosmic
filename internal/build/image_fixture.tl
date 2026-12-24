--- The images that the tests of [`cosmic.image`] read: small JPEGs and
--- WebPs, and the parts to build a PNG, a GIF or a WebP of.

local Codec = require("cosmic.codec")

local raw_compress = require("internal.cosmic.compress")

local record image_fixture
  --- The bytes every PNG begins with.
  PNG_MAGIC: string
  --- A gradient 17 wide and 9 high, whose pixel at (x, y) is (15 * x,
  --- 28 * y, 10 * (x + y)), as Pillow writes it: a baseline JPEG with its
  --- colours at half the size, a progressive one, one in grey and one in
  --- CMYK.
  BASELINE: string
  PROGRESSIVE: string
  GREY: string
  CMYK: string
  --- A PNG's chunk of `kind`, with its length and its checksum.
  chunk: function(kind: string, data: string): string
  --- The same gradient as Pillow writes it as a WebP: lossy, lossless, and
  --- both with an alpha, 0 where x + y is a multiple of three and
  --- 255 - 20 * y elsewhere, which the lossless one holds beside an EXIF.
  WEBP_LOSSY: string
  WEBP_LOSSLESS: string
  WEBP_LOSSY_ALPHA: string
  WEBP_LOSSLESS_ALPHA: string
  --- Two lossy WebPs, 33 by 33, whose loop filter has a sharpness, segments
  --- of their own strengths, one of them 0, and steps that meet their bound.
  WEBP_SEGMENTS: string
  WEBP_STEPS: string
  --- A WebP's chunk of `kind`, with its length and its padding.
  riff: function(kind: string, data: string): string
  --- A WebP of `chunks`.
  webp: function(chunks: string): string
  --- The header chunk of a WebP of more than one chunk, whose canvas is
  --- `width` by `height`.
  vp8x: function(flags: integer, width: integer, height: integer): string
  --- The chunk of an animation's frame, `width` by `height`, at column
  --- `left` and row `top`, which are even, that `chunks` hold.
  anmf: function(left: integer, top: integer, width: integer, height: integer, chunks: string, flags?: integer): string
  --- A GIF's header for a canvas of `width` by `height`, with a palette of
  --- 128 colours, of which colour n is (n, 2 * n, 255 - n).
  gif_header: function(width: integer, height: integer): string
  --- A GIF's frame at column `left` and row `top`, whose `indexes`, a byte
  --- of 0 to 127 for each pixel in the order of the file, are stored with
  --- no compression. A pixel of the index `clear` is transparent.
  gif_frame: function(left: integer, top: integer, width: integer, height: integer, indexes: string, clear?: integer, interlaced?: boolean, disposal?: integer): string
end

image_fixture.PNG_MAGIC = "\137PNG\r\n\26\n"
image_fixture.BASELINE = assert(Codec.unbase64("/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAA0JCgsKCA0LCgsODg0PEyAVExISEyccHhcgLikxMC4pLSwzOko+MzZGNywtQFdBRkxOUlNSMj5aYVpQYEpRUk//2wBDAQ4ODhMREyYVFSZPNS01T09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0//wAARCAAJABEDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDCtPD/AE+T9K3LTw/0+T9K1bTtW5adqijWkcWXZlW0Od/4R/8A2P0orsaK6/bSPof7SrH/2Q=="))
image_fixture.PROGRESSIVE = assert(Codec.unbase64("/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAA0JCgsKCA0LCgsODg0PEyAVExISEyccHhcgLikxMC4pLSwzOko+MzZGNywtQFdBRkxOUlNSMj5aYVpQYEpRUk//2wBDAQ4ODhMREyYVFSZPNS01T09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0//wgARCAAJABEDASIAAhEBAxEB/8QAFgABAQEAAAAAAAAAAAAAAAAABAAF/8QAFgEBAQEAAAAAAAAAAAAAAAAAAwIF/9oADAMBAAIQAxAAAAEDlukM62JtH//EABgQAAMBAQAAAAAAAAAAAAAAAAACBBAU/9oACAEBAAEFAlnFnOcUXP/EABcRAAMBAAAAAAAAAAAAAAAAAAACBBT/2gAIAQMBAT8Bnpc0uf/EABcRAAMBAAAAAAAAAAAAAAAAAAABAhL/2gAIAQIBAT8Bi2bZ/8QAFBABAAAAAAAAAAAAAAAAAAAAIP/aAAgBAQAGPwJf/8QAFxAAAwEAAAAAAAAAAAAAAAAAACBhcf/aAAgBAQABPyGRIwn/AP/aAAwDAQACAAMAAAAQzM//xAAVEQEBAAAAAAAAAAAAAAAAAAAQIf/aAAgBAwEBPxCQP//EABQRAQAAAAAAAAAAAAAAAAAAABD/2gAIAQIBAT8QAf/EABoQAAEFAQAAAAAAAAAAAAAAAAAQETFBwfD/2gAIAQEAAT8QiyRZOWKlU//Z"))
image_fixture.GREY = assert(Codec.unbase64("/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAA0JCgsKCA0LCgsODg0PEyAVExISEyccHhcgLikxMC4pLSwzOko+MzZGNywtQFdBRkxOUlNSMj5aYVpQYEpRUk//wAALCAAJABEBAREA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9oACAEBAAA/AMK08P8AT5P0rctPD/T5P0q//wAI/wD7H6VNadq3LTtV+v/Z"))
image_fixture.CMYK = assert(Codec.unbase64("/9j/7gAOQWRvYmUAZAAAAAAA/9sAQwAbEhQXFBEbFxYXHhwbIChCKyglJShROj0wQmBVZWRfVV1baniZgWpxkHNbXYW1hpCeo6utq2eAvMm6pseZqKuk/8AAFAgACQARBEMRAE0RAFkRAEsRAP/EAB8AAAEFAQEBAQEBAAAAAAAAAAABAgMEBQYHCAkKC//EALUQAAIBAwMCBAMFBQQEAAABfQECAwAEEQUSITFBBhNRYQcicRQygZGhCCNCscEVUtHwJDNicoIJChYXGBkaJSYnKCkqNDU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6g4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2drh4uPk5ebn6Onq8fLz9PX29/j5+v/aAA4EQwBNAFkASwAAPwDJsO1Vv7F/2azrW26cV01dHYdqP7F/2a2LW26cUVqUf2L/ALNXfs3tRXEWHaulrHte1FdHYdqK2LXtRWpRV2iv/9k="))

image_fixture.WEBP_LOSSY = assert(Codec.unbase64("UklGRngAAABXRUJQVlA4IGwAAACQBACdASoRAAkAPjEUiEKiISEYBAAgAwS1AE6ZQjgb0D8K6UAAoof1aA3pAWAA/v8x7py8X59N589HLOKzYQwFN1zR0W9cdwPIokk//fnPgMx0MH6hHomJXd4NnaYFWOD/xFX0L/ZdlGWEgAA="))
image_fixture.WEBP_LOSSLESS = assert(Codec.unbase64("UklGRioAAABXRUJQVlA4TB4AAAAvEAACALmM6H/sIqL/ASEBYYj/VzV5HkYhJgA46wY="))
image_fixture.WEBP_LOSSY_ALPHA = assert(Codec.unbase64("UklGRjwBAABXRUJQVlA4WAoAAAAQAAAAEAAACAAAQUxQSEsAAAABTyAQIET48x/iISKSnIFpZNtO3k8EBx0wVJAaiAVkj0LjsEgkln5PEfyI/vfgjT/0P3fEwutEsgcH8tvomB0aJIWpkc8zzVSaIAEAVlA4IMoAAADwBQCdASoRAAkAPjEUiEKiISEYBAAgAwS2AE6ZQjgb0CiAVPAwgDB783zylqIH6ViRLt4dYcZdAAD+/pJhgQ7yrY7J7+ZL2a3uawyenO7IOxuzRoLtEO9NxV097aAfi7KByOEHBmSmC3HgPmdCJC2SVI5taWUbO0dh0eiT/YrkDvMlOkb8qde/vJw8y08Y34yISkqDwlo/+/a/NLz8HmD9RUP5t97Een1+sA//fUZaDDH5/5kn/1Tj8xQ2RRCfaIDWOcggtx2UAAAA"))
image_fixture.WEBP_LOSSLESS_ALPHA = assert(Codec.unbase64("UklGRpIAAABXRUJQVlA4WAoAAAAYAAAAEAAACAAAVlA4TGEAAAAvEAACEDmFAAKgoInof7yL6Hv/AwratmECxPyh7jAQCCQb5G85glgw6Z4/QKgGASApnMAmGGKOCYYY5xxWmLYNk069UjE+EFyEU1ZQntUD3ka5F7SNQr+YP/pArOgL+UffAEVYSUYKAAAASUkqAAgAAAAAAA=="))
image_fixture.WEBP_SEGMENTS = assert(Codec.unbase64("UklGRuYAAABXRUJQVlA4INoAAAAwBwCdASohACEAPrVU4QwmJKMiJytpwBaJbACxHxe1d7Nw/2W5t/wuP+v6NjRAZ+7sZHdYVqOuIzoZUgridYqDAIAA/vwA3XzECdnkb9rfbufvUPtnApwR9fKe2+3YQ5ADHsA5ssI2rW/+RqkoMYI9o4d3fJKK1M957v6eRDLzHVLkYEkmzWx5f9wk4imHduvO2qVuLQzf9ha/1MpprJ8wzWbeLM9BSVHt/xuQ0DAEsxCt+NjoO/jBZ/nMet7CZ4wbAfHIo+zvGdxGiOjvkVI4R+NhBba3MAAAAA=="))
image_fixture.WEBP_STEPS = assert(Codec.unbase64("UklGRngAAABXRUJQVlA4IGwAAABwBACdASohACEAO7nE1mK5Mbe/pytr8DMJbACjUcDV/hZ1tQt8oUsK1hkeAAD+58wJRppXl8tnhd08/E9GofSF2GChlPWTYpopU2lGHrSV1FHMlIrQuUerDWbHS/LyjK1nEqTqq2cvxRgAAAA="))

function image_fixture.chunk(kind: string, data: string): string
  return string.pack(">I4", #data) .. kind .. data .. string.pack(">I4", raw_compress.crc32(kind .. data))
end

function image_fixture.riff(kind: string, data: string): string
  return kind .. string.pack("<I4", #data) .. data .. string.rep("\0", #data & 1)
end

function image_fixture.webp(chunks: string): string
  return "RIFF" .. string.pack("<I4", 4 + #chunks) .. "WEBP" .. chunks
end

function image_fixture.vp8x(flags: integer, width: integer, height: integer): string
  return image_fixture.riff("VP8X", string.pack("<I4I3I3", flags, width - 1, height - 1))
end

function image_fixture.anmf(left: integer, top: integer, width: integer, height: integer, chunks: string, flags?: integer): string
  local place = string.pack("<I3I3I3I3", left // 2, top // 2, width - 1, height - 1)
  return image_fixture.riff("ANMF", place .. "\100\0\0" .. string.char(flags or 0) .. chunks)
end

function image_fixture.gif_header(width: integer, height: integer): string
  local colours: mut {string} = {}
  for n = 0, 127 do
    colours[#colours + 1] = string.char(n, 2 * n, 255 - n)
  end
  return "GIF89a" .. string.pack("<I2I2BBB", width, height, 0xf6, 0, 0) .. table.concat(colours)
end

function image_fixture.gif_frame(left: integer, top: integer, width: integer, height: integer, indexes: string, clear?: integer, interlaced?: boolean, disposal?: integer): string
  local control = "!\249\4" .. string.pack("<BI2BB", (disposal or 0) * 4 + (if clear ~= nil then 1 else 0 end), 10, clear or 0, 0)
  local place = "," .. string.pack("<I2I2I2I2B", left, top, width, height, if interlaced == true then 0x40 else 0 end)
  -- A code takes 8 bits until the table has grown by 126 of them, so a clear
  -- code (128) before each 100 keeps a code a byte. 129 ends them.
  local blocks: mut {string} = {}
  for at = 1, #indexes, 100 do
    local block = "\128" .. indexes:sub(at, at + 99)
    blocks[#blocks + 1] = string.char(#block) .. block
  end
  return control .. place .. "\7" .. table.concat(blocks) .. "\1\129\0"
end

return image_fixture
