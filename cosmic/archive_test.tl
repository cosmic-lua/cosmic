--- Proves format detection, the uniform entry walk over both tar and
--- zip, and extraction's path-escape refusals and permission bits.
--- Fixtures are built with this tree's own [`Tar.writer`]/[`Zip.writer`],
--- since the point here is [`cosmic.archive`] itself, not another
--- interop check -- `tar_test.tl` and `zip_test.tl` already cover
--- reading what other tools wrote.

local Array = require("cosmic.array")
local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Tar = require("cosmic.tar")
local Zip = require("cosmic.zip")
local Archive = require("cosmic.archive")
local Test = require("cosmic.test")
local type Failure = require("cosmic.failure")
local FailureFixture = require("internal.build.failure_fixture")
local FailingReaderFixture = require("internal.build.failing_reader_fixture")

--- The target of the link at `path`, or nil where it is no link.
local function link_of(path: string): string?
  local target, _ = Fs.readlink(path)
  return target
end

--- `tar -cf a.tar src` (a directory holding src/short.txt and the
--- symlink src/adir/alink -> short.txt), then gzip/xz/bzip2/zstd -c.
local TAR_GZ_B64 <const> =
  "H4sICDBss2oAA2EudGFyAO3V0QrCIBiGYS/FKyh16q5n1GCjkaAGXX7bDoIGFTuwUb3PiYqCv3yoKR72ojA1qp2b29GynfvaGWe998p5obSqvBHSlS5sckm5iVKKGEJ+te7d/JdKY/6pCzHv8rXU+aaAvbXP89fVIn8zDoRUhep58Of5d+0wBJm7NrZbl4INTPe/Ofax5Cew/v3XldK8/59wz78Z+vOpzB5z/nW9In9rdC2kKf0xTf48fwAAAAAAAAAAAADAb7gBw+SVgAAoAAA="

local TAR_XZ_B64 <const> =
  "/Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4Cf/ALRdADmciIYQ5JSzSsi80f5CS2Mz1B2NDlCga8DZbb93I37BWWvMTbmf7QGoFp8jKOHhdLipWR/C76M30KCW71uapGjA/XCYBA6qOA77bNygKo4HKw2ATQ/wFkCDaKWVRIgGH2eHfxoC5QfvkUJ81yTZ7ZDFUU/49FBz6H2UMewyMRqRzv8Ci3fb8f/0MeZw40GVioKYeHI/X5kJT484FpxP9ajNSxfcYNbm3ueaV6PKpejl8jfYAAAiL5Q/NnCwYQAB0AGAUAAAyXnubbHEZ/sCAAAAAARZWg=="

local TAR_BZ2_B64 <const> =
  "QlpoOTFBWSZTWftqLH0AAPT7hcqAAEBAAf+AGIRubZ5AAACAAhAIMADNphKKAABoAAACVTT1MgAGgAAAKqalPNDVG1G1AzU9NTanqPKcBmsKrFONp8mSgiNPggJSyiluAckAYE4xZRQYkEiolBUalRrg8M5RFkwl0yyyoDkigrmCAL0deBq2rRoSoPotGICxQgMcGrSsmUvqLy62tESPmWJiZo0f1ez81bXaV7RQUZiZYvLeRqTYfG/HNuTOEHm8gy9Pk3uKAQPxdyRThQkPtqLH0A=="

local TAR_ZST_B64 <const> =
  "KLUv/WQAJ3UEAHKGExGwPWADsgCrOsnsItKS9ykZpILXuCDGtMfc8R4eIktnVVRrMnROreYlL8RwQsqsE8wIl9wJYVzmeKak+7yijPbe8l1KIS/et/ff9AYUZRggUClKiQf9HerhCgpwqhmaGD06YBvOphLFgCIdQKwQT01gVKPD9kCeG9CCp6AwDoD9g6kBAxLAFMB4Km+1uTwT"

local function make_tar(path: string)
  local w = assert(Stream.create(path))
  local tw = Tar.writer(w)
  assert(tw:add_dir("adir"))
  assert(tw:add_file("adir/short.txt", "hello there"))
  assert(tw:add_file("bin/tool", "#!/bin/sh\necho hi\n", { mode = 0x1ed }))
  assert(tw:add_symlink("adir/link", "short.txt"))
  assert(tw:close())
end

local function make_zip(path: string)
  local w = assert(Stream.create(path))
  local zw = Zip.writer(w)
  assert(zw:add_dir("adir"))
  assert(zw:add_file("adir/short.txt", "hello there", { method = "store" }))
  assert(zw:close())
end

local function test_create_over_an_archive_keeps_its_permissions(tmp: string)
  for _, name in ipairs({ "kept.tar", "kept.tar.gz", "kept.zip" }) do
    local path = tmp .. "/" .. name
    assert(Fs.write(path, "old", 0x180))
    local writer = assert(Archive.create(path))
    assert(writer:add_file("a.txt", "a"))
    assert(writer:close())
    assert((assert(Fs.stat(path)).mode & 0x1ff) == 0x180, name .. " is opened to others")
  end
end

local function test_open_detects_a_plain_tar_by_its_ustar_magic(tmp: string)
  local path = tmp .. "/a.tar"
  make_tar(path)
  local entries = assert(Archive.list(path))
  local by: mut {string:Archive.Entry} = {}
  for _, e in ipairs(entries) do
    by[e.path] = e
  end
  local adir, short, link = by["adir/"], by["adir/short.txt"], by["adir/link"]
  assert(adir ~= nil and adir.kind == "dir")
  assert(short ~= nil and short.kind == "file" and short.size == 11)
  assert(link ~= nil and link.kind == "symlink" and link.linkpath == "short.txt")
end

local function test_a_zstd_zip_lists_and_extracts_through_archive(tmp: string)
  local path = tmp .. "/z.zip"
  local text = string.rep("zstd in a zip ", 1000)
  local zw = Zip.writer((assert(Stream.create(path))))
  assert(zw:add_dir("adir"))
  assert(zw:add_file("adir/z.txt", text, { method = "zstd" }))
  assert(zw:add_file("adir/s.txt", Stream.from_string(text), { method = "zstd" }))
  assert(zw:close())
  local entries = assert(Archive.list(path))
  local by: mut {string:Archive.Entry} = {}
  for _, e in ipairs(entries) do
    by[e.path] = e
  end
  assert(assert(by["adir/z.txt"]).size == #text and assert(by["adir/s.txt"]).size == #text)
  local dest = tmp .. "/out"
  assert(Archive.extract(path, dest))
  assert(assert(Fs.read(dest .. "/adir/z.txt")) == text)
  assert(assert(Fs.read(dest .. "/adir/s.txt")) == text)
  local written, why = Archive.extract(path, tmp .. "/small", { max_entry_bytes = 4096 })
  assert(written == nil and tostring(why):find("max_entry_bytes (4096 bytes)", 1, true) ~= nil, why)
end

local function test_open_detects_a_zip_by_its_local_header_signature(tmp: string)
  local path = tmp .. "/a.zip"
  make_zip(path)
  local entries = assert(Archive.list(path))
  local by: mut {string:Archive.Entry} = {}
  for _, e in ipairs(entries) do
    by[e.path] = e
  end
  local adir, short = by["adir/"], by["adir/short.txt"]
  assert(adir ~= nil and adir.kind == "dir")
  assert(short ~= nil and short.kind == "file" and short.size == 11)
end

--- The entries of `reader`, by path, and closes it.
local function walked(reader: Archive.Reader): {string:Archive.Entry}
  local by: mut {string:Archive.Entry} = {}
  while true do
    local e, why = reader:next()
    assert(e ~= nil, why)
    if e == false then break end
    by[e.path] = e
  end
  assert(reader:close())
  return by
end

local function test_open_of_a_stream_reads_a_plain_tar_from_a_stream_one_byte_at_a_time(tmp: string)
  local path = tmp .. "/a.tar"
  make_tar(path)
  local bytes = assert(Fs.read(path))
  -- A source that gives a byte per read splits the peek across reads.
  local at: integer = 1
  local source: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, _max_bytes?: integer): (string | false) | (nil, Failure)
      if at > #bytes then return false end
      at = at + 1
      return bytes:sub(at - 1, at - 1)
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
  }
  local by = walked((assert(Archive.open(source))))
  local short, link = by["adir/short.txt"], by["adir/link"]
  assert(short ~= nil and short.size == 11)
  assert(link ~= nil and link.linkpath == "short.txt")
end

local function test_open_of_a_stream_reads_gzip_xz_bzip2_and_zstd_tars()
  -- The zstd tar again behind a skippable frame, as a parallel zstd
  -- (pzstd) begins its output.
  local skipped = "\80\42\77\24\4\0\0\0skip" .. assert(Codec.unbase64(TAR_ZST_B64))
  for _, b64 in ipairs({ TAR_GZ_B64, TAR_XZ_B64, TAR_BZ2_B64, TAR_ZST_B64, Codec.base64(skipped) }) do
    local bytes = assert(Codec.unbase64(b64))
    local by = walked((assert(Archive.open(Stream.from_string(bytes)))))
    local n = 0
    for _ in pairs(by) do
      n = n + 1
    end
    assert(n > 0)
  end
end

local function test_open_of_a_stream_refuses_a_zip_and_an_unrecognized_stream(tmp: string)
  local path = tmp .. "/a.zip"
  make_zip(path)
  local r, why = Archive.open(Stream.from_string((assert(Fs.read(path)))))
  assert(r == nil and tostring(why):find("zip", 1, true) ~= nil, why)
  r, why = Archive.open(Stream.from_string("just some text"))
  assert(r == nil and tostring(why):find("not a recognized archive format", 1, true) ~= nil, why)
  r, why = Archive.open(Stream.from_string(""))
  assert(r == nil and tostring(why):find("not a recognized archive format", 1, true) ~= nil, why)
end

local function test_open_of_a_stream_fails_on_a_truncated_gzip_stream()
  local bytes = assert(Codec.unbase64(TAR_GZ_B64))
  local r = assert(Archive.open(Stream.from_string(bytes:sub(1, #bytes - 30))))
  local failed = false
  while true do
    local e, _ = r:next()
    if e == nil then
      failed = true
      break
    end
    if e == false then break end
  end
  assert(failed, "a truncated stream passed as complete")
end

--- A gzip whose deflate body is a block with no codes at all, which
--- the decompressor once read as literal zeros without end: `next`
--- spun at the tar's end, draining them. It returns an error at once.
local function test_a_gzip_block_with_no_codes_fails_next_rather_than_spinning(tmp: string)
  local bytes = "\31\139\8\0\0\0\0\0\0\255\237\211" .. string.rep("\0", 12)
  local path = tmp .. "/nocodes.tar.gz"
  assert(Fs.write(path, bytes))
  local readers: {Archive.Reader} = {
    assert(Archive.open(path)),
    (assert(Archive.open(Stream.from_string(bytes)))),
  }
  for i, r in ipairs(readers) do
    local e, why = r:next()
    assert(e == nil and tostring(why):find("corrupt compressed data", 1, true) ~= nil, tostring(i) .. ": " .. tostring(why))
    local _, _ = r:close()
  end
end

local function test_open_refuses_an_unrecognized_file(tmp: string)
  local path = tmp .. "/plain.txt"
  assert(Fs.write(path, "just some text, not an archive"))
  local r, trouble = Archive.open(path)
  assert(r == nil and tostring(trouble):find("not a recognized archive format", 1, true) ~= nil, trouble)
end

local function test_extract_writes_files_and_directories_and_keeps_the_mode(tmp: string)
  local archive = tmp .. "/a.tar"
  make_tar(archive)
  local dest = tmp .. "/out"
  local written = assert(Archive.extract(archive, dest))
  table.sort(written) -- checked: overload_none
  assert(#written == 3, table.concat(written, ","))
  assert(assert(Fs.read(dest .. "/adir/short.txt")) == "hello there")
  assert(assert(Fs.status(dest .. "/adir")).is_dir)
  local st = assert(Fs.stat(dest .. "/bin/tool"))
  assert((st.mode & 0x49) ~= 0, string.format("%o", st.mode)) -- some execute bit set
  -- a symlink is skipped by default
  assert(not assert(Fs.status(dest .. "/adir/link")).exists)
end

local function test_extract_strips_a_string_prefix(tmp: string)
  local archive = tmp .. "/a.tar"
  make_tar(archive)
  local dest = tmp .. "/out"
  local written = assert(Archive.extract(archive, dest, { strip_prefix = "adir/" }))
  table.sort(written) -- checked: overload_none
  assert(#written == 1, table.concat(written, ","))
  assert(assert(Fs.read(dest .. "/short.txt")) == "hello there")
end

local function test_extract_strips_leading_path_components(tmp: string)
  local archive = tmp .. "/a.tar"
  make_tar(archive)
  local dest = tmp .. "/out"
  local written = assert(Archive.extract(archive, dest, { strip_components = 1 }))
  table.sort(written) -- checked: overload_none
  -- "adir/" itself strips to nothing and is not written as a directory
  -- of its own; its contents still land at the extraction root.
  assert(#written == 2, table.concat(written, ","))
  assert(assert(Fs.read(dest .. "/short.txt")) == "hello there")
  assert(assert(Fs.read(dest .. "/tool")) == "#!/bin/sh\necho hi\n")
end

--- A whole number held as a float strips as the integer does; any other
--- number is refused before anything is written.
local function test_extract_strips_by_a_whole_float(tmp: string)
  local archive = tmp .. "/a.tar"
  make_tar(archive)
  local float = assert(load("return ...")) as function(number): integer -- checked: cast_refused
  local written = assert(Archive.extract(archive, tmp .. "/out", { strip_components = float(1.0) }))
  assert(#written == 2, table.concat(written, ","))
  assert(assert(Fs.read(tmp .. "/out/tool")) == "#!/bin/sh\necho hi\n")
  local record Refusal
    count: integer
    says: string
  end
  local refusals: {Refusal} = { { count = float(1.5), says = "whole number" }, { count = -1, says = "negative" } }
  for _, refusal in ipairs(refusals) do
    local count, says = refusal.count, refusal.says
    Test.raises(function()
      local _, _ = Archive.extract(archive, tmp .. "/bad", { strip_components = count })
    end, says)
    assert(not assert(Fs.status(tmp .. "/bad")).exists)
  end
end

local function test_extract_applies_a_filter(tmp: string)
  local archive = tmp .. "/a.tar"
  make_tar(archive)
  local dest = tmp .. "/out"
  local written = assert(Archive.extract(archive, dest, {
    filter = function(rel: string): boolean return rel:find("^bin/", 1) ~= nil end,
  }))
  assert(#written == 1 and written[1] == "bin/tool", table.concat(written, ","))
  assert(not assert(Fs.status(dest .. "/adir")).exists)
end

local function test_extract_refuses_an_absolute_entry_path(tmp: string)
  local archive = tmp .. "/evil.tar"
  local w = assert(Stream.create(archive))
  local tw = Tar.writer(w)
  assert(tw:add_file("/etc/passwd", "pwned"))
  assert(tw:close())
  local dest = tmp .. "/out"
  local written, trouble = Archive.extract(archive, dest)
  assert(written == nil and tostring(trouble):find("unsafe entry path", 1, true) ~= nil, trouble)
end

local function test_extract_refuses_a_dotdot_entry_path(tmp: string)
  local archive = tmp .. "/evil.tar"
  local w = assert(Stream.create(archive))
  local tw = Tar.writer(w)
  assert(tw:add_file("../escaped.txt", "pwned"))
  assert(tw:close())
  local dest = tmp .. "/out"
  local written, trouble = Archive.extract(archive, dest)
  assert(written == nil and tostring(trouble):find("unsafe entry path", 1, true) ~= nil, trouble)
  assert(not assert(Fs.status(tmp .. "/escaped.txt")).exists)
end

local function test_extract_refuses_a_backslash_dotdot_entry_path(tmp: string)
  local archive = tmp .. "/evil.tar"
  local w = assert(Stream.create(archive))
  local tw = Tar.writer(w)
  assert(tw:add_file("adir\\..\\..\\escaped.txt", "pwned"))
  assert(tw:close())
  local dest = tmp .. "/out"
  local written, trouble = Archive.extract(archive, dest)
  assert(written == nil and tostring(trouble):find("unsafe entry path", 1, true) ~= nil, trouble)
end

local function test_extract_refuses_a_drive_letter_entry_path(tmp: string)
  local archive = tmp .. "/evil.tar"
  local w = assert(Stream.create(archive))
  local tw = Tar.writer(w)
  assert(tw:add_file("C:evil.txt", "pwned"))
  assert(tw:close())
  local dest = tmp .. "/out"
  local written, trouble = Archive.extract(archive, dest)
  assert(written == nil and tostring(trouble):find("unsafe entry path", 1, true) ~= nil, trouble)
end

local function test_extract_skips_symlinks_by_default_without_erroring(tmp: string)
  local archive = tmp .. "/a.tar"
  make_tar(archive)
  local dest = tmp .. "/out"
  local written = assert(Archive.extract(archive, dest, { links = "skip" }))
  for _, rel in ipairs(written) do
    assert(rel ~= "adir/link")
  end
end

--- A symlink that is passed over counts to no limit, so its path must cost little: neither a filter nor a split of
--- the path is run for it. An unsafe path is still refused.
local function test_extract_passes_over_a_symlink_without_asking_the_filter(tmp: string)
  local archive = tmp .. "/a.tar"
  local tw = assert(Archive.create(archive))
  assert(tw:add_symlink(("a/"):rep(1000) .. "l", "t"))
  assert(tw:add_file("f", "x"))
  assert(tw:close())
  local asked: mut {string} = {}
  local written = assert(Archive.extract(archive, tmp .. "/out", { filter = function(path: string): boolean
    asked[#asked + 1] = path
    return true
  end }))
  assert(#written == 1 and #asked == 1 and asked[1] == "f", table.concat(asked, ","))
  local bad = tmp .. "/bad.tar"
  tw = assert(Archive.create(bad))
  assert(tw:add_symlink("a/../../l", "t"))
  assert(tw:close())
  local none, trouble = Archive.extract(bad, tmp .. "/out")
  assert(none == nil and tostring(trouble):find("unsafe entry path", 1, true) ~= nil, tostring(trouble))
end

local function test_extract_refuses_a_symlink_escaping_the_destination(tmp: string)
  local archive = tmp .. "/evil_link.tar"
  local w = assert(Stream.create(archive))
  local tw = Tar.writer(w)
  assert(tw:add_symlink("adir/link", "../../../../etc/passwd"))
  assert(tw:close())
  local dest = tmp .. "/out"
  local written, trouble = Archive.extract(archive, dest, { links = "create" })
  assert(written == nil and tostring(trouble):find("escaping the destination", 1, true) ~= nil, trouble)
end

--- A link entry where the destination holds a directory is refused,
--- and the directory and what it holds are left alone.
local function test_extract_refuses_a_link_over_a_directory(tmp: string)
  local archive = tmp .. "/over_dir.tar"
  local w = assert(Stream.create(archive))
  local tw = Tar.writer(w)
  assert(tw:add_symlink("adir", "elsewhere"))
  assert(tw:close())
  local dest = tmp .. "/out"
  assert(Fs.mkdirs(dest .. "/adir"))
  assert(Fs.write(dest .. "/adir/kept.txt", "kept"))
  local written, trouble = Archive.extract(archive, dest, { links = "create" })
  assert(written == nil and tostring(trouble):find("archive: " .. dest .. "/adir is a directory", 1, true) ~= nil,
    tostring(trouble))
  assert(Fs.read(dest .. "/adir/kept.txt") == "kept")
end

local function test_extract_refuses_a_backslash_symlink_target(tmp: string)
  local archive = tmp .. "/evil_link.tar"
  local w = assert(Stream.create(archive))
  local tw = Tar.writer(w)
  assert(tw:add_symlink("adir/link", "..\\..\\..\\..\\etc\\passwd"))
  assert(tw:close())
  local dest = tmp .. "/out"
  local written, trouble = Archive.extract(archive, dest, { links = "create" })
  assert(written == nil and tostring(trouble):find("escaping the destination", 1, true) ~= nil, trouble)
end

local function test_extract_creates_a_safe_symlink(tmp: string)
  local archive = tmp .. "/a.tar"
  make_tar(archive)
  local dest = tmp .. "/out"
  local written = assert(Archive.extract(archive, dest, { links = "create" }))
  local found = false
  for _, rel in ipairs(written) do
    if rel == "adir/link" then found = true end
  end
  assert(found)
  local target = assert(Fs.readlink(dest .. "/adir/link"))
  assert(target == "short.txt", target)
end

local function test_extract_a_gzip_compressed_tar_made_by_system_tar(tmp: string)
  local path = tmp .. "/a.tar.gz"
  assert(Fs.write(path, (assert(Codec.unbase64(TAR_GZ_B64)))))
  local dest = tmp .. "/out"
  local written = assert(Archive.extract(path, dest))
  table.sort(written) -- checked: overload_none
  assert(#written == 3, table.concat(written, ","))
  assert(assert(Fs.read(dest .. "/src/short.txt")) == "hello there")
end

local function test_extract_an_xz_compressed_tar_made_by_system_tar(tmp: string)
  local path = tmp .. "/a.tar.xz"
  assert(Fs.write(path, (assert(Codec.unbase64(TAR_XZ_B64)))))
  local dest = tmp .. "/out"
  local written = assert(Archive.extract(path, dest))
  table.sort(written) -- checked: overload_none
  assert(#written == 3, table.concat(written, ","))
  assert(assert(Fs.read(dest .. "/src/short.txt")) == "hello there")
end

local function test_extract_a_bzip2_compressed_tar_made_by_system_tar(tmp: string)
  local path = tmp .. "/a.tar.bz2"
  assert(Fs.write(path, (assert(Codec.unbase64(TAR_BZ2_B64)))))
  local dest = tmp .. "/out"
  local written = assert(Archive.extract(path, dest))
  table.sort(written) -- checked: overload_none
  assert(#written == 3, table.concat(written, ","))
  assert(assert(Fs.read(dest .. "/src/short.txt")) == "hello there")
end

local function test_extract_a_zstd_compressed_tar_made_by_system_tar(tmp: string)
  local path = tmp .. "/a.tar.zst"
  assert(Fs.write(path, (assert(Codec.unbase64(TAR_ZST_B64)))))
  local dest = tmp .. "/out"
  local extracted = assert(Archive.extract(path, dest))
  local written: mut {string} = {}
  for _, name in ipairs(extracted) do
    written[#written + 1] = name
  end
  table.sort(written)
  assert(#written == 3, table.concat(written, ","))
  assert(assert(Fs.read(dest .. "/src/short.txt")) == "hello there")
end

--- A tar at `path` built by `build`, for the extraction cases below.
local function tar_of(path: string, build: function(Tar.Writer))
  local tw = Tar.writer((assert(Stream.create(path))))
  build(tw)
  assert(tw:close())
end

local function test_extract_refuses_a_symlink_chain_that_climbs_out(tmp: string)
  -- a -> . and a/a2 -> .. : a/a2 lexically stays inside, but a/a2
  -- really is dest/.. once `a` is a link, so a/a2/pwned would land
  -- beside dest
  local archive = tmp .. "/chain.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_symlink("a", "."))
    assert(tw:add_symlink("a/a2", ".."))
    assert(tw:add_file("a/a2/pwned", "escaped\n"))
  end)
  local dest = tmp .. "/work/dest"
  local written, trouble = Archive.extract(archive, dest, { links = "create" })
  assert(written == nil and tostring(trouble):find("through a symlink", 1, true) ~= nil, trouble)
  assert(not assert(Fs.status(tmp .. "/work/pwned")).exists)
  assert(not assert(Fs.status(tmp .. "/work/a2")).exists)
end

local function test_extract_refuses_a_symlink_placed_inside_another_symlink(tmp: string)
  -- the same chain without the file: making a/a2 would need writing
  -- inside the link `a`
  local archive = tmp .. "/chain.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_symlink("a", "."))
    assert(tw:add_symlink("a/a2", ".."))
  end)
  local dest = tmp .. "/work/dest"
  local written, trouble = Archive.extract(archive, dest, { links = "create" })
  assert(written == nil and tostring(trouble):find("through a symlink", 1, true) ~= nil, trouble)
  assert(not assert(Fs.status(tmp .. "/work/dest/a2")).exists)
end

local function test_extract_refuses_a_directory_entry_later_replaced_by_a_symlink(tmp: string)
  local archive = tmp .. "/swap.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_dir("d"))
    assert(tw:add_symlink("d", "."))
    assert(tw:add_file("d/pwned", "escaped\n"))
  end)
  local dest = tmp .. "/work/dest"
  local written, trouble = Archive.extract(archive, dest, { links = "create" })
  assert(written == nil and tostring(trouble):find("through a symlink", 1, true) ~= nil, trouble)
  assert(not assert(Fs.status(tmp .. "/work/pwned")).exists)
end

local function test_extract_lets_a_later_entry_replace_a_pending_symlink(tmp: string)
  local archive = tmp .. "/dup.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_symlink("x", "."))
    assert(tw:add_file("x", "a regular file after all"))
  end)
  local dest = tmp .. "/out"
  assert(Archive.extract(archive, dest, { links = "create" }))
  assert(assert(Fs.read(dest .. "/x")) == "a regular file after all")
  assert(link_of(dest .. "/x") == nil)
end

local function test_extract_refuses_a_link_target_that_walks_through_another_link(tmp: string)
  -- l -> . is fine; m -> l/.. reads as "inside" lexically, but `l` is
  -- a link to dest itself, so l/.. is dest's parent
  local archive = tmp .. "/through.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_symlink("l", "."))
    assert(tw:add_symlink("m", "l/.."))
  end)
  local dest = tmp .. "/out"
  local written, trouble = Archive.extract(archive, dest, { links = "create" })
  assert(written == nil and tostring(trouble):find("runs through another symlink", 1, true) ~= nil, trouble)
end

local function test_extract_refuses_a_link_target_through_a_missing_directory(tmp: string)
  -- x -> b/.. with no `b`: on a case-insensitive filesystem the link
  -- B -> . stands for `b`, and x becomes dest's parent
  local archive = tmp .. "/case.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_symlink("x", "b/.."))
    assert(tw:add_symlink("B", "."))
  end)
  local written, trouble = Archive.extract(archive, tmp .. "/out", { links = "create" })
  assert(written == nil and tostring(trouble):find("runs through another symlink or a missing directory", 1,
    true) ~= nil, trouble)
  assert(link_of(tmp .. "/out/x") == nil)
end

local function test_extract_creates_links_through_real_directories(tmp: string)
  local archive = tmp .. "/libs.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_file("lib/libfoo.so.1", "elf"))
    assert(tw:add_symlink("lib/libfoo.so", "libfoo.so.1"))
    assert(tw:add_file("lib/x", "tool"))
    assert(tw:add_symlink("bin/x", "../lib/x"))
    assert(tw:add_symlink("bin/y", "../lib/../lib/x"))
  end)
  local dest = tmp .. "/out"
  assert(Archive.extract(archive, dest, { links = "create" }))
  assert(assert(Fs.read(dest .. "/lib/libfoo.so")) == "elf")
  assert(assert(Fs.read(dest .. "/bin/x")) == "tool")
  assert(assert(Fs.read(dest .. "/bin/y")) == "tool")
end

local function test_extract_refuses_to_write_through_a_symlink_already_in_dest(tmp: string)
  local archive = tmp .. "/a.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_file("sub/f", "x"))
  end)
  local dest = tmp .. "/out"
  assert(Fs.mkdirs(dest))
  assert(Fs.mkdirs(tmp .. "/elsewhere"))
  assert(Fs.symlink(tmp .. "/elsewhere", dest .. "/sub"))
  local written, trouble = Archive.extract(archive, dest)
  assert(written == nil and tostring(trouble):find("through a symlink", 1, true) ~= nil, trouble)
  assert(not assert(Fs.status(tmp .. "/elsewhere/f")).exists)
end

--- A pax header naming `key` with a value holding a NUL, then a
--- ustar entry of `typeflag` it applies to.
local function nul_pax_tar(key: string, typeflag: string, name: string): string
  local c = Stream.collect()
  local tw = Tar.writer(c)
  if typeflag == "2" then
    assert(tw:add_symlink(name, "placeholder"))
  else
    assert(tw:add_file(name, ""))
  end
  assert(tw:close())
  local ustar = c:result()
  local rec = " " .. key .. "=..\0/x\n"
  rec = tostring(#rec + 2) .. rec
  local c2 = Stream.collect()
  local tw2 = Tar.writer(c2)
  -- borrow a real header block for the pax entry, then retype it
  assert(tw2:add_file("PaxHeaders/p", rec))
  assert(tw2:close())
  local pax = c2:result():sub(1, 1024)
  local block = pax:sub(1, 156) .. "x" .. pax:sub(158, 512)
  local sum = 256
  for i = 1, 148 do
    sum = sum + String.byte_at(block, i)
  end
  for i = 157, 512 do
    sum = sum + String.byte_at(block, i)
  end
  block = block:sub(1, 148) .. string.format("%06o", sum) .. "\0 " .. block:sub(157)
  return block .. pax:sub(513, 1024) .. ustar
end

local function test_extract_refuses_a_nul_byte_in_a_pax_link_target(tmp: string)
  local archive = tmp .. "/nul.tar"
  assert(Fs.write(archive, nul_pax_tar("linkpath", "2", "l")))
  local written, trouble = Archive.extract(archive, tmp .. "/out", { links = "create" })
  assert(written == nil and tostring(trouble):find("NUL", 1, true) ~= nil, trouble)
end

local function test_extract_refuses_a_nul_byte_in_a_pax_path(tmp: string)
  local archive = tmp .. "/nul.tar"
  assert(Fs.write(archive, nul_pax_tar("path", "0", "f")))
  local written, trouble = Archive.extract(archive, tmp .. "/out")
  assert(written == nil and tostring(trouble):find("NUL", 1, true) ~= nil, trouble)
end

local function test_extract_never_commits_a_file_that_fails_its_crc(tmp: string)
  local c = Stream.collect()
  local zw = Zip.writer(c)
  assert(zw:add_file("f.txt", "hello", { method = "store" }))
  assert(zw:close())
  local raw = c:result()
  local at = assert(raw:find("hello", 1, true))
  local archive = tmp .. "/bad.zip"
  assert(Fs.write(archive, raw:sub(1, at - 1) .. "jello" .. raw:sub(at + 5)))
  local dest = tmp .. "/out"
  assert(Fs.mkdirs(dest))
  assert(Fs.write(dest .. "/f.txt", "ORIGINAL"))
  local written, trouble = Archive.extract(archive, dest)
  assert(written == nil and tostring(trouble):find("crc32", 1, true) ~= nil, trouble)
  assert(assert(Fs.read(dest .. "/f.txt")) == "ORIGINAL")
  local left = assert(Fs.list(dest))
  assert(#left == 1, table.concat(left, ","))
end

local function test_extract_fails_on_a_truncated_compressed_tar(tmp: string)
  local c = Stream.collect()
  local gz = Stream.transform_writer(c, (assert(Compress.encoder("gzip"))))
  local tw = Tar.writer(gz)
  assert(tw:add_file("f.txt", "complete"))
  assert(tw:close())
  local whole = c:result()
  local archive = tmp .. "/trunc.tar.gz"
  -- drop the gzip trailer: every tar block is still there
  assert(Fs.write(archive, whole:sub(1, #whole - 8)))
  local written, trouble = Archive.extract(archive, tmp .. "/out")
  assert(written == nil and tostring(trouble):find("truncated", 1, true) ~= nil, trouble)
  local listed, ltrouble = Archive.list(archive)
  assert(listed == nil and ltrouble.message ~= "", tostring(ltrouble))
  -- the whole one is fine
  assert(Fs.write(archive, whole))
  assert(Archive.extract(archive, tmp .. "/out2"))
end

local function test_extract_fails_on_a_hardlink(tmp: string)
  local archive = tmp .. "/hard.tar"
  local c = Stream.collect()
  local tw = Tar.writer(c)
  assert(tw:add_file("f", "x"))
  assert(tw:add_symlink("h", "f"))
  assert(tw:close())
  -- retype the symlink as a hard link (typeflag 1)
  local raw = c:result()
  local block = raw:sub(1025, 1536)
  block = block:sub(1, 156) .. "1" .. block:sub(158)
  local sum = 256
  for i = 1, 148 do
    sum = sum + String.byte_at(block, i)
  end
  for i = 157, 512 do
    sum = sum + String.byte_at(block, i)
  end
  block = block:sub(1, 148) .. string.format("%06o", sum) .. "\0 " .. block:sub(157)
  assert(Fs.write(archive, raw:sub(1, 1024) .. block .. raw:sub(1537)))
  local written, trouble = Archive.extract(archive, tmp .. "/out")
  assert(written == nil and tostring(trouble):find("h: unsupported entry kind 'hardlink'", 1, true) ~= nil,
    trouble)
end

local function test_extract_restores_mtimes(tmp: string)
  local archive = tmp .. "/t.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_dir("d", { mtime = 1000000000 }))
    assert(tw:add_file("d/f", "x", { mtime = 1200000000 }))
  end)
  local dest = tmp .. "/out"
  assert(Archive.extract(archive, dest))
  assert((assert(Fs.stat(dest .. "/d/f"))).mtime == 1200000000)
  assert((assert(Fs.stat(dest .. "/d"))).mtime == 1000000000)
end

--- An archived time past 2262, when nanoseconds since the epoch no
--- longer fit in an integer, is restored as it is (2300-01-01 here):
--- the file carries what setting that time gives any file on this
--- filesystem, which is 2300 itself where it counts seconds (ext4) and
--- its own last time where it counts nanoseconds (APFS).
local function test_extract_restores_an_mtime_past_2262(tmp: string)
  local probe = tmp .. "/probe"
  assert(Fs.write(probe, "p"))
  assert(Fs.set_mtime(probe, 10413792000))
  local want = assert(Fs.stat(probe))
  local archive = tmp .. "/t.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_file("far", "x", { mtime = 10413792000 }))
  end)
  local dest = tmp .. "/out"
  assert(Archive.extract(archive, dest))
  local far = assert(Fs.stat(dest .. "/far"))
  assert(far.mtime == want.mtime and far.mtime_ns == want.mtime_ns,
    tostring(far.mtime) .. "." .. tostring(far.mtime_ns) .. " ~= " .. tostring(want.mtime) .. "." .. tostring(want.mtime_ns))
end

local function test_extract_stops_at_max_entries(tmp: string)
  local archive = tmp .. "/t.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_file("a", string.rep("a", 600)))
    assert(tw:add_file("b", string.rep("b", 600)))
  end)
  local written, trouble = Archive.extract(archive, tmp .. "/o1", { max_entries = 1 })
  assert(written == nil and tostring(trouble):find("more than 1 entry", 1, true) ~= nil, trouble)
  assert(not assert(Fs.status(tmp .. "/o1/b")).exists)
  assert(Archive.extract(archive, tmp .. "/o2", { max_entries = 2 }))
  assert(assert(Fs.read(tmp .. "/o2/b")) == string.rep("b", 600))
  -- A negative limit is a mistake, not a failure to report.
  Test.raises(function()
    local _, _ = Archive.extract(archive, tmp .. "/o3", { max_entries = -1 })
  end)
end

--- A tar of one file `name` whose header claims `claimed` bytes and
--- whose archive ends after a few: all a bomb of a tar costs to send.
local function tar_claiming(name: string, claimed: integer): string
  local c = Stream.collect()
  local tw = Tar.writer(c)
  assert(tw:add_file(name, "tiny"))
  assert(tw:close())
  local block = c:result():sub(1, 512)
  block = block:sub(1, 124) .. string.format("%011o", claimed) .. "\0" .. block:sub(137)
  local sum = 256
  for i = 1, 148 do
    sum = sum + String.byte_at(block, i)
  end
  for i = 157, 512 do
    sum = sum + String.byte_at(block, i)
  end
  return block:sub(1, 148) .. string.format("%06o", sum) .. "\0 " .. block:sub(157) .. "tiny"
end

--- A zip of the files `bodies` names, deflated; `bodies` is ordered.
local function zip_of(path: string, names: {string}, bodies: {string})
  local zw = Zip.writer((assert(Stream.create(path))))
  for i, name in ipairs(names) do
    assert(zw:add_file(name, Array.at(bodies, i)))
  end
  assert(zw:close())
end

--- Nothing is left in `dir` but `kept`: no file of a refused entry and
--- no temporary beside where it would have gone.
local function holds_only(dir: string, kept: mut {string})
  local names = assert(Fs.list(dir))
  table.sort(names) -- checked: overload_none
  table.sort(kept)
  assert(table.concat(names, ",") == table.concat(kept, ","), table.concat(names, ","))
end

local function test_max_entry_bytes_bounds_the_decoded_output_of_a_zstd_zip_entry(tmp: string)
  local archive = tmp .. "/zbomb.zip"
  local big = string.rep("\0", 4 << 20)
  local zw = Zip.writer((assert(Stream.create(archive))))
  assert(zw:add_file("big", big, { method = "zstd" }))
  assert(zw:close())
  assert(#assert(Fs.read(archive)) < 8192, "the bomb is not small")
  -- 4 MiB decoded from a few hundred bytes: the limit counts the decoded size.
  local dest = tmp .. "/out"
  local written, why = Archive.extract(archive, dest, { max_entry_bytes = 4096 })
  assert(written == nil, "extracted a bomb")
  assert(tostring(why):find("archive: big is larger than max_entry_bytes (4096 bytes)", 1, true), why)
  holds_only(dest, {})
  -- An entry whose decoded size is within the limit is extracted.
  assert(Archive.extract(archive, tmp .. "/at", { max_entry_bytes = #big }))
  assert(assert(Fs.read(tmp .. "/at/big")) == big)
  written, why = Archive.extract(archive, tmp .. "/over", { max_entry_bytes = #big - 1 })
  assert(written == nil and tostring(why):find("max_entry_bytes (4194303 bytes)", 1, true) ~= nil, tostring(why))
  holds_only(tmp .. "/over", {})
end

local function test_extract_refuses_a_zip_bomb_and_leaves_no_file(tmp: string)
  local archive = tmp .. "/bomb.zip"
  zip_of(archive, { "big" }, { string.rep("\0", 4 << 20) })
  assert(#assert(Fs.read(archive)) < 8192, "the bomb is not small")
  local dest = tmp .. "/out"
  local written, why = Archive.extract(archive, dest, { max_entry_bytes = 4096 })
  assert(written == nil, "extracted a bomb")
  assert(tostring(why):find("archive: big is larger than max_entry_bytes (4096 bytes)", 1, true), why)
  holds_only(dest, {})
  written, why = Archive.extract(archive, tmp .. "/out2", { max_bytes = 4096 })
  assert(written == nil and tostring(why):find("max_bytes (4096 bytes)", 1, true) ~= nil and tostring(why):find("big", 1, true) ~= nil, why)
  holds_only(tmp .. "/out2", {})
end

local function test_extract_refuses_a_tar_claiming_four_gib_by_default(tmp: string)
  local archive = tmp .. "/claim.tar"
  assert(Fs.write(archive, tar_claiming("huge", 1 << 32)))
  local written, why = Archive.extract(archive, tmp .. "/out")
  assert(written == nil, "extracted a claimed 4 GiB")
  assert(tostring(why):find("archive: huge is larger than max_entry_bytes (1073741824 bytes)", 1, true), why)
  holds_only(tmp .. "/out", {})
  -- The total is a limit of its own, whatever the per-entry one allows.
  written, why = Archive.extract(archive, tmp .. "/out2", { max_entry_bytes = math.maxinteger,
    max_bytes = 1 << 31 })
  assert(written == nil and tostring(why):find("would write more than max_bytes (2147483648 bytes)", 1, true) ~= nil, why)
  holds_only(tmp .. "/out2", {})
end

local function test_extract_refuses_a_tgz_bomb_and_leaves_no_file(tmp: string)
  local c = Stream.collect()
  local gz = Stream.transform_writer(c, (assert(Compress.encoder("gzip"))))
  local tw = Tar.writer(gz)
  assert(tw:add_file("small", "fine"))
  assert(tw:add_file("big", string.rep("\0", 4 << 20)))
  assert(tw:close())
  assert(gz:close())
  local archive = tmp .. "/bomb.tgz"
  assert(Fs.write(archive, c:result()))
  assert(#c:result() < 8192, "the bomb is not small")
  local written, why = Archive.extract(archive, tmp .. "/out", { max_entry_bytes = 4096 })
  assert(written == nil and tostring(why):find("archive: big is larger than max_entry_bytes", 1, true) ~= nil, why)
  -- The entry before it stays, as a failure partway leaves it.
  holds_only(tmp .. "/out", { "small" })
  written, why = Archive.extract(archive, tmp .. "/out2", { max_bytes = 100 })
  assert(written == nil and tostring(why):find("max_bytes (100 bytes)", 1, true) ~= nil, why)
  holds_only(tmp .. "/out2", { "small" })
end

--- A reader of one regular file `path` of size `size` as its header says,
--- whose body returns `answer(asked)` for each `read`.
local function reader_of_one_file(path: string, size: integer,
                                  answer: function(integer): string?, string): Archive.Reader
  local entry: Archive.Entry = { -- checked: literal_shape
    path = path, kind = "file", mode = 0x1a4, size = size, mtime = 0, linkpath = "",
    open = function(_self: Archive.Entry): (Stream.Reader) | (nil, Failure)
      local r: Stream.Reader = { -- checked: literal_shape
        read = function(_self: Stream.Reader, max_bytes?: integer): (string | false) | (nil, Failure)
          local chunk, why = answer(max_bytes or 65536)
          if chunk == nil then
            if why == "" then return false end
            return nil, Failure.new(why)
          end
          return chunk
        end,
        close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
      }
      return r
    end,
  }
  local given: boolean = false
  return { -- checked: literal_shape
    next = function(_self: Archive.Reader): (Archive.Entry | false) | (nil, Failure)
      if given then return false end
      given = true
      return entry
    end,
    close = function(_self: Archive.Reader): (true) | (nil, Failure) return true end,
  }
end

local function test_extract_counts_the_bytes_it_writes_not_the_size_a_header_records(tmp: string)
  local sent: integer = 0
  local reader = reader_of_one_file("grows", 1, function(asked: integer): string?, string
    sent = sent + asked
    return string.rep("x", asked), ""
  end)
  local written, why = Archive.extract(reader, tmp .. "/out", { max_entry_bytes = 1000 })
  assert(written == nil, "extracted a body that outgrew its header")
  assert(tostring(why):find("grows is larger than max_entry_bytes (1000 bytes)", 1, true), why)
  -- A body that gives whatever it is asked is never asked for more than
  -- one byte past the limit.
  assert(sent <= 1001, "asked for " .. tostring(sent) .. " bytes")
  holds_only(tmp .. "/out", {})
end

local function test_extract_refusing_a_file_keeps_the_one_already_at_its_path(tmp: string)
  -- Stream.create writes a temporary and renames it on close, so a file
  -- refused partway never replaces the one it would have.
  local archive = tmp .. "/t.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_file("a", string.rep("n", 600)))
  end)
  local dest = tmp .. "/out"
  assert(Fs.mkdirs(dest))
  assert(Fs.write(dest .. "/a", "old"))
  local written, why = Archive.extract(archive, dest, { max_entry_bytes = 100 })
  assert(written == nil and tostring(why):find("max_entry_bytes (100 bytes)", 1, true) ~= nil, tostring(why))
  assert(assert(Fs.read(dest .. "/a")) == "old")
  holds_only(dest, { "a" })
  written, why = Archive.extract(archive, dest, { max_bytes = 100 })
  assert(written == nil and tostring(why):find("max_bytes (100 bytes)", 1, true) ~= nil, tostring(why))
  assert(assert(Fs.read(dest .. "/a")) == "old")
  holds_only(dest, { "a" })
end

local function test_extract_a_body_that_fails_to_read_leaves_no_file(tmp: string)
  local reads: integer = 0
  local reader = reader_of_one_file("half", 10, function(_asked: integer): string?, string
    reads = reads + 1
    if reads == 1 then return "12345", "" end
    return nil, "disk on fire"
  end)
  local written, why = Archive.extract(reader, tmp .. "/out", {})
  assert(written == nil and tostring(why) == "disk on fire", tostring(why))
  assert(reads == 2)
  -- Neither the file nor the temporary it was staged in.
  holds_only(tmp .. "/out", {})
end

local function test_extract_caps_a_file_at_exactly_max_entry_bytes(tmp: string)
  local archive = tmp .. "/t.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_file("a", string.rep("a", 600)))
  end)
  assert(Archive.extract(archive, tmp .. "/at", { max_entry_bytes = 600 }))
  assert(assert(Fs.read(tmp .. "/at/a")) == string.rep("a", 600))
  local written, why = Archive.extract(archive, tmp .. "/over", { max_entry_bytes = 599 })
  assert(written == nil and tostring(why):find("archive: a is larger than max_entry_bytes (599 bytes)", 1, true) ~= nil, why)
  holds_only(tmp .. "/over", {})
end

local function test_extract_caps_all_the_files_at_exactly_max_bytes(tmp: string)
  local archive = tmp .. "/t.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_file("a", string.rep("a", 600)))
    assert(tw:add_file("d/b", string.rep("b", 600)))
    assert(tw:add_file("c", string.rep("c", 600)))
  end)
  assert(Archive.extract(archive, tmp .. "/at", { max_bytes = 1800 }))
  assert(assert(Fs.read(tmp .. "/at/c")) == string.rep("c", 600))
  local written, why = Archive.extract(archive, tmp .. "/over", { max_bytes = 1799 })
  assert(written == nil and tostring(why):find("archive: extracting c would write more than max_bytes (1799 bytes)", 1, true) ~= nil, why)
  -- Refused before the file that passes it, after those within it.
  holds_only(tmp .. "/over", { "a", "d" })
  assert(assert(Fs.read(tmp .. "/over/d/b")) == string.rep("b", 600))
  -- A cap of its own for each file does not add up to more than the total.
  written, why = Archive.extract(archive, tmp .. "/each", { max_entry_bytes = 600, max_bytes = 1200 })
  assert(written == nil and tostring(why):find("max_bytes (1200 bytes)", 1, true) ~= nil, why)
end

local function test_extract_counts_only_the_files_it_writes(tmp: string)
  local archive = tmp .. "/t.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_dir("d"))
    assert(tw:add_file("d/skipped", string.rep("s", 5000)))
    assert(tw:add_file("d/kept", "12345"))
    assert(tw:add_symlink("d/link", "kept"))
  end)
  local written = assert(Archive.extract(archive, tmp .. "/out", { max_bytes = 5, max_entry_bytes = 5,
    links = "create", filter = function(p: string): boolean return p ~= "d/skipped" end }))
  assert(#written == 3, table.concat(written, ","))
  -- A cap of nothing lets through what holds nothing.
  local empty = tmp .. "/e.tar"
  tar_of(empty, function(tw: Tar.Writer)
    assert(tw:add_file("zero", ""))
  end)
  assert(Archive.extract(empty, tmp .. "/zero", { max_bytes = 0, max_entry_bytes = 0 }))
  assert(assert(Fs.read(tmp .. "/zero/zero")) == "")
  local none, why = Archive.extract(archive, tmp .. "/none", { max_bytes = 0 })
  assert(none == nil and tostring(why):find("max_bytes (0 bytes)", 1, true) ~= nil, why)
end

local function test_extract_limits_reach_a_reader_and_can_be_lifted(tmp: string)
  local float = assert(load("return ...")) as function(number): integer -- checked: cast_refused
  local sink = Stream.collect()
  local tw = Tar.writer(sink)
  assert(tw:add_file("a", string.rep("a", 2000)))
  assert(tw:close())
  local function open(): Archive.Reader
    return (assert(Archive.open(Stream.from_string(sink:result()))))
  end
  local written, why = Archive.extract(open(), tmp .. "/o1", { max_entry_bytes = 1999 })
  assert(written == nil and tostring(why):find("max_entry_bytes (1999 bytes)", 1, true) ~= nil, why)
  written, why = Archive.extract(open(), tmp .. "/o2", { max_bytes = 1999 })
  assert(written == nil and tostring(why):find("max_bytes (1999 bytes)", 1, true) ~= nil, why)
  holds_only(tmp .. "/o2", {})
  -- The limit of a whole number held as a float, and the largest one.
  assert(Archive.extract(open(), tmp .. "/o3", { max_bytes = float(2000.0) }))
  assert(Archive.extract(open(), tmp .. "/o4", { max_bytes = math.maxinteger,
    max_entry_bytes = math.maxinteger }))
  assert(assert(Fs.read(tmp .. "/o4/a")) == string.rep("a", 2000))
end

local function test_extract_byte_limits_that_are_not_whole_numbers_of_bytes_raise(tmp: string)
  local archive = tmp .. "/t.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_file("a", "a"))
  end)
  local float = assert(load("return ...")) as function(number): integer -- checked: cast_refused
  for _, name in ipairs({ "max_bytes", "max_entry_bytes" }) do
    local function try(count: number): string
      local value = float(count)
      local opts: Archive.ExtractOptions = {}
      if name == "max_bytes" then opts.max_bytes = value else opts.max_entry_bytes = value end
      local ok, why = pcall(function(): boolean
        local _, _ = Archive.extract(archive, tmp .. "/o", opts)
        return true
      end)
      assert(not ok, name .. " = " .. tostring(value) .. " was taken")
      return tostring(why)
    end
    assert(try(-1):find("archive_test:%d+: archive: " .. name .. " is negative"))
    assert(try(1.5):find("archive: " .. name .. " is not a whole number of bytes", 1, true))
    assert(try(0 / 0):find("archive: " .. name .. " is not a whole number of bytes", 1, true))
    assert(try(-math.huge):find("archive: " .. name .. " is not a whole number of bytes", 1, true))
  end
  local reader = assert(Archive.open(archive))
  local ok, why = pcall(function(): boolean
    local _, _ = Archive.extract(reader, tmp .. "/o", { max_bytes = -1 })
    return true
  end)
  assert(not ok and tostring(why):find("archive_test:%d+: archive: max_bytes is negative") ~= nil, tostring(why))
  assert(reader:close())
end

local function test_extract_strip_matches_whole_components_only(tmp: string)
  local archive = tmp .. "/t.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_file("a/x", "in a"))
    assert(tw:add_file("abc/x", "in abc"))
  end)
  for _, prefix in ipairs({ "a", "a/" }) do
    local dest = tmp .. "/out-" .. tostring(#prefix)
    local written = assert(Archive.extract(archive, dest, { strip_prefix = prefix }))
    assert(#written == 1 and written[1] == "x", prefix .. ": " .. table.concat(written, ","))
    assert(assert(Fs.read(dest .. "/x")) == "in a")
  end
end

--- Both strips at once: the prefix is matched first, then the count
--- drops components from what is left.
local function test_extract_strips_a_prefix_then_components(tmp: string)
  local archive = tmp .. "/t.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_file("pkg/v1/src/x", "in src"))
    assert(tw:add_file("other/v1/src/y", "elsewhere"))
    assert(tw:add_file("pkg/v1", "too short"))
  end)
  local dest = tmp .. "/out"
  local written = assert(Archive.extract(archive, dest,
    { strip_prefix = "pkg", strip_components = 1 }))
  assert(#written == 1 and written[1] == "src/x", table.concat(written, ","))
  assert(assert(Fs.read(dest .. "/src/x")) == "in src")
end

local function test_extract_creates_a_zip_symlink_as_a_symlink(tmp: string)
  local ZIP_B64 = "UEsDBAoAAAAAADItN13z+cmLFAAAABQAAAANABwAc3JjL3Nob3J0LnR4dFVUCQADkGazapBms2p1eAsAAQQAAAAABAAAAABzaG9ydCBmaWxlIGNvbnRlbnRzClBLAwQKAAAAAAAyLTddI9j0uAkAAAAJAAAADgAcAHNyYy9hZGlyL2FsaW5rVVQJAAOQZrNqkGazanV4CwABBAAAAAAEAAAAAHNob3J0LnR4dFBLAwQUAAAACAA4LTdd0RXq2CAAAACZCAAACwAcAHNyYy9iaWcudHh0VVQJAAOcZrNqn2azanV4CwABBAAAAAAEAAAAAEtJTctJLElVyE1VSBlljjJHmaPMUeYoc5Q5yhxIJhcAUEsDBAoAAAAAADgtN13z+cmLFAAAABQAAAAUABwAc3JjL3Nob3J0X3N0b3JlZC50eHRVVAkAA5xms2qfZrNqdXgLAAEEAAAAAAQAAAAAc2hvcnQgZmlsZSBjb250ZW50cwpQSwECHgMKAAAAAAAyLTdd8/nJixQAAAAUAAAADQAYAAAAAAABAAAApIEAAAAAc3JjL3Nob3J0LnR4dFVUBQADkGazanV4CwABBAAAAAAEAAAAAFBLAQIeAwoAAAAAADItN10j2PS4CQAAAAkAAAAOABgAAAAAAAAAAAD/oVsAAABzcmMvYWRpci9hbGlua1VUBQADkGazanV4CwABBAAAAAAEAAAAAFBLAQIeAxQAAAAIADgtN13RFerYIAAAAJkIAAALABgAAAAAAAEAAACkgawAAABzcmMvYmlnLnR4dFVUBQADnGazanV4CwABBAAAAAAEAAAAAFBLAQIeAwoAAAAAADgtN13z+cmLFAAAABQAAAAUABgAAAAAAAAAAACkgREBAABzcmMvc2hvcnRfc3RvcmVkLnR4dFVUBQADnGazanV4CwABBAAAAAAEAAAAAFBLBQYAAAAABAAEAFIBAABzAQAAAAA="
  local archive = tmp .. "/sys.zip"
  assert(Fs.write(archive, (assert(Codec.unbase64(ZIP_B64)))))
  local entries = assert(Archive.list(archive))
  local kinds: mut {string:string} = {}
  for _, e in ipairs(entries) do
    kinds[e.path] = e.kind
  end
  assert(kinds["src/adir/alink"] == "symlink")
  local dest = tmp .. "/out"
  assert(Archive.extract(archive, dest, { links = "create" }))
  assert(link_of(dest .. "/src/adir/alink") == "short.txt")
  -- skipped by default, like a tar symlink, rather than written as a file
  local dest2 = tmp .. "/out2"
  assert(Archive.extract(archive, dest2))
  assert(not assert(Fs.status(dest2 .. "/src/adir/alink")).exists)
end

local function test_listed_entries_refuse_to_open_rather_than_read_a_closed_file(tmp: string)
  for _, name in ipairs({ "a.tar", "a.zip" }) do
    local path = tmp .. "/" .. name
    if name == "a.tar" then make_tar(path) else make_zip(path) end
    local entries = assert(Archive.list(path))
    for _, e in ipairs(entries) do
      local body, _ = e:open()
      assert(body == nil, name .. ": " .. e.path)
    end
  end
end

local function test_extract_refuses_a_write_under_a_checked_directory_once_a_symlink_replaces_it(
    tmp: string)
  local archive = tmp .. "/swap2.tar"
  tar_of(archive, function(tw: Tar.Writer)
    assert(tw:add_dir("d"))
    assert(tw:add_file("d/first", "fine\n"))
    assert(tw:add_symlink("d", "."))
    assert(tw:add_file("d/second", "escaped\n"))
  end)
  local dest = tmp .. "/work/dest"
  local written, trouble = Archive.extract(archive, dest, { links = "create" })
  assert(written == nil and tostring(trouble):find("through a symlink", 1, true) ~= nil, trouble)
  assert(not assert(Fs.status(tmp .. "/work/second")).exists)
end

local function test_extract_walks_a_zip_and_a_tar_to_the_same_tree(tmp: string)
  local t = tmp .. "/same.tar"
  local z = tmp .. "/same.zip"
  local tw = Tar.writer((assert(Stream.create(t))))
  local zw = Zip.writer((assert(Stream.create(z))))
  for i = 1, 300 do
    local p = "d" .. tostring(i % 7) .. "/./f" .. tostring(i)
    assert(tw:add_file(p, "body " .. tostring(i)))
    assert(zw:add_file(p, "body " .. tostring(i)))
  end
  assert(tw:close())
  assert(zw:close())
  local from_tar = assert(Archive.extract(t, tmp .. "/t"))
  local from_zip = assert(Archive.extract(z, tmp .. "/z"))
  assert(#from_tar == 300 and #from_zip == 300)
  for i = 1, 300 do
    local want = "d" .. tostring(i % 7) .. "/f" .. tostring(i)
    assert(from_tar[i] == want and from_zip[i] == want, from_tar[i])
    assert(assert(Fs.read(tmp .. "/t/" .. want)) == "body " .. tostring(i))
    assert(assert(Fs.read(tmp .. "/z/" .. want)) == "body " .. tostring(i))
  end
end

local function test_extract_of_a_reader_unpacks_a_stream_as_extract_unpacks_the_file(tmp: string)
  local path = tmp .. "/a.tar"
  make_tar(path)
  local want = assert(Archive.extract(path, tmp .. "/file", { links = "create" }))
  local reader = assert(Archive.open(Stream.from_string((assert(Fs.read(path))))))
  local got = assert(Archive.extract(reader, tmp .. "/stream", { links = "create" }))
  assert(table.concat(got, ",") == table.concat(want, ","), table.concat(got, ","))
  assert(assert(Fs.read(tmp .. "/stream/adir/short.txt")) == "hello there")
  assert(link_of(tmp .. "/stream/adir/link") == "short.txt")
  assert(assert(Fs.read(tmp .. "/stream/bin/tool")) == "#!/bin/sh\necho hi\n")
end

local function test_extract_of_a_reader_closes_the_reader_when_it_refuses(tmp: string)
  local sink = Stream.collect()
  local tw = Tar.writer(sink)
  assert(tw:add_file("ok", "1"))
  assert(tw:add_file("../out", "2"))
  assert(tw:close())
  local inner = assert(Archive.open(Stream.from_string(sink:result())))
  local closes: integer = 0
  local counting: Archive.Reader = { -- checked: literal_shape
    next = function(_self: Archive.Reader): (Archive.Entry | false) | (nil, Failure)
      return inner:next()
    end,
    close = function(_self: Archive.Reader): (true) | (nil, Failure)
      closes = closes + 1
      return inner:close()
    end,
  }
  local written, why = Archive.extract(counting, tmp .. "/dest")
  assert(written == nil and tostring(why):find("unsafe entry path", 1, true) ~= nil, why)
  assert(closes == 1, "closed " .. tostring(closes) .. " times")
  Test.raises(function()
    local _, _ = Archive.extract(counting, tmp .. "/dest", { max_entries = -1 })
  end)
end

local function test_extract_resolve_in_lets_a_link_target_pass_through_the_real_destination(tmp: string)
  local sink = Stream.collect()
  local tw = Tar.writer(sink)
  assert(tw:add_symlink("via", "held/inner"))
  assert(tw:close())
  local bytes = sink:result()
  -- Staged apart, `held` is nowhere: refused, unless the real
  -- destination it will be moved into holds it.
  local function unpack(stage: string, opts: Archive.ExtractOptions): {string}?, string
    local written, why = Archive.extract((assert(Archive.open(Stream.from_string(bytes)))), stage,
      opts)
    if written == nil then return nil, tostring(why) end
    return written, ""
  end
  local written, why = unpack(tmp .. "/s1", { links = "create" })
  assert(written == nil and why:find("missing directory", 1, true) ~= nil, why)
  assert(Fs.mkdirs(tmp .. "/real/held"))
  assert(unpack(tmp .. "/s2", { links = "create", resolve_in = tmp .. "/real" }))
  assert(link_of(tmp .. "/s2/via") == "held/inner")
  -- A link the real destination holds in that place is no directory.
  assert(Fs.symlink(".", tmp .. "/real2held"))
  assert(Fs.mkdirs(tmp .. "/real2"))
  assert(Fs.symlink(".", tmp .. "/real2/held"))
  written, why = unpack(tmp .. "/s3", { links = "create", resolve_in = tmp .. "/real2" })
  assert(written == nil and why:find("missing directory", 1, true) ~= nil, why)
end

--- Unpacked apart with `resolve_in`, an entry is refused as an extraction into that directory refuses it, in the
--- same words but for the directory's name.
local function test_extract_resolve_in_refuses_as_an_extraction_into_it_would(tmp: string)
  local record Case
    held: function(dir: string)
    entries: function(tw: Tar.Writer)
    says: string
  end
  local cases: {Case} = {
    { -- A directory then a file of one name, over a file held there.
      held = function(dir: string) assert(Fs.write(dir .. "/a", "old")) end,
      entries = function(tw: Tar.Writer)
        assert(tw:add_dir("a"))
        assert(tw:add_file("a", "new"))
      end,
      says = "archive: DEST/a is not a directory",
    },
    { -- A file under a link held there.
      held = function(dir: string) assert(Fs.symlink(".", dir .. "/a")) end,
      entries = function(tw: Tar.Writer) assert(tw:add_file("a/b/c", "x")) end,
      says = "archive: refusing to write through a symlink: a/b/c",
    },
    { -- A file where a directory is held.
      held = function(dir: string) assert(Fs.mkdirs(dir .. "/a")) end,
      entries = function(tw: Tar.Writer) assert(tw:add_file("a", "x")) end,
      says = "DEST/a: Is a directory",
    },
    { -- A file under a FIFO held where its directory goes.
      held = function(dir: string) assert(sys.mkfifo(dir .. "/a", 384)) end,
      entries = function(tw: Tar.Writer) assert(tw:add_file("a/b", "x")) end,
      says = "archive: DEST/a is not a directory",
    },
    { -- A file where a FIFO is held.
      held = function(dir: string) assert(sys.mkfifo(dir .. "/a", 384)) end,
      entries = function(tw: Tar.Writer) assert(tw:add_file("a", "x")) end,
      says = "DEST/a: a FIFO, which writing a file here would replace with a regular file",
    },
    { -- A link where a directory is held.
      held = function(dir: string) assert(Fs.mkdirs(dir .. "/a")) end,
      entries = function(tw: Tar.Writer) assert(tw:add_symlink("a", "b")) end,
      says = "archive: DEST/a is a directory",
    },
  }
  for slot, case in ipairs(cases) do
    local sink = Stream.collect()
    local tw = Tar.writer(sink)
    case.entries(tw)
    assert(tw:close())
    local bytes = sink:result()
    local function unpack(into: string, opts: Archive.ExtractOptions, dest: string): string
      local written, why = Archive.extract((assert(Archive.open(Stream.from_string(bytes)))), into, opts)
      assert(written == nil, "case " .. tostring(slot) .. " was not refused")
      return (tostring(why):gsub(dest:gsub("%p", "%%%0"), "DEST"))
    end
    local real = ("%s/real%d"):format(tmp, slot)
    assert(Fs.mkdirs(real))
    case.held(real)
    local stage = ("%s/stage%d"):format(tmp, slot)
    assert(Fs.mkdirs(stage))
    local staged = unpack(stage, { links = "create", resolve_in = real }, real)
    local direct = unpack(real, { links = "create" }, real)
    assert(staged == direct and direct == case.says, ("case %d: staged %q, direct %q"):format(slot, staged, direct))
  end
end

--- A bad option is blamed on the caller's line, through either entry.
local function test_extract_argument_errors_name_the_callers_line(tmp: string)
  local _, first = pcall(function(): boolean
    local _, _ = Archive.extract(tmp .. "/none", tmp .. "/o1", { max_entries = -1 })
    return true
  end)
  local _, second = pcall(function(): boolean
    local _, _ = Archive.extract({} as Archive.Reader, tmp .. "/o2", { strip_components = -1 }) -- checked: cast_refused, literal_needs_type
    return true
  end)
  for _, why in ipairs({ tostring(first), tostring(second) }) do
    assert(why:find("archive_test:%d+: archive: "), why)
  end
end

--- One tree, written through the writer a tar and a zip share.
local function pack(w: Stream.ArchiveWriter)
  assert(w:add_dir("d", { mtime = 1700000000 }))
  assert(w:add_file("d/a.txt", "alpha", { mode = 0x1ed, mtime = 1700000000 }))
  assert(w:add_file("d/b.txt", Stream.from_string("bravo"), { size = 5, mtime = 1700000000 }))
  assert(w:add_symlink("d/l", "a.txt", { mtime = 1700000000 }))
  assert(w:close())
end

local function test_one_writer_interface_packs_a_tar_and_a_zip_alike(tmp: string)
  local tar_bytes, zip_bytes = Stream.collect(), Stream.collect()
  pack(Tar.writer(tar_bytes))
  pack(Zip.writer(zip_bytes))
  assert(Fs.write(tmp .. "/t.tar", tar_bytes:result()))
  assert(Fs.write(tmp .. "/z.zip", zip_bytes:result()))
  local from_tar = assert(Archive.list(tmp .. "/t.tar"))
  local from_zip = assert(Archive.list(tmp .. "/z.zip"))
  assert(#from_tar == 4 and #from_zip == 4)
  for i, t in ipairs(from_tar) do
    -- `#from_zip == #from_tar` is asserted above.
    local z = Array.at(from_zip, i)
    -- A zip symlink's body is its target, so only a file's size is alike.
    assert(t.path == z.path and t.kind == z.kind and t.mtime == z.mtime and
        t.linkpath == z.linkpath and (t.kind ~= "file" or t.size == z.size),
      t.path .. " differs from " .. z.path)
    -- A zip records the permission bits of what a Unix tool made it from.
    assert(t.mode == z.mode, t.path)
  end
  local last = from_zip[4]
  assert(last ~= nil and last.kind == "symlink" and last.linkpath == "a.txt")
end

--- Readers a format makes are the reader `Archive` takes, with no
--- wrapper between: a tar's and a zip's list and extract alike.
local function test_a_tar_reader_and_a_zip_reader_are_archive_readers(tmp: string)
  local tar_bytes, zip_bytes = Stream.collect(), Stream.collect()
  pack(Tar.writer(tar_bytes))
  pack(Zip.writer(zip_bytes))
  local tar_reader: Archive.Reader = Tar.reader(Stream.from_string(tar_bytes:result()))
  local zip_reader: Archive.Reader = assert(Zip.open_string(zip_bytes:result()))
  local listed_tar = assert(Archive.list(tar_reader))
  local listed_zip = assert(Archive.list(zip_reader))
  assert(#listed_tar == 4 and #listed_zip == 4)
  local dest = tmp .. "/out"
  local written = assert(Archive.extract(Tar.reader(Stream.from_string(tar_bytes:result())),
    dest .. "-tar", { links = "create" }))
  assert(#written == 4, table.concat(written, ","))
  written = assert(Archive.extract(assert(Zip.open_string(zip_bytes:result())),
    dest .. "-zip", { links = "create" }))
  assert(#written == 4, table.concat(written, ","))
  for _, kind in ipairs({ "tar", "zip" }) do
    assert(assert(Fs.read(dest .. "-" .. kind .. "/d/b.txt")) == "bravo", kind)
    assert(assert(Fs.readlink(dest .. "-" .. kind .. "/d/l")) == "a.txt", kind)
  end
end

local record CloseCount
  mut count: integer
end

local function test_list_of_a_reader_lists_a_reader_to_its_end_and_closes_it()
  local sink = Stream.collect()
  local tw = Tar.writer(sink)
  assert(tw:add_file("a", "one"))
  assert(tw:add_file("b", "two"))
  assert(tw:close())
  local function counting(inner: Archive.Reader, closes: CloseCount): Archive.Reader
    return { -- checked: literal_shape
      next = function(_self: Archive.Reader): (Archive.Entry | false) | (nil, Failure)
        return inner:next()
      end,
      close = function(_self: Archive.Reader): (true) | (nil, Failure)
        closes.count = closes.count + 1
        return inner:close()
      end,
    }
  end
  local closes: CloseCount = { count = 0 }
  local entries = assert(Archive.list(counting(
    assert(Archive.open(Stream.from_string(sink:result()))), closes)))
  assert(#entries == 2 and entries[1].path == "a" and entries[2].path == "b")
  assert(closes.count == 1, "closed " .. tostring(closes.count) .. " times")
  local body, why = entries[1]:open()
  assert(body == nil and tostring(why):find("cannot be opened", 1, true) ~= nil, tostring(why))
  -- A failure partway closes it too, and is the result.
  closes = { count = 0 }
  local cut = sink:result():sub(1, 700)
  local listed, trouble = Archive.list(counting(
    assert(Archive.open(Stream.from_string(cut))), closes))
  assert(listed == nil and trouble.message ~= "", tostring(trouble))
  assert(closes.count == 1, "closed " .. tostring(closes.count) .. " times")
end

--- The format a name asks for, as the archive's first bytes say it:
--- what [`Archive.create`] wrote under each name.
local function sniffed(path: string): string
  local head = assert(Fs.read(path)):sub(1, 262)
  if head:sub(1, 2) == "PK" then return "zip" end
  if head:sub(1, 2) == "\31\139" then return "gzip" end
  if head:sub(1, 4) == "\40\181\47\253" then return "zstd" end
  if head:sub(1, 6) == "\253" .. "7zXZ\0" then return "xz" end
  if head:sub(1, 3) == "BZh" then return "bzip2" end
  if head:sub(258, 262) == "ustar" then return "tar" end
  return "unknown"
end

local function test_create_writes_the_format_its_name_asks_for_and_open_reads_it_back(tmp: string)
  local named: {string:string} = {
    ["a.tar"] = "tar", ["a.tar.gz"] = "gzip", ["A.TGZ"] = "gzip", ["a.zip"] = "zip", ["A.Zip"] = "zip",
    ["a.tar.zst"] = "zstd", ["A.TZST"] = "zstd", ["a.tar.xz"] = "xz", ["A.TXZ"] = "xz",
    ["a.tar.bz2"] = "bzip2", ["A.TBZ2"] = "bzip2", ["a.tbz"] = "bzip2",
  }
  local formats: {string:string} = { gzip = "tar.gz", zstd = "tar.zst", xz = "tar.xz", bzip2 = "tar.bz2" }
  for name, format in pairs(named) do
    local path = tmp .. "/" .. name
    assert(assert(Archive.format_of(path)) == (formats[format] or format), name)
    pack((assert(Archive.create(path))))
    assert(sniffed(path) == format, name .. ": " .. sniffed(path))
    local r = assert(Archive.open(path))
    local seen: mut {string} = {}
    while true do
      local e, why = r:next()
      assert(e ~= nil, name .. ": " .. tostring(why))
      if e == false then break end
      seen[#seen + 1] = e.path .. ":" .. e.kind
      if e.path == "d/b.txt" then
        assert(assert(Stream.read_all((assert(e:open())))) == "bravo", name)
      end
    end
    assert(r:close())
    assert(table.concat(seen, " ") == "d/:dir d/a.txt:file d/b.txt:file d/l:symlink",
      name .. ": " .. table.concat(seen, " "))
  end
end

local function test_create_writes_nothing_at_the_path_until_close(tmp: string)
  for _, name in ipairs({ "a.tar", "a.tar.gz", "a.tar.xz", "a.tar.bz2", "a.tar.zst", "a.zip" }) do
    local path = tmp .. "/" .. name
    local w = assert(Archive.create(path))
    assert(w:add_file("x", "y"))
    assert(not assert(Fs.status(path)).exists, name .. ": there before close")
    assert(w:close())
    assert(assert(Fs.status(path)).exists, name)
  end
end

local function test_create_a_bzip2_tar_with_an_empty_file(tmp: string)
  for _, name in ipairs({ "e.tar.bz2", "e.tbz" }) do
    local path = tmp .. "/" .. name
    local w = assert(Archive.create(path))
    assert(w:add_file("empty", ""))
    assert(w:add_file("full", "contents"))
    assert(w:close())
    local entries = assert(Archive.list(path))
    local names: mut {string} = {}
    for _, e in ipairs(entries) do
      names[#names + 1] = e.path
    end
    table.sort(names)
    assert(table.concat(names, ",") == "empty,full", table.concat(names, ","))
    local dest = tmp .. "/out-" .. name
    assert(Archive.extract(path, dest))
    assert(assert(Fs.read(dest .. "/empty")) == "")
    assert(assert(Fs.read(dest .. "/full")) == "contents")
  end
end

local function test_create_aborted_leaves_nothing_behind(tmp: string)
  local dir = tmp .. "/out"
  assert(Fs.mkdirs(dir))
  for _, name in ipairs({ "a.tar", "a.tar.gz", "a.tar.xz", "a.tar.bz2", "a.tar.zst", "a.zip" }) do
    local w = assert(Archive.create(dir .. "/" .. name))
    assert(w:add_file("x", "y"))
    assert(w:abort())
  end
  local left = assert(Fs.list(dir))
  assert(#left == 0, table.concat(left, ","))
end

local function test_create_deterministic_writes_the_same_bytes_whatever_the_times(tmp: string)
  for _, name in ipairs({ "a.tar", "a.tar.gz", "a.tar.xz", "a.tar.bz2", "a.tar.zst", "a.zip" }) do
    for i, mtime in ipairs({ 1700000000, 1234567890 }) do
      local w = assert(Archive.create(tmp .. "/" .. tostring(i) .. name, { deterministic = true }))
      assert(w:add_file("x", "y", { mtime = mtime }))
      assert(w:close())
    end
    assert(assert(Fs.read(tmp .. "/1" .. name)) == assert(Fs.read(tmp .. "/2" .. name)), name)
  end
end

local function test_create_refuses_a_name_it_cannot_write_and_creates_nothing(tmp: string)
  local dir = tmp .. "/out"
  assert(Fs.mkdirs(dir))
  local cases: {string:string} = {
    ["a.data"] = "end it in .tar.gz, .tgz, .tar.xz, .txz, .tar.bz2, .tbz2, .tbz, .tar.zst, .tzst, .tar or .zip",
    ["a"] = "end it in .tar.gz, .tgz, .tar.xz, .txz, .tar.bz2, .tbz2, .tbz, .tar.zst, .tzst, .tar or .zip",
  }
  for name, says in pairs(cases) do
    local format, format_why = Archive.format_of(name)
    assert(format == nil and tostring(format_why):find(says, 1, true) ~= nil, format_why)
    local w, why = Archive.create(dir .. "/" .. name)
    assert(w == nil, name)
    assert(tostring(why):find("^archive: ") and tostring(why):find(name, 1, true) and tostring(why):find(says, 1, true), why)
  end
  local left = assert(Fs.list(dir))
  assert(#left == 0, table.concat(left, ","))
end

local said = FailureFixture.said

local is_failure = FailureFixture.is_failure

local function test_a_missing_archive_keeps_its_errno_and_path(tmp: string)
  local missing = tmp .. "/missing.tar"
  local r, open_why = Archive.open(missing)
  assert(r == nil and is_failure(open_why, "system", sys.ENOENT, missing), said(open_why))
  local entries, list_why = Archive.list(missing)
  assert(entries == nil and is_failure(list_why, "system", sys.ENOENT, missing), said(list_why))
  local written, extract_why = Archive.extract(missing, tmp .. "/out")
  assert(written == nil and is_failure(extract_why, "system", sys.ENOENT, missing), said(extract_why))
  local target = tmp .. "/no/such/dir/a.tar"
  local w, create_why = Archive.create(target)
  assert(w == nil and is_failure(create_why, "system", sys.ENOENT, target), said(create_why))
end

local failing_after = FailingReaderFixture.after

local function test_a_stream_that_times_out_keeps_the_kind(tmp: string)
  local timeout = Failure.timeout()
  local none, open_why = Archive.open(failing_after("", timeout))
  assert(none == nil and open_why == timeout, said(open_why))

  local c = Stream.collect()
  local w = Tar.writer(c)
  assert(w:add_file("f", string.rep("x", 4096)))
  assert(w:close())
  local r = assert(Archive.open(failing_after(c:result():sub(1, 1024), timeout)))
  local written, why = Archive.extract(r, tmp .. "/out")
  assert(written == nil and why == timeout, said(why))
end

--- The header block of a tar entry named `name`, of type `typeflag`, with a body of `size` bytes.
local function tar_header(name: string, typeflag: string, size: integer): string
  local before = name .. ("\0"):rep(100 - #name) .. ("0000644\0"):rep(3) .. ("%011o\0"):format(size) .. ("0"):rep(11) .. "\0"
  local after = typeflag .. ("\0"):rep(100) .. "ustar\00000" .. ("\0"):rep(247)
  local sum = 8 * 32
  for _, half in ipairs({ before, after }) do
    for i = 1, #half do
      sum = sum + half:byte(i)!
    end
  end
  return before .. ("%06o\0 "):format(sum) .. after
end

--- `first`, then `text` over and over for `mib` MiB, compressed.
local function packed(first: string, text: string, mib: integer): string
  local out: mut {string} = {}
  local codec = assert(Compress.encoder("zstd"))
  local some = text:rep(math.max(1, (1 << 20) // #text))
  local opening = assert(codec:update(first))
  out[#out + 1] = opening
  for _ = 1, (mib << 20) // #some do
    local piece = assert(codec:update(some))
    out[#out + 1] = piece
  end
  local last = assert(codec:finish())
  out[#out + 1] = last
  return table.concat(out)
end

--- The headers of a compressed tar take time and memory that its size does not tell, whether they are of entries or
--- all before one. The bodies are the caller's to limit, and take no part.
local function test_the_headers_of_a_compressed_tar_are_bounded(tmp: string)
  local long = tar_header("n", "L", 1 << 20) .. ("n"):rep(1 << 20) .. tar_header("n", "2", 0)
  for i, bytes in ipairs({ packed("", long, 136), packed("", tar_header("g", "g", 0), 136) }) do
    local path = tmp .. "/headers" .. tostring(i) .. ".tar.zst"
    assert(Fs.write(path, bytes))
    local entries, why = Archive.list(path)
    assert(entries == nil and why.message:find("headers of the tar's entries unpack to more than 128 MiB", 1, true) ~= nil, tostring(why))
    local written, extract_why = Archive.extract(path, tmp .. "/out", { links = "skip" })
    assert(written == nil and extract_why.message == why.message, tostring(extract_why))
  end
  -- 136 MiB of zeros as one body, and what is left of a tar after its end.
  for i, first in ipairs({ tar_header("zeros", "0", 135 << 20), tar_header("empty", "0", 0) }) do
    local path = tmp .. "/zeros" .. tostring(i) .. ".tar.zst"
    assert(Fs.write(path, packed(first, "\0", 136)))
    assert(#assert(Archive.list(path)) == 1)
  end
  -- What fills up the block of a small body is no header.
  local small = tmp .. "/small.tar.zst"
  assert(Fs.write(small, packed("", tar_header("n", "0", 1) .. "x" .. ("\0"):rep(511), 136)))
  assert(#assert(Archive.list(small)) == (136 << 10))
end
