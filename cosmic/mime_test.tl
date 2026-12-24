local Compress = require("cosmic.compress")
local type Failure = require("cosmic.failure")
local Mime = require("cosmic.mime")
local Stream = require("cosmic.stream")

local function test_of_names_a_type_by_extension_in_any_case()
  assert(Mime.of("css/app.css") == "text/css; charset=utf-8")
  assert(Mime.of("APP.CSS") == "text/css; charset=utf-8")
  assert(Mime.of("a/b.min.js") == "text/javascript; charset=utf-8")
  assert(Mime.of("data.json") == "application/json; charset=utf-8")
  assert(Mime.of("logo.svg") == "image/svg+xml; charset=utf-8")
  assert(Mime.of("pic.JPEG") == "image/jpeg")
  assert(Mime.of("font.woff2") == "font/woff2")
  assert(Mime.of("m.wasm") == "application/wasm")
  assert(Mime.of("site.webmanifest") == "application/manifest+json")
end

local function test_of_never_guesses_past_the_last_extension()
  assert(Mime.of("README") == "application/octet-stream")
  assert(Mime.of(".css") == "application/octet-stream")
  assert(Mime.of("dir.css/file") == "application/octet-stream")
  assert(Mime.of("archive.tar.xyz") == "application/octet-stream")
  assert(Mime.of("trailing.") == "application/octet-stream")
end

--- What `compress` gives for `data`, a file called `path`: the bytes, or
--- false where they are not worth it. Fails the test on a Failure.
local function outcome(compress: function(string, string): (string | false) | (nil, Failure),
                       path: string, data: string): string | false
  local got, why = compress(path, data)
  assert(got ~= nil, tostring(why))
  return got
end

--- The bytes `compress` keeps for `data`; fails the test where it keeps none.
local function kept(compress: function(string, string): (string | false) | (nil, Failure),
                    path: string, data: string): string
  local got = outcome(compress, path, data)
  assert(got ~= false, path .. " is worth compressing")
  return got
end

local function test_gzip_keeps_only_a_text_file_it_shrinks_enough()
  local text = ("body { margin: 0 }\n"):rep(200)
  local packed = kept(Mime.gzip, "app.css", text)
  assert(#packed * 10 <= #text * 9)
  assert(assert(Compress.decode("gzip", packed)) == text)
  -- deterministic: the bytes depend on the input alone.
  assert(outcome(Mime.gzip, "app.css", text) == packed)
  assert(outcome(Mime.gzip, "app.css", ("x"):rep(1024)) == false, "1 KiB is not past the minimum")
  assert(outcome(Mime.gzip, "photo.png", text) == false, "an image is not gzipped")
  assert(outcome(Mime.gzip, "noext", text) == false)
  local noise: mut {string} = {}
  local state = 12345
  for i = 1, 4000 do
    state = (state * 1103515245 + 12345) % 2147483648
    noise[i] = string.char((state // 65536) % 256)
  end
  assert(outcome(Mime.gzip, "random.txt", table.concat(noise)) == false,
    "no gzip that saves under 10%, and no failure")
end

local function unzstd(packed: string): string
  local out = assert(Stream.run(assert(Compress.decoder("zstd")), packed))
  return out
end

local function test_zstd_keeps_only_a_text_file_it_shrinks_enough()
  local text = ("body { margin: 0 }\n"):rep(200)
  local packed = kept(Mime.zstd, "app.css", text)
  assert(#packed * 10 <= #text * 9)
  assert(unzstd(packed) == text)
  assert(outcome(Mime.zstd, "app.css", text) == packed, "the bytes depend on the input alone")
  assert(#packed <= #kept(Mime.gzip, "app.css", text), "level 19 is no larger than gzip here")
  assert(outcome(Mime.zstd, "app.css", ("x"):rep(1024)) == false, "1 KiB is not past the minimum")
  assert(outcome(Mime.zstd, "photo.png", text) == false, "an image is not compressed")
  assert(outcome(Mime.zstd, "noext", text) == false)
  local noise: mut {string} = {}
  local state = 12345
  for i = 1, 4000 do
    state = (state * 1103515245 + 12345) % 2147483648
    noise[i] = string.char((state // 65536) % 256)
  end
  assert(outcome(Mime.zstd, "random.txt", table.concat(noise)) == false,
    "no zstd that saves under 10%, and no failure")
end

local function test_scripted_names_the_types_a_browser_runs_script_from()
  for _, kind in ipairs({ "image/svg+xml; charset=utf-8", "application/xml", "TEXT/XML ;x=y",
      "application/xhtml+xml", Mime.of("a.xml"), Mime.of("a.xhtml"), Mime.of("s.XSL") }) do
    assert(Mime.scripted(kind), kind)
  end
  for _, kind in ipairs({ "text/html; charset=utf-8", "image/png", "application/json",
      "text/plain", "application/xmlish" }) do
    assert(not Mime.scripted(kind), kind)
  end
end

local function test_scripted_ignores_whitespace_before_the_type()
  assert(Mime.scripted(" image/svg+xml"))
  assert(Mime.scripted("\t text/xml ; charset=utf-8"))
end

local function test_sniff_tells_sound_from_video_in_ogg_and_mp4()
  local function ogg(packet: string): string
    return "OggS\0\2" .. string.rep("\0", 20) .. "\1" .. string.char(#packet) .. packet
  end
  assert(Mime.sniff(ogg("OpusHead\1\2")) == "audio/ogg" and Mime.sniff(ogg("\1vorbis\0")) == "audio/ogg")
  assert(Mime.sniff(ogg("\128theora\3")) == nil and Mime.sniff("OggS") == nil)
  -- A video is one whichever stream comes first.
  assert(Mime.sniff(ogg("\1vorbis\0") .. ogg("\128theora\3")) == nil)
  assert(Mime.sniff(ogg("OpusHead\1") .. "OggS\0\0later pages") == "audio/ogg")
  local function mp4(brand: string, ...: string): string
    local out: mut {string} = { "\0\0\0\16ftyp" .. brand .. "\0\0\0\0" }
    for _, kind in ipairs({ ... }) do
      out[#out + 1] = "\0\0\0\32hdlr" .. string.rep("\0", 8) .. kind .. string.rep("\0", 12)
    end
    return table.concat(out)
  end
  assert(Mime.sniff(mp4("M4A ")) == "audio/mp4" and Mime.sniff(mp4("M4B ")) == "audio/mp4")
  assert(Mime.sniff(mp4("mp42", "soun")) == "audio/mp4", "a phone's recording has a video's brand")
  assert(Mime.sniff(mp4("isom", "soun", "vide")) == nil and Mime.sniff(mp4("isom", "vide", "soun")) == nil)
  assert(Mime.sniff(mp4("isom")) == nil and Mime.sniff(mp4("avif", "pict")) == nil)
  assert(Mime.of("memo.M4A") == "audio/mp4" and Mime.of("a.flac") == "audio/flac" and Mime.of("a.opus") == "audio/ogg")
end

local function test_sniff_names_a_type_by_its_first_bytes_not_its_name()
  assert(Mime.sniff("\137PNG\r\n\26\nrest") == "image/png")
  assert(Mime.sniff("\255\216\255\224") == "image/jpeg")
  assert(Mime.sniff("GIF89a..") == "image/gif" and Mime.sniff("GIF87a") == "image/gif")
  assert(Mime.sniff("RIFF\0\0\0\0WEBPVP8 ") == "image/webp")
  assert(Mime.sniff("RIFF\0\0\0\0WAVEfmt ") == "audio/wav")
  assert(Mime.sniff("ID3\4\0") == "audio/mpeg")
  assert(Mime.sniff("ID3\4\0\0\0\0\1\0" .. string.rep("\0", 128) .. "fLaC") == "audio/flac")
  -- A bare MPEG-1 layer 3 frame is MP3; ADTS AAC (layer 0) and the reserved version are not.
  assert(Mime.sniff("\255\251\144\0") == "audio/mpeg")
  assert(Mime.sniff("\255\241\80\128") == nil and Mime.sniff("\255\234\0\0") == nil)
  assert(Mime.sniff("fLaC\0\0\0\34") == "audio/flac")
  assert(Mime.sniff("RIFF\0\0\0\0AVI ") == nil and Mime.sniff("") == nil and Mime.sniff("plain text") == nil)
end
