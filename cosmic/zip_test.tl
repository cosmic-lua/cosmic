local Array = require("cosmic.array")
local type Failure = require("cosmic.failure")
local FailureFixture = require("internal.build.failure_fixture")
local Crc32Fixture = require("internal.build.crc32_fixture")
--- Proves the zip reader and writer against each other, and against a
--- fixture made once, ahead of time, by the system `zip` -- a mix of
--- stored and deflated entries and a symlink -- embedded as base64 so
--- this file has no binary bytes of its own and no test spawns an
--- external program.

local Codec = require("cosmic.codec")
local Compress = require("cosmic.compress")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Time = require("cosmic.time")
local Zip = require("cosmic.zip")
local Test = require("cosmic.test")
local Bench = require("cosmic.bench")

Test.policy{ cpu_features = true }

local ZIP_B64 <const> =
  "UEsDBAoAAAAAADItN13z+cmLFAAAABQAAAANABwAc3JjL3Nob3J0LnR4dFVUCQADkGazapBms2p1eAsAAQQAAAAABAAAAABzaG9ydCBmaWxlIGNvbnRlbnRzClBLAwQKAAAAAAAyLTddI9j0uAkAAAAJAAAADgAcAHNyYy9hZGlyL2FsaW5rVVQJAAOQZrNqkGazanV4CwABBAAAAAAEAAAAAHNob3J0LnR4dFBLAwQUAAAACAA4LTdd0RXq2CAAAACZCAAACwAcAHNyYy9iaWcudHh0VVQJAAOcZrNqn2azanV4CwABBAAAAAAEAAAAAEtJTctJLElVyE1VSBlljjJHmaPMUeYoc5Q5yhxIJhcAUEsDBAoAAAAAADgtN13z+cmLFAAAABQAAAAUABwAc3JjL3Nob3J0X3N0b3JlZC50eHRVVAkAA5xms2qfZrNqdXgLAAEEAAAAAAQAAAAAc2hvcnQgZmlsZSBjb250ZW50cwpQSwECHgMKAAAAAAAyLTdd8/nJixQAAAAUAAAADQAYAAAAAAABAAAApIEAAAAAc3JjL3Nob3J0LnR4dFVUBQADkGazanV4CwABBAAAAAAEAAAAAFBLAQIeAwoAAAAAADItN10j2PS4CQAAAAkAAAAOABgAAAAAAAAAAAD/oVsAAABzcmMvYWRpci9hbGlua1VUBQADkGazanV4CwABBAAAAAAEAAAAAFBLAQIeAxQAAAAIADgtN13RFerYIAAAAJkIAAALABgAAAAAAAEAAACkgawAAABzcmMvYmlnLnR4dFVUBQADnGazanV4CwABBAAAAAAEAAAAAFBLAQIeAwoAAAAAADgtN13z+cmLFAAAABQAAAAUABgAAAAAAAAAAACkgREBAABzcmMvc2hvcnRfc3RvcmVkLnR4dFVUBQADnGazanV4CwABBAAAAAAEAAAAAFBLBQYAAAAABAAEAFIBAABzAQAAAAA="

local crc32_reference = Crc32Fixture.reference

--- Every entry of `r`, which has no reason to fail here.
local function entries_of(r: Zip.Reader): {Zip.Entry}
  return (assert(r:entries()))
end

local function by_path(entries: {Zip.Entry}, path: string): Zip.Entry
  for _, e in ipairs(entries) do
    if e.path == path then return e end
  end
  error("no such entry: " .. path, 2)
end

local function test_writer_and_reader_roundtrip_stored_files_and_dirs()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_dir("adir", { mode = 0x1c0 }))
  assert(w:add_file("adir/short.txt", "hello there", { method = "store" }))
  assert(w:close())

  local r = assert(Zip.open_string(c:result()))
  local entries = assert(r:entries())
  assert(#entries == 2, tostring(#entries))
  local dir = by_path(entries, "adir/")
  assert(dir.kind == "dir")
  local file = by_path(entries, "adir/short.txt")
  assert(file.kind == "file" and file.method == "store" and file.method_number == 0 and file.size == 11)
  local body = assert(Stream.read_all((assert(file:open()))))
  assert(body == "hello there")
end

local function test_deterministic_mode_uses_the_1980_epoch()
  local c = Stream.collect()
  local w = Zip.writer(c, { deterministic = true })
  assert(w:add_file("f", "x", { method = "store", mtime = 1700000000 }))
  assert(w:close())
  local r = assert(Zip.open_string(c:result()))
  local entry = by_path(entries_of(r), "f")
  -- 1980-01-01T00:00:00Z
  assert(entry.mtime == 315532800, tostring(entry.mtime))
end

local function test_mode_bits_round_trip_through_external_attributes()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("exe", "x", { method = "store", mode = 0x1ff }))
  assert(w:close())
  local r = assert(Zip.open_string(c:result()))
  local entry = by_path(entries_of(r), "exe")
  assert(entry.mode == 0x1ff, string.format("%o", entry.mode))
end

local function test_a_corrupt_body_fails_its_crc_check()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("f", "hello", { method = "store" }))
  assert(w:close())
  local raw = c:result()
  -- flip a byte inside the stored payload, which sits right after the
  -- local header and its 1-byte name
  local at = raw:find("hello", 1, true)
  assert(at ~= nil, "the stored payload is in the archive")
  local corrupt = raw:sub(1, at - 1) .. "x" .. raw:sub(at + 1)
  local r = assert(Zip.open_string(corrupt))
  local entry = by_path(entries_of(r), "f")
  local reader = assert(entry:open())
  local data, trouble = Stream.read_all(reader)
  assert(data == nil and tostring(trouble):find("crc32", 1, true) ~= nil, trouble)
end

local function test_a_stream_without_an_eocd_is_refused()
  local r, trouble = Zip.open_string("not a zip file at all")
  assert(r == nil and tostring(trouble):find("end of central directory", 1, true) ~= nil, tostring(trouble))
end

local function test_open_reads_a_zip_from_a_path(tmp: string)
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("f", "on disk", { method = "store" }))
  assert(w:close())
  local path = tmp .. "/archive.zip"
  assert(Fs.write(path, c:result()))
  local r = assert(Zip.open(path))
  local entry = by_path(entries_of(r), "f")
  assert(assert(Stream.read_all((assert(entry:open())))) == "on disk")
  assert(r:close())
end

local function test_writer_and_reader_roundtrip_a_deflated_file()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("f", "hello there, deflated", { method = "deflate" }))
  assert(w:close())
  local r = assert(Zip.open_string(c:result()))
  local entry = by_path(entries_of(r), "f")
  assert(entry.method == "deflate" and entry.method_number == 8, tostring(entry.method_number))
  local body = assert(Stream.read_all((assert(entry:open()))))
  assert(body == "hello there, deflated")
end

local function test_a_system_made_deflated_entry_reads_back()
  local raw = assert(Codec.unbase64(ZIP_B64))
  local r = assert(Zip.open_string(raw))
  local entry = by_path(entries_of(r), "src/big.txt")
  assert(entry.method == "deflate")
  local data = assert(Stream.read_all((assert(entry:open()))))
  assert(#data == entry.size)
  assert(data:find("deflate me", 1, true) ~= nil)
end

local function test_a_system_made_zip_fixture_lists_its_stored_entries()
  local raw = assert(Codec.unbase64(ZIP_B64))
  local r = assert(Zip.open_string(raw))
  local entries = assert(r:entries())
  assert(#entries == 4, tostring(#entries))
  local short = by_path(entries, "src/short.txt")
  assert(short.method == "store")
  assert(assert(Stream.read_all((assert(short:open())))) == "short file contents\n")
  local link = by_path(entries, "src/adir/alink")
  assert(link.method == "store")
  assert(assert(Stream.read_all((assert(link:open())))) == "short.txt")
  local stored = by_path(entries, "src/short_stored.txt")
  assert(assert(Stream.read_all((assert(stored:open())))) == "short file contents\n")
end

local function le16(n: integer): string
  return string.char(n & 0xFF, (n >> 8) & 0xFF)
end

local function le32(n: integer): string
  return le16(n & 0xFFFF) .. le16((n >> 16) & 0xFFFF)
end

local function le64(n: integer): string
  return le32(n & 0xFFFFFFFF) .. le32((n >> 32) & 0xFFFFFFFF)
end

local function rd32(s: string, at: integer): integer
  return String.byte_at(s, at) | (String.byte_at(s, at + 1) << 8) | (String.byte_at(s, at + 2) << 16) |
    (String.byte_at(s, at + 3) << 24)
end

local function patch(s: string, at: integer, bytes: string): string
  return s:sub(1, at - 1) .. bytes .. s:sub(at + #bytes)
end

--- Three small stored entries, and the 1-based position of the end of
--- central directory record in them.
local function three_entry_zip(): string, integer
  local c = Stream.collect()
  local w = Zip.writer(c)
  for i = 0, 2 do
    assert(w:add_file("f" .. tostring(i), "data" .. tostring(i), { method = "store" }))
  end
  assert(w:close())
  local raw = c:result()
  local eocd = assert(raw:find("PK\5\6", 1, true))
  return raw, eocd
end

local function test_more_than_65535_entries_round_trip_through_zip64()
  local c = Stream.collect()
  local w = Zip.writer(c, { deterministic = true })
  local n = 70000
  for i = 1, n do
    assert(w:add_file("f" .. tostring(i), "", { method = "store" }))
  end
  assert(w:close())
  local r = assert(Zip.open_string(c:result()))
  local entries = assert(r:entries())
  assert(#entries == n, tostring(#entries))
  assert(Array.at(entries, n).path == "f" .. tostring(n))
end

local function test_local_header_offsets_past_4_gib_go_in_zip64_extra_fields(tmp: string)
  local sys = require("cosmic.sys")
  local base = 5 << 30
  local c = Stream.collect()
  local w = Zip.writer(c, { offset = base })
  assert(w:add_file("a", "first body", { method = "store", mtime = 1700000001 }))
  assert(w:add_file("b", string.rep("deflate me ", 50)))
  assert(w:close())
  local raw = c:result()
  -- every central header points past 4 GiB, so each says 0xFFFFFFFF
  -- and carries the real offset in a zip64 extra field
  local cd = assert(raw:find("PK\1\2", 1, true))
  assert(rd32(raw, cd + 42) == 0xFFFFFFFF)
  assert(raw:find("\1\0\8\0" .. le64(base), cd, true) ~= nil)
  assert(raw:find("PK\6\6", 1, true) ~= nil, "no zip64 end record")
  -- and a file holding the zip past 5 GiB of (sparse) leading bytes
  -- reads back through them
  local path = tmp .. "/far.zip"
  local out = assert(Fs.open_write(path))
  assert(sys.lseek(out.fd, base, sys.SEEK_SET) == base)
  assert(out:write(raw))
  assert(out:close())
  local r = assert(Zip.open(path))
  local entries = assert(r:entries())
  assert(#entries == 2)
  assert(by_path(entries, "a").mtime == 1700000001, "the time stands beside the offset")
  assert(assert(Stream.read_all((assert(by_path(entries, "a"):open())))) == "first body")
  assert(assert(Stream.read_all((assert(by_path(entries, "b"):open())))) == string.rep("deflate me ", 50))
  assert(r:close())
end

local function test_a_zstd_entry_at_a_zip64_offset_asks_for_version_6_3_in_both_headers()
  local c = Stream.collect()
  local w = Zip.writer(c, { offset = 5 << 30 })
  assert(w:add_file("z", "zstd past 4 GiB", { method = "zstd" }))
  assert(w:close())
  local raw = c:result()
  -- The central header has zip64 extra data (its offset is past 4 GiB)
  -- and a zstd method, so its version needed is max(63, 45), not 45.
  local lfh = assert(raw:find("PK\3\4", 1, true))
  local cd = assert(raw:find("PK\1\2", 1, true))
  assert(rd32(raw, cd + 42) == 0xFFFFFFFF)
  assert(string.unpack("<I2", raw, cd + 6) == 63, "central version needed")
  assert(string.unpack("<I2", raw, lfh + 4) == 63, "local version needed")
end

local function test_a_central_directory_outside_the_file_is_refused()
  local raw, eocd = three_entry_zip()
  local moved = patch(raw, eocd + 16, le32(100000000))
  local r, trouble = Zip.open_string(moved)
  assert(r == nil and tostring(trouble):find("outside", 1, true) ~= nil, tostring(trouble))
end

local function test_a_shortened_central_directory_is_refused()
  local raw, eocd = three_entry_zip()
  local size = rd32(raw, eocd + 12)
  -- Too short for three entries of no name, and long enough for that but not for the names they have.
  local function cut(bytes: integer): string
    local patched = patch(raw, eocd + 12, le32(size - bytes))
    return patched:sub(1, eocd - 1 - bytes) .. patched:sub(eocd)
  end
  local short, short_why = Zip.open_string(cut(10))
  assert(short == nil and tostring(short_why):find("cannot fit", 1, true) ~= nil, tostring(short_why))
  local r, trouble = Zip.open_string(cut(1))
  assert(r == nil and tostring(trouble):find("zip: malformed central directory", 1, true) ~= nil, tostring(trouble))
end

local function test_an_entry_count_disagreeing_with_the_central_directory_is_refused()
  local raw, eocd = three_entry_zip()
  local r, trouble = Zip.open_string(patch(raw, eocd + 8, le16(2) .. le16(2)))
  assert(r == nil and tostring(trouble):find("holds 3 entries", 1, true) ~= nil, tostring(trouble))
end

local function test_a_huge_zip64_central_directory_is_refused()
  local raw, eocd = three_entry_zip()
  local cd_offset = rd32(raw, eocd + 16)
  local body = raw:sub(1, eocd - 1)
  local z64 = #body
  -- A size and an offset each, the last pair of a sum no integer holds.
  local cases: {{integer}} = { { 1 << 40, cd_offset }, { 138, math.maxinteger }, { math.maxinteger, math.maxinteger } }
  for _, case in ipairs(cases) do
    local forged = body ..
      "PK\6\6" .. le64(44) .. le16(45) .. le16(45) .. le32(0) .. le32(0) ..
      le64(3) .. le64(3) .. le64(assert(case[1])) .. le64(assert(case[2])) ..
      "PK\6\7" .. le32(0) .. le64(z64) .. le32(1) ..
      "PK\5\6" .. le16(0) .. le16(0) .. le16(0xFFFF) .. le16(0xFFFF) ..
      le32(0xFFFFFFFF) .. le32(0xFFFFFFFF) .. le16(0)
    local r, trouble = Zip.open_string(forged)
    assert(r == nil and tostring(trouble):find("outside", 1, true) ~= nil, tostring(trouble))
  end
end

--- A zip64 locator that points past the file, or so near its end that
--- the 56-byte record would run into the locator, is refused.
local function test_a_zip64_record_outside_the_file_is_refused()
  local raw, eocd = three_entry_zip()
  local body = raw:sub(1, eocd - 1)
  local function forged(at: integer): string
    return body ..
      "PK\6\7" .. le32(0) .. le64(at) .. le32(1) ..
      "PK\5\6" .. le16(0) .. le16(0) .. le16(0xFFFF) .. le16(0xFFFF) ..
      le32(0xFFFFFFFF) .. le32(0xFFFFFFFF) .. le16(0)
  end
  -- The last offset a 56-byte record fits before the locator is #body - 56.
  for _, at in ipairs({ 1 << 40, #body - 10, #body - 55, -1 }) do
    local r, trouble = Zip.open_string(forged(at))
    assert(r == nil and tostring(trouble):find("zip64 end of central directory lies outside the file", 1, true) ~= nil,
      tostring(at) .. ": " .. tostring(trouble))
  end
  -- There, bytes that are no zip64 record are refused as such.
  local r, trouble = Zip.open_string(forged(#body - 56))
  assert(r == nil and tostring(trouble):find("bad zip64 end of central directory record", 1, true) ~= nil, tostring(trouble))
end

local function test_a_zip64_size_past_2_63_is_refused_at_open()
  -- One empty stored entry whose central header puts the sentinel in
  -- one of its three 32-bit fields, and whose zip64 field holds 2^63
  -- for it: no value a Lua integer can hold, so it would read back
  -- negative -- a size listed below zero, or an offset that pread
  -- counts from the end of the archive.
  local lfh = "PK\3\4" .. le16(20) .. le16(0) .. le16(0) .. le16(0) .. le16(0) .. le32(0) ..
    le32(0) .. le32(0) .. le16(1) .. le16(0) .. "a"
  local extra = le16(1) .. le16(8) .. le64(1 << 63)
  for _, which in ipairs({ "usize", "csize", "offset" }) do
    local csize = if which == "csize" then 0xFFFFFFFF else 0 end
    local usize = if which == "usize" then 0xFFFFFFFF else 0 end
    local offset = if which == "offset" then 0xFFFFFFFF else 0 end
    local cdfh = "PK\1\2" .. le16(20) .. le16(20) .. le16(0) .. le16(0) .. le16(0) .. le16(0) ..
      le32(0) .. le32(csize) .. le32(usize) .. le16(1) .. le16(#extra) .. le16(0) .. le16(0) ..
      le16(0) .. le32(0) .. le32(offset) .. "a" .. extra
    local eocd = "PK\5\6" .. le16(0) .. le16(0) .. le16(1) .. le16(1) .. le32(#cdfh) ..
      le32(#lfh) .. le16(0)
    local r, trouble = Zip.open_string(lfh .. cdfh .. eocd)
    assert(r == nil and tostring(trouble):find("zip64", 1, true) ~= nil, which .. ": " .. tostring(trouble))
  end
end

local function test_an_entry_past_the_end_of_the_archive_is_refused_at_open(tmp: string)
  -- One empty stored entry whose central header puts its local header,
  -- or its compressed body, into the central directory or past the
  -- archive's end: in the header's own 32-bit fields, or in a zip64
  -- field (an offset just short of 2^63, which pread refuses as a bare
  -- "Invalid argument").
  local lfh = "PK\3\4" .. le16(20) .. le16(0) .. le16(0) .. le16(0) .. le16(0) .. le32(0) ..
    le32(0) .. le32(0) .. le16(1) .. le16(0) .. "a"
  local record Case
    which: string
    csize: integer
    offset: integer
    wide: integer
  end
  local cases: {Case} = {
    { which = "offset into the central directory", csize = 0, offset = #lfh, wide = -1 },
    { which = "32-bit offset", csize = 0, offset = 0xFFFFFFFE, wide = -1 },
    { which = "32-bit csize", csize = 1000, offset = 0, wide = -1 },
    { which = "zip64 offset", csize = 0, offset = 0xFFFFFFFF, wide = math.maxinteger - 10 },
    { which = "zip64 csize", csize = 0xFFFFFFFF, offset = 0, wide = 1 << 40 },
  }
  for i, case in ipairs(cases) do
    local which, csize, offset, wide = case.which, case.csize, case.offset, case.wide
    local extra = if wide >= 0 then le16(1) .. le16(8) .. le64(wide) else "" end
    local cdfh = "PK\1\2" .. le16(20) .. le16(20) .. le16(0) .. le16(0) .. le16(0) .. le16(0) ..
      le32(0) .. le32(csize) .. le32(0) .. le16(1) .. le16(#extra) .. le16(0) .. le16(0) ..
      le16(0) .. le32(0) .. le32(offset) .. "a" .. extra
    local eocd = "PK\5\6" .. le16(0) .. le16(0) .. le16(1) .. le16(1) .. le32(#cdfh) ..
      le32(#lfh) .. le16(0)
    local raw = lfh .. cdfh .. eocd
    local r, trouble = Zip.open_string(raw)
    assert(r == nil and tostring(trouble):find("runs past", 1, true) ~= nil,
      which .. ": " .. tostring(trouble))
    local path = tmp .. "/past" .. tostring(i) .. ".zip"
    assert(Fs.write(path, raw))
    local pr, ptrouble = Zip.open(path)
    assert(pr == nil and tostring(ptrouble):find("runs past", 1, true) ~= nil,
      which .. " (path): " .. tostring(ptrouble))
  end
end

--- Which end record a reader takes must leave no choice: a comment that holds one, or that the file cuts short, is refused.
local function test_an_archive_with_two_ends_or_a_cut_one_is_refused()
  local raw = three_entry_zip()
  local bare = raw:sub(1, #raw - 2)
  local fake = "PK\5\6" .. ("\0"):rep(18)
  local r, why = Zip.open_string(bare .. le16(#fake) .. fake)
  assert(r == nil and tostring(why) == "zip: the archive's comment holds another end of central directory record", tostring(why))
  r, why = Zip.open_string(bare .. le16(5) .. "four")
  assert(r == nil and tostring(why) == "zip: the end of central directory record's comment is cut short", tostring(why))
  for _, rest in ipairs({ le16(4) .. "four", le16(4) .. "four and more", le16(0) .. "more" }) do
    assert(#assert(assert(Zip.open_string(bare .. rest)):entries()) == 3)
  end
end

--- Bit 0 of an entry's flags says that its body is encrypted.
local function test_an_encrypted_entry_is_listed_and_not_opened()
  local raw = three_entry_zip()
  local at = assert(raw:find("PK\1\2", 1, true))
  local entry = assert(assert(Zip.open_string(patch(raw, at + 8, le16(1)))):entries())[1]!
  assert(entry.encrypted)
  local body, why = entry:open()
  assert(body == nil and tostring(why) == "zip: the entry is encrypted", tostring(why))
end

local function test_a_symlink_that_cannot_be_read_is_other_and_hides_no_entry()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_symlink("link", "target"))
  assert(w:add_file("file", "x"))
  assert(w:close())
  local raw = c:result()
  local at = assert(raw:find("PK\1\2", 1, true))
  -- Encrypted, and then of method 14, LZMA.
  for _, changed in ipairs({ patch(raw, at + 8, le16(1)), patch(raw, at + 10, le16(14)) }) do
    local entries = assert(assert(Zip.open_string(changed)):entries())
    assert(entries[1]!.kind == "other" and entries[1]!.linkpath == "" and entries[2]!.kind == "file")
  end
end

local function test_bytes_between_the_directory_and_its_end_record_are_refused()
  local raw = three_entry_zip()
  local at = assert(raw:find("PK\5\6", 1, true))
  local reader, why = Zip.open_string(raw:sub(1, at - 1) .. "x" .. raw:sub(at))
  assert(reader == nil and tostring(why):find("does not end at its end record", 1, true) ~= nil, tostring(why))
end

--- The last end record's offset leads to the first archive's directory, and its size to the second's: Go's reader lists
--- `a.txt`, and Python's and Java's list `b.txt`.
local function test_an_archive_that_readers_list_differently_is_refused()
  local function one(path: string): string
    local c = Stream.collect()
    local w = Zip.writer(c)
    assert(w:add_file(path, "body", { method = "store" }))
    assert(w:close())
    return c:result()
  end
  local first, second = one("a.txt"), one("b.txt")
  local reader, why = Zip.open_string(first:sub(1, #first - 22) .. second)
  assert(reader == nil and tostring(why):find("`zip -A` may correct its offsets", 1, true) ~= nil, tostring(why))
end

local function test_a_nul_byte_in_an_entry_name_is_refused()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("aXb", "x", { method = "store" }))
  assert(w:close())
  local raw = c:result():gsub("aXb", "a\0b")
  local r, trouble = Zip.open_string(raw)
  assert(r == nil and tostring(trouble):find("NUL", 1, true) ~= nil, tostring(trouble))
  local ok, wtrouble = Zip.writer(Stream.collect()):add_file("a\0b", "x")
  assert(not ok and tostring(wtrouble):find("NUL", 1, true) ~= nil, tostring(wtrouble))
end

-- Found by zip_fuzz_test.tl: a trailing `/` marks a directory, so a
-- file written under one read back as a directory.
local function test_a_file_path_ending_in_a_slash_is_refused()
  local w = Zip.writer(Stream.collect())
  local ok, trouble = w:add_file("a/", "x")
  assert(not ok and tostring(trouble):find("ends in /", 1, true) ~= nil, tostring(trouble))
  assert(w:add_file("a", "x"))
  assert(w:close())
end

local function test_an_entry_body_larger_than_its_recorded_size_fails_at_once()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("f", "hello world", { method = "store" }))
  assert(w:close())
  local raw = c:result()
  local cd = assert(raw:find("PK\1\2", 1, true))
  local lying = patch(raw, cd + 24, le32(5))
  local r = assert(Zip.open_string(lying))
  local body = assert(by_path(entries_of(r), "f"):open())
  local data, trouble = Stream.read_all(body)
  assert(data == nil and tostring(trouble):find("larger than its recorded size", 1, true) ~= nil, trouble)
end

local function test_entries_of_a_closed_reader_cannot_be_opened(tmp: string)
  local path = tmp .. "/a.zip"
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("f", "body", { method = "store" }))
  assert(w:close())
  assert(Fs.write(path, c:result()))
  local r = assert(Zip.open(path))
  local entries = assert(r:entries())
  assert(r:close())
  local body, trouble = Array.at(entries, 1):open()
  assert(body == nil and tostring(trouble):find("closed", 1, true) ~= nil, tostring(trouble))
end

local function test_a_unix_symlink_entry_is_reported_as_a_symlink()
  local r = assert(Zip.open_string((assert(Codec.unbase64(ZIP_B64)))))
  local link = by_path(entries_of(r), "src/adir/alink")
  assert(link.kind == "symlink" and link.linkpath == "short.txt", link.kind)
  assert(by_path(entries_of(r), "src/short.txt").linkpath == "")
end

local function test_mtimes_past_2107_clamp_to_the_last_dos_time()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("y2200", "x", { mtime = 7258118400 }))
  assert(w:close())
  local r = assert(Zip.open_string(c:result()))
  local mtime = by_path(entries_of(r), "y2200").mtime
  assert(mtime == 4354819198, tostring(mtime)) -- 2107-12-31 23:59:58
end

local function test_a_failed_write_aborts_the_zip_and_a_closed_writer_refuses_more(tmp: string)
  local w = Zip.writer(Stream.collect())
  assert(w:close())
  assert(w:close())
  local ok, trouble = w:add_file("late", "x")
  assert(not ok and tostring(trouble):find("closed", 1, true) ~= nil, tostring(trouble))
  local path = tmp .. "/out.zip"
  local zw = Zip.writer((assert(Stream.create(path))))
  assert(zw:add_file("f", "x"))
  assert(zw:abort())
  assert(not assert(Fs.status(path)).exists)
  local left = assert(Fs.list(tmp))
  assert(#left == 0, table.concat(left, ","))
end

local function test_next_walks_a_central_directory_many_windows_long()
  local c = Stream.collect()
  local w = Zip.writer(c, { deterministic = true })
  local n = 3000
  local prefix = string.rep("p", 40) .. "/"
  for i = 1, n do
    assert(w:add_file(prefix .. tostring(i), "body " .. tostring(i), { method = "store" }))
  end
  assert(w:close())
  local r = assert(Zip.open_string(c:result()))
  local listed = assert(r:entries())
  assert(#listed == n)
  local count = 0
  while true do
    local e, trouble = r:next()
    assert(e ~= nil, trouble)
    if e == false then break end
    count = count + 1
    assert(e.path == prefix .. tostring(count), e.path)
    assert(e.path == Array.at(listed, count).path)
    if count % 997 == 0 then
      assert(assert(Stream.read_all((assert(e:open())))) == "body " .. tostring(count))
    end
  end
  assert(count == n, tostring(count))
end

--- A one-entry stored zip made by hand, whose local header carries an
--- extra field of `extra_len` bytes that the central directory's does
--- not.
local function zip_with_local_extra(name: string, body: string, extra_len: integer): string
  local crc = crc32_reference(body)
  local extra = if extra_len > 0 then (le16(0xCAFE) .. le16(extra_len - 4) ..
    string.rep("x", extra_len - 4)) else "" end
  local lfh = "PK\3\4" .. le16(20) .. le16(0) .. le16(0) .. le16(0) .. le16(0x21) ..
    le32(crc) .. le32(#body) .. le32(#body) .. le16(#name) .. le16(#extra) .. name .. extra
  local cd = "PK\1\2" .. le16((3 << 8) | 20) .. le16(20) .. le16(0) .. le16(0) .. le16(0) ..
    le16(0x21) .. le32(crc) .. le32(#body) .. le32(#body) .. le16(#name) .. le16(0) ..
    le16(0) .. le16(0) .. le16(0) .. le32(0x81a40000) .. le32(0) .. name
  local cd_offset = #lfh + #body
  return lfh .. body .. cd .. "PK\5\6" .. le16(0) .. le16(0) .. le16(1) .. le16(1) ..
    le32(#cd) .. le32(cd_offset) .. le16(0)
end

local function test_bodies_read_back_whatever_the_local_extra_field_and_size()
  for _, extra_len in ipairs({ 0, 40, 300, 5000 }) do
    for _, size in ipairs({ 0, 1, 100, 70000 }) do
      local body = string.rep("z", size)
      local r = assert(Zip.open_string(zip_with_local_extra("f", body, extra_len)))
      local got, why = r:next()
      assert(got ~= nil, why)
      assert(got ~= false, "the archive ended")
      local data, trouble = Stream.read_all((assert(got:open())))
      assert(data == body, tostring(extra_len) .. "/" .. tostring(size) .. ": " .. (if trouble ~= nil then tostring(trouble) else "" end))
    end
  end
end

local function test_next_reports_a_symlink_target()
  local r = assert(Zip.open_string((assert(Codec.unbase64(ZIP_B64)))))
  local found = false
  while true do
    local e, trouble = r:next()
    assert(e ~= nil, trouble)
    if e == false then break end
    if e.path == "src/adir/alink" then
      assert(e.kind == "symlink" and e.linkpath == "short.txt", e.linkpath)
      found = true
    end
  end
  assert(found)
end

--- A Reader over `rounds` copies of `chunk`, that calls `each(n)` before
--- its n-th read.
local function repeating(chunk: string, rounds: integer, each?: function(integer)): Stream.Reader
  local n: integer = 0
  local r: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, _max_bytes?: integer): (string | false) | (nil, Failure)
      if n >= rounds then return false end
      n = n + 1
      if each ~= nil then each(n) end
      return chunk
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
  }
  return r
end

local function test_a_streamed_body_round_trips_through_the_reader()
  local chunk = "streamed body, "
  local whole = string.rep(chunk, 5000)
  local whole_crc = crc32_reference(whole)
  for _, method in ipairs({ "deflate", "store" } as {Zip.Method}) do -- checked: cast_refused
    local c = Stream.collect()
    local w = Zip.writer(c)
    assert(w:add_file("a", repeating(chunk, 5000), { method = method }))
    assert(w:add_file("empty", Stream.from_string(""), { method = method, size = 0 }))
    assert(w:add_file("plain", "after a stream", { method = method }))
    assert(w:add_file("sized", Stream.from_string(whole), { method = method, size = #whole }))
    assert(w:close())
    local r = assert(Zip.open_string(c:result()))
    local entries = assert(r:entries())
    assert(#entries == 4)
    assert(assert(Stream.read_all((assert(by_path(entries, "a"):open())))) == whole, method)
    assert(assert(Stream.read_all((assert(by_path(entries, "empty"):open())))) == "", method)
    assert(assert(Stream.read_all((assert(by_path(entries, "plain"):open())))) == "after a stream", method)
    assert(assert(Stream.read_all((assert(by_path(entries, "sized"):open())))) == whole, method)
    local a = by_path(entries, "a")
    assert(a.size == #whole and a.crc32 == whole_crc)
    assert(a.method == method)
    if method == "deflate" then assert(a.compressed_size < #whole // 10) end
  end
end

local function test_a_streamed_entry_carries_a_data_descriptor_after_its_body()
  local body = string.rep("descriptor ", 300)
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("d.txt", Stream.from_string(body), { method = "store" }))
  assert(w:add_file("s.txt", "string", { method = "store" }))
  assert(w:close())
  local bytes = c:result()
  -- The local header: bit 3 set, and no CRC or sizes.
  assert(bytes:sub(1, 4) == "PK\3\4")
  assert((rd32(bytes, 7) & 0xFFFF) == 8, "general-purpose bit 3")
  assert(rd32(bytes, 15) == 0 and rd32(bytes, 19) == 0 and rd32(bytes, 23) == 0)
  -- The descriptor follows the body and repeats what the central
  -- directory records.
  local at = 31 + #"d.txt" + #body
  assert(bytes:sub(at, at + 3) == "PK\7\8", "data descriptor signature")
  assert(rd32(bytes, at + 4) == crc32_reference(body))
  assert(rd32(bytes, at + 8) == #body and rd32(bytes, at + 12) == #body)
  local r = assert(Zip.open_string(bytes))
  local entry = by_path(entries_of(r), "d.txt")
  assert(entry.crc32 == rd32(bytes, at + 4) and entry.compressed_size == #body)
  -- A string body keeps its local header sizes and no descriptor.
  local s = by_path(entries_of(r), "s.txt")
  assert((rd32(bytes, s.offset + 7) & 0xFFFF) == 0)
  assert(rd32(bytes, s.offset + 19) == 6)
end

--- Everything written to it, kept as a list of pieces; `close` and
--- `abort` are noted.
local function recording(): Stream.Writer, {string}
  local pieces: mut {string} = {}
  local w: Stream.Writer = { -- checked: literal_shape
    write = function(_self: Stream.Writer, data: string): (true) | (nil, Failure)
      pieces[#pieces + 1] = data
      return true
    end,
    close = function(_self: Stream.Writer): (true) | (nil, Failure) return true end,
    abort = function(_self: Stream.Writer): (true) | (nil, Failure) return true end,
  }
  return w, pieces
end

local function test_a_streamed_size_of_2_gib_or_more_announces_zip64_up_front()
  local sink, pieces = recording()
  local w = Zip.writer(sink)
  -- The body is far shorter than it says, which fails the write, but
  -- only after the local header has gone out.
  local ok, trouble = w:add_file("big", Stream.from_string("short"),
    { method = "store", size = 1 << 32 })
  assert(not ok and tostring(trouble):find("not 4294967296", 1, true) ~= nil, tostring(trouble))
  local header = pieces[1]
  assert(header ~= nil, "the local header went out")
  assert(header:sub(1, 4) == "PK\3\4")
  assert((rd32(header, 5) & 0xFFFF) == 45, "version needed")
  assert(header:sub(-20, -17) == le16(1) .. le16(16), "a zip64 extra field of two sizes")
  -- With the field there, the header's own sizes are the sentinel.
  assert(rd32(header, 19) == 0xFFFFFFFF and rd32(header, 23) == 0xFFFFFFFF)
  do
    local done, _ = w:close()
    assert(not done)
  end
end

local function test_a_zstd_entry_announcing_zip64_up_front_asks_for_version_6_3()
  local sink, pieces = recording()
  local w = Zip.writer(sink)
  local ok, trouble = w:add_file("big", Stream.from_string("short"),
    { method = "zstd", size = 1 << 32 })
  assert(not ok and tostring(trouble):find("not 4294967296", 1, true) ~= nil, tostring(trouble))
  local header = assert(pieces[1])
  assert(header:sub(1, 4) == "PK\3\4")
  assert(header:sub(-20, -17) == le16(1) .. le16(16), "a zip64 extra field of two sizes")
  assert((rd32(header, 5) & 0xFFFF) == 63, "version needed")
  do
    local done, _ = w:close()
    assert(not done)
  end
end

local function test_a_streamed_size_that_is_wrong_fails_the_write()
  for _, size in ipairs({ 4, 6 }) do
    local w = Zip.writer(Stream.collect())
    local ok, trouble = w:add_file("f", Stream.from_string("12345"), { size = size })
    assert(not ok and tostring(trouble):find("body is 5 bytes", 1, true) ~= nil, tostring(trouble))
    do
      local done, _ = w:add_file("g", "x")
      assert(not done)
    end
    do
      local done, _ = w:close()
      assert(not done)
    end
  end
end

--- A size that no body could have is a mistake in the call, not a failure
--- of the write: it raises, and the writer stays usable.
local function test_a_streamed_size_below_zero_raises()
  local w = Zip.writer(Stream.collect())
  local ok, why: boolean, any = pcall(function()
    local _, _ = w:add_file("f", Stream.from_string("abc"), { size = -1 })
  end)
  assert(not ok and tostring(why):find("zip: opts.size must be at least 0", 1, true) ~= nil,
    tostring(why))
  assert(tostring(why):find("zip_test", 1, true), "blames the caller: " .. tostring(why))
  -- Whatever the body, and before any other refusal of the call.
  for _, call in ipairs({ -- checked: cast_refused
      function() local _, _ = w:add_file("f", "abc", { size = -1 }) end,
      function() local _, _ = w:add_file("dir/", "abc", { size = -1 }) end,
  } as {function()}) do
    ok, why = pcall(call)
    assert(not ok and tostring(why):find("zip: opts.size must be at least 0", 1, true) ~= nil,
      tostring(why))
  end
  assert(w:add_file("g", "x"))
  assert(w:close())
end

local function test_a_failing_body_fails_and_aborts_the_writer()
  local w = Zip.writer(Stream.collect())
  local bad: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, _max_bytes?: integer): (string | false) | (nil, Failure)
      return nil, Failure.new("disk on fire")
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
  }
  local ok, trouble = w:add_file("f", bad)
  assert(not ok and tostring(trouble) == "zip: add_file: disk on fire", tostring(trouble))
  ok, trouble = w:add_file("g", "x")
  assert(not ok and tostring(trouble) == "zip: add_file: disk on fire", tostring(trouble))
end

local function test_a_streamed_body_takes_bounded_memory()
  local block: mut {integer} = {}
  for i = 1, 65536 do
    block[i] = (i * 131 + (i >> 8) + (i >> 3) * 7) & 255
  end
  local pieces: mut {string} = {}
  for first = 1, #block, 4096 do
    pieces[#pieces + 1] = string.char(table.unpack(block, first, math.min(first + 4095, #block)))
  end
  local chunk = table.concat(pieces)
  local rounds = 48 -- 3 MiB through each method
  local warm = 6
  for _, method in ipairs({ "deflate", "store" } as {Zip.Method}) do -- checked: cast_refused
    local written: integer = 0
    local sink: Stream.Writer = { -- checked: literal_shape
      write = function(_self: Stream.Writer, data: string): (true) | (nil, Failure)
        written = written + #data
        return true
      end,
      close = function(_self: Stream.Writer): (true) | (nil, Failure) return true end,
      abort = function(_self: Stream.Writer): (true) | (nil, Failure) return true end,
    }
    collectgarbage()
    collectgarbage()
    local base = collectgarbage("count")
    local early: number = 0.0
    local late: number = 0.0
    local body = repeating(chunk, rounds, function(n: integer)
      collectgarbage()
      local grown = collectgarbage("count") - base
      if n <= warm then
        early = math.max(early, grown)
      else
        late = math.max(late, grown)
      end
    end)
    local w = Zip.writer(sink)
    assert(w:add_file("big", body, { method = method }))
    assert(w:close())
    assert(written > 0 and (method == "deflate" or written > #chunk * rounds), method)
    assert(early < 512 and late < early + 128,
      ("%s grew %.0f KiB, then %.0f KiB, over %d KiB of input"):format(
        method, early, late, (#chunk * rounds) // 1024))
  end
end

local function test_a_symlink_round_trips_with_its_target_mode_and_time()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("a.txt", "hello"))
  assert(w:add_symlink("link", "a.txt", { mtime = 1700000000 }))
  assert(w:add_symlink("deep/link", "../a.txt", { mode = 0x1ed }))
  assert(w:close())
  local r = assert(Zip.open_string(c:result()))
  local entries = entries_of(r)
  local link = by_path(entries, "link")
  assert(link.kind == "symlink" and link.linkpath == "a.txt", link.kind)
  assert(link.mode == 0x1ff and link.size == 5 and link.method == "store" and link.mtime == 1700000000)
  assert(by_path(entries, "deep/link").mode == 0x1ed)
  assert(by_path(entries, "deep/link").linkpath == "../a.txt")
  assert(by_path(entries, "a.txt").kind == "file" and by_path(entries, "a.txt").linkpath == "")
  -- `next` says the same of each entry.
  local seen: mut {string:string} = {}
  while true do
    local entry, trouble = r:next()
    assert(entry ~= nil, trouble)
    if entry == false then break end
    seen[entry.path] = entry.kind .. ":" .. entry.linkpath
  end
  assert(seen.link == "symlink:a.txt" and seen["a.txt"] == "file:") -- checked: map_field
end

--- A symlink whose stored target holds a NUL fails the walk that reaches
--- it, for good, and the list of entries: a target cut at the NUL would point elsewhere. The writer
--- refuses one, so the archive is patched, its checksums with it.
local function test_a_nul_byte_in_a_symlink_target_is_refused()
  local function crc_of(text: string): integer
    local probe = Stream.collect()
    local pw = Zip.writer(probe)
    assert(pw:add_file("p", text, { method = "store" }))
    assert(pw:close())
    return by_path(entries_of(assert(Zip.open_string(probe:result()))), "p").crc32
  end
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_symlink("link", "aXb"))
  assert(w:close())
  local raw = c:result():gsub("aXb", "a\0b")
  local crc = string.pack("<I4", crc_of("aXb"))
  local patched, copies = raw:gsub(crc:gsub("%p", "%%%0"), (string.pack("<I4", crc_of("a\0b")):gsub("%%", "%%%%")))
  -- The local header's and the central directory's, and no other.
  assert(copies == 2, tostring(copies))
  raw = patched
  local r = assert(Zip.open_string(raw))
  for _ = 1, 2 do
    local entry, trouble = r:next()
    assert(entry == nil and tostring(trouble):find("NUL byte in the target of symlink link", 1, true) ~= nil,
      tostring(trouble))
  end
  local all, trouble = r:entries()
  assert(all == nil and tostring(trouble):find("NUL byte in the target of symlink link", 1, true) ~= nil, tostring(trouble))
end

--- An archive of `count` central entries that all name one local entry of
--- external attributes `attrs`: a deflated body of `blocks` empty stored
--- blocks and then the one byte "a".
local function shared_body(count: integer, blocks: integer, attrs: integer): string
  local body = ("\0\0\0\xff\xff"):rep(blocks) .. "\1" .. le16(1) .. le16(0xFFFE) .. "a"
  local sizes = le32(crc32_reference("a")) .. le32(#body) .. le32(1)
  local lfh = "PK\3\4" .. le16(20) .. le16(0) .. le16(8) .. le16(0) .. le16(33) .. sizes .. le16(1) .. le16(0) .. "l" ..
    body
  local cdfh = "PK\1\2" .. le16((3 << 8) | 20) .. le16(20) .. le16(0) .. le16(8) .. le16(0) .. le16(33) .. sizes ..
    le16(1) .. le16(0) .. le16(0) .. le16(0) .. le16(0) .. le32(attrs) .. le32(0) .. "l"
  return lfh .. cdfh:rep(count) .. "PK\5\6" .. le16(0) .. le16(0) .. le16(count) .. le16(count) ..
    le32(#cdfh * count) .. le32(#lfh) .. le16(0)
end

--- Many entries over one body ask for that body's work again and again: the
--- archive is refused at open, from its directory alone, whatever the
--- entries are. One entry, or a link with a short body, still reads.
local function test_entries_that_share_a_body_are_refused_at_open()
  for _, attrs in ipairs({ 0xA1FF << 16, 0x81A4 << 16 }) do
    local r, trouble = Zip.open_string(shared_body(2, 100, attrs))
    assert(r == nil and tostring(trouble):find("entries overlap: up to l", 1, true) ~= nil, tostring(trouble))
    local one = assert(Zip.open_string(shared_body(1, 100, attrs)))
    local entry = by_path(entries_of(one), "l")
    assert(entry.linkpath == (if entry.kind == "symlink" then "a" else "" end), entry.linkpath)
  end
end

local function test_a_symlink_with_a_long_compressed_body_is_refused_at_open()
  local r, trouble = Zip.open_string(shared_body(1, 1024, 0xA1FF << 16))
  assert(r == nil and tostring(trouble):find("5126-byte compressed target", 1, true) ~= nil, tostring(trouble))
  -- A file may have such a body.
  assert(#entries_of(assert(Zip.open_string(shared_body(1, 1024, 0x81A4 << 16)))) == 1)
end

--- Opening reads no body: the local header is damaged, and only the walk
--- that reaches the link meets it.
local function test_open_reads_no_symlink_target()
  local r = assert(Zip.open_string("XX" .. shared_body(1, 0, 0xA1FF << 16):sub(3)))
  local entry, trouble = r:next()
  assert(entry == nil and tostring(trouble):find("bad local file header", 1, true) ~= nil, tostring(trouble))
end

local function test_a_symlink_a_reader_would_refuse_is_refused_when_added()
  local w = Zip.writer(Stream.collect())
  local ok, trouble = w:add_symlink("l", string.rep("t", 4097))
  assert(not ok and tostring(trouble):find("4097-byte target", 1, true) ~= nil, tostring(trouble))
  ok, trouble = w:add_symlink("l", "a\0b")
  assert(not ok and tostring(trouble):find("NUL", 1, true) ~= nil, tostring(trouble))
  ok, trouble = w:add_symlink("dir/", "x")
  assert(not ok and tostring(trouble):find("ends in /", 1, true) ~= nil, tostring(trouble))
  -- Each refusal is of an argument, not a failed write: the longest
  -- target a reader takes is still written, and the archive opens.
  assert(w:add_symlink("l", string.rep("t", 4096)))
  assert(w:close())
end

--- The Unix time of a UTC calendar moment.
local function unix(year: integer, month: integer, day: integer, hour: integer, minute: integer,
                    second: integer): integer
  local ns = assert(Time.from_civil({ -- checked: literal_shape
    year = year, month = month, day = day, hour = hour, minute = minute, second = second,
    ns = 0,
  }))
  return ns // 1000000000
end

--- A DOS date and time are only bits: those spelling no calendar day or
--- clock reading are clamped to the nearest there is, not carried over
--- into the next month or day.
local function test_a_dos_date_no_calendar_has_is_clamped()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("f", "x", { method = "store" }))
  assert(w:close())
  local raw = c:result()
  local header = (assert(raw:find("PK\1\2", 1, true)))
  local function mtime_of(year: integer, month: integer, day: integer, hour: integer,
                          minute: integer, second: integer): integer
    local date = ((year - 1980) << 9) | (month << 5) | day
    local clock = (hour << 11) | (minute << 5) | (second // 2)
    local r = assert(Zip.open_string(patch(raw, header + 12, le16(clock) .. le16(date))))
    return Array.at(entries_of(r), 1).mtime
  end
  assert(mtime_of(2021, 2, 31, 10, 20, 30) == unix(2021, 2, 28, 10, 20, 30))
  assert(mtime_of(2020, 2, 30, 10, 20, 30) == unix(2020, 2, 29, 10, 20, 30))
  assert(mtime_of(2021, 4, 31, 10, 20, 30) == unix(2021, 4, 30, 10, 20, 30))
  assert(mtime_of(2021, 13, 1, 10, 20, 30) == unix(2021, 12, 1, 10, 20, 30))
  assert(mtime_of(2021, 0, 0, 10, 20, 30) == unix(2021, 1, 1, 10, 20, 30))
  assert(mtime_of(2021, 6, 15, 30, 63, 62) == unix(2021, 6, 15, 23, 59, 59))
  -- A date that is real is read as it is, including the last day of a
  -- month and a leap day.
  assert(mtime_of(2020, 2, 29, 0, 0, 0) == unix(2020, 2, 29, 0, 0, 0))
  assert(mtime_of(2107, 12, 31, 23, 59, 58) == 4354819198)
end

--- A UTC time in an extra field stands before the DOS fields, and one that is cut short, not set or of no use does not.
local function test_an_extra_field_gives_the_time_in_utc()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("f", "x", { method = "store" }))
  assert(w:close())
  local raw = c:result()
  local header = (assert(raw:find("PK\1\2", 1, true)))
  local tail = (assert(raw:find("PK\5\6", 1, true)))
  local function mtime_of(extra: string): integer
    local directory = patch(raw:sub(header, tail - 1), 31, le16(#extra)) .. extra
    local all = raw:sub(1, header - 1) .. directory .. patch(raw:sub(tail), 13, le32(#directory))
    return Array.at(entries_of(assert(Zip.open_string(all))), 1).mtime
  end
  local function field(id: integer, data: string): string
    return le16(id) .. le16(#data) .. data
  end
  local function ntfs(tag: integer, ticks: integer): string
    return field(0x000A, le32(0) .. le16(tag) .. le16(24) .. string.pack("<i8i8i8", ticks, 1, 1))
  end
  local dos = 315532800 -- what an entry given no time has
  local extended = field(0x5455, "\1" .. le32(1234567891))
  assert(mtime_of(extended) == 1234567891)
  assert(mtime_of(field(0xCAFE, "abc") .. extended) == 1234567891, "after another field")
  assert(mtime_of(field(0x5455, "\1\255\255\255\127")) == 0x7FFFFFFF, "the last")
  assert(mtime_of(field(0x000D, le32(5) .. le32(1234567892) .. le32(0))) == 1234567892, "PKWARE's")
  assert(mtime_of(field(0x5855, le32(5) .. le32(1234567892))) == 1234567892, "the second of its two")
  assert(mtime_of(ntfs(1, 116444736000000000 + 12345678939999999)) == 1234567893, "whole seconds")
  assert(mtime_of(ntfs(1, 116444736000000000 - 1)) == -1, "before 1970")
  -- None of these gives a time.
  assert(mtime_of(field(0x5455, "\2" .. le32(5))) == dos, "only the last access")
  assert(mtime_of(field(0x5455, "\1\0\0\0\128")) == dos, "before 1970, or after 2038")
  assert(mtime_of(field(0x5855, le32(5) .. "\255\255\255\255")) == dos, "as above")
  assert(mtime_of(field(0x5455, "\1abc")) == dos, "four bytes")
  assert(mtime_of(field(0x5455, "")) == dos, "no bytes")
  assert(mtime_of(field(0x5855, le32(5))) == dos, "only half")
  assert(mtime_of(ntfs(2, 116444736000000000)) == dos, "another attribute")
  assert(mtime_of(ntfs(1, 0)) == dos and mtime_of(ntfs(1, -1)) == dos and mtime_of(ntfs(1, math.maxinteger)) == dos)
  assert(mtime_of(ntfs(1, 0) .. extended) == 1234567891, "the first that gives one")
  assert(mtime_of(le16(0x5455) .. le16(9) .. "\1" .. le32(5)) == dos, "past the end")
  assert(mtime_of("\85\84\5") == dos, "no whole field")
end

--- Entries of one archive, the days going back and forth, each keep their own.
local function test_mtimes_of_several_days_do_not_mix()
  local day = 1709164800 -- 2024-02-29 00:00:00
  local times = { day, day + 86398, day + 86400, day - 2, day + 3600 * 13 + 60 * 14 + 16, day + 366 * 86400, 0, day }
  local out = Stream.collect()
  local w = Zip.writer(out)
  for i, mtime in ipairs(times) do
    assert(w:add_file(tostring(i), "x", { mtime = mtime }))
  end
  assert(w:close())
  local held = entries_of(assert(Zip.open_string(out:result())))
  for i, mtime in ipairs(times) do
    local got = by_path(held, tostring(i)).mtime
    assert(got == mtime, tostring(i) .. ": " .. tostring(got))
  end
end

--- In an extra field from 1970 to 2038, and in the DOS fields before and after.
local function test_an_mtime_survives_the_round_trip()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("a", "x", { mtime = 1700000001 }))
  assert(w:add_file("b", "x", { mtime = 315532800 }))
  assert(w:add_file("c", "x", { mtime = 315532799 }))
  assert(w:add_file("d", "x", { mtime = -5 }))
  assert(w:add_file("e", "x", { mtime = math.maxinteger }))
  assert(w:add_file("f", Stream.from_string("x"), { mtime = 0x7FFFFFFF }))
  assert(w:add_file("g", "x", { mtime = 0x80000001 }))
  assert(w:add_dir("h", { mtime = 0 }))
  assert(w:add_file("i", "x"))
  assert(w:close())
  local entries = entries_of((assert(Zip.open_string(c:result()))))
  assert(by_path(entries, "a").mtime == 1700000001)
  assert(by_path(entries, "b").mtime == 315532800)
  assert(by_path(entries, "c").mtime == 315532799 and by_path(entries, "d").mtime == 315532800)
  assert(by_path(entries, "e").mtime == 4354819198)
  assert(by_path(entries, "f").mtime == 0x7FFFFFFF and by_path(entries, "g").mtime == 0x80000000)
  assert(by_path(entries, "h/").mtime == 0 and by_path(entries, "i").mtime == 315532800)
end

--- Other tools read the time from either header. An entry with no time, and each of a deterministic archive, has no field.
local function test_the_time_field_is_in_both_headers_or_in_none()
  local field = "UT\5\0\1" .. le32(1700000001)
  local function fields_of(mtime?: integer, deterministic?: boolean, body?: Stream.Reader): integer
    local c = Stream.collect()
    local w = Zip.writer(c, { deterministic = deterministic })
    assert(w:add_file("f", if body ~= nil then body else "x" end, { mtime = mtime }))
    assert(w:close())
    local raw = c:result()
    local _, count = raw:gsub("f" .. field, "")
    local _, any = raw:gsub("fUT", "")
    assert(any == count, "a field of another time")
    return count
  end
  assert(fields_of(1700000001) == 2 and fields_of(1700000001, false, Stream.from_string("x")) == 2)
  assert(fields_of(nil) == 0 and fields_of(1700000001, true) == 0)
end

local function test_entries_of_a_reader_closed_first_fail_as_next_does()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("f", "body"))
  assert(w:close())
  local r = assert(Zip.open_string(c:result()))
  assert(r:close())
  local entries, trouble = r:entries()
  assert(entries == nil and tostring(trouble):find("closed", 1, true) ~= nil, tostring(trouble))
  local entry, next_trouble = r:next()
  assert(entry == nil and tostring(next_trouble):find("closed", 1, true) ~= nil, tostring(next_trouble))
  local again, again_trouble = r:entries()
  assert(again == nil and tostring(again_trouble) == tostring(trouble), "a failed listing is not kept")
end

--- A failing Writer's own words are returned by the writer as they
--- are; a failing body Reader's are told what the writer was doing.
local function test_a_failing_underlying_writer_is_answered_as_it_said_it()
  local function closed(_self: Stream.Writer): (true) | (nil, Failure) return true end
  local full: Stream.Writer = { -- checked: literal_shape
    write = function(_self: Stream.Writer, _data: string): (true) | (nil, Failure)
      return nil, Failure.new("disk full")
    end,
    close = closed, abort = closed,
  }
  local w = Zip.writer(full)
  local ok, trouble = w:add_file("f", Stream.from_string(string.rep("x", 100000)), { size = 100000 })
  assert(not ok and tostring(trouble) == "disk full", tostring(trouble))
  -- The failure is kept as it is: every later call returns that one.
  local dir, dir_trouble = w:add_dir("d")
  assert(not dir and dir_trouble == trouble, tostring(dir_trouble))
  local body, body_trouble = w:file_writer("g")
  assert(body == nil and body_trouble == trouble, tostring(body_trouble))
  local shut, shut_trouble = w:close()
  assert(not shut and shut_trouble == trouble, tostring(shut_trouble))
end

--- The CRC-32 a zip records for `body` written whole as a string, or,
--- with `rounds`, streamed as that many copies of it.
local function recorded_crc(body: string, rounds?: integer): integer
  local c = Stream.collect()
  local w = Zip.writer(c)
  local data: string | Stream.Reader = body
  if rounds ~= nil then data = repeating(body, rounds) end
  assert(w:add_file("f", data, { method = "store" }))
  assert(w:close())
  return by_path(entries_of((assert(Zip.open_string(c:result())))), "f").crc32
end

local function test_the_recorded_crc32_matches_the_known_value_and_continues()
  -- crc32("hello, cosmic!") from Python's binascii.crc32.
  assert(recorded_crc("hello, cosmic!") == 3327618652)
  assert(recorded_crc("") == 0)
  -- Long, and at an unaligned start: the hardware paths fold 16 bytes
  -- at a time and handle the ragged ends apart (binascii.crc32 again).
  local bytes: mut {string} = {}
  for i = 0, 255 do
    bytes[#bytes + 1] = string.char(i)
  end
  local block = table.concat(bytes)
  local long = block:rep(40)
  assert(recorded_crc(long) == 3150855069)
  assert(recorded_crc(long:sub(4, 1000)) == 2769185661)
  -- Streamed in 256-byte reads, each continuing the last's sum.
  assert(recorded_crc(block, 40) == 3150855069)
  -- Reads of 37 bytes, past the 16 the hardware paths fold at a time and
  -- not a multiple of it.
  local odd = long:sub(1, 37)
  assert(recorded_crc(odd, 28) == crc32_reference(odd:rep(28)))
  assert(recorded_crc("cosmic!", 3) == crc32_reference("cosmic!cosmic!cosmic!"))
  assert(crc32_reference("hello, cosmic!") == 3327618652)
  assert(crc32_reference(long) == 3150855069)
end

------------------------------------------------------------------
-- zstd (method 93)
------------------------------------------------------------------

--- `data` as the one zstd frame cosmic.compress writes.
local function zstd_frame(data: string): string
  local encoder = assert(Compress.encoder("zstd"))
  local frame = assert(Stream.run(encoder, data))
  return frame
end

--- A one-entry zip laid out by hand from the APPNOTE: a local header
--- and a central directory record for "f", method 93, version needed 63,
--- recording `crc`, `usize` and the length of `payload`, which is the
--- body as stored. The bytes are built by hand from the APPNOTE layout,
--- so no external tool is needed; the frame comes from
--- [`cosmic.compress.encoder`]. `method` puts another method number
--- in both headers.
local function zstd_zip_by_hand(payload: string, crc: integer, usize: integer, method?: integer): string
  local name = "f"
  local m = method or 93
  local lfh = "PK\3\4" .. le16(63) .. le16(0) .. le16(m) .. le16(0) .. le16(0x21) ..
    le32(crc) .. le32(#payload) .. le32(usize) .. le16(#name) .. le16(0) .. name
  local body = lfh .. payload
  local cd = "PK\1\2" .. le16(63) .. le16(63) .. le16(0) .. le16(m) .. le16(0) .. le16(0x21) ..
    le32(crc) .. le32(#payload) .. le32(usize) .. le16(#name) .. le16(0) .. le16(0) .. le16(0) ..
    le16(0) .. le32(0x81A4 << 16) .. le32(0) .. name
  return body .. cd .. "PK\5\6" .. le16(0) .. le16(0) .. le16(1) .. le16(1) .. le32(#cd) ..
    le32(#body) .. le16(0)
end

--- What reading entry "f" of `raw` to its end returns.
local function read_f(raw: string): string?, string
  local r = assert(Zip.open_string(raw))
  local body = assert(by_path(entries_of(r), "f"):open())
  local got, failure = Stream.read_all(body)
  if got == nil then return nil, tostring(failure) end
  return got, ""
end

local function test_a_zstd_entry_round_trips_whole_and_streamed()
  local text = string.rep("zstd inside a zip, ", 4000)
  local c = Stream.collect()
  local w = Zip.writer(c, { deterministic = true })
  assert(w:add_file("whole", text, { method = "zstd" }))
  assert(w:add_file("streamed", Stream.from_string(text), { method = "zstd" }))
  assert(w:add_file("sized", Stream.from_string(text), { method = "zstd", size = #text }))
  assert(w:add_file("empty", "", { method = "zstd" }))
  assert(w:close())
  local raw = c:result()
  local r = assert(Zip.open_string(raw))
  local entries = assert(r:entries())
  assert(#entries == 4)
  for _, name in ipairs({ "whole", "streamed", "sized" }) do
    local e = by_path(entries, name)
    assert(e.method == "zstd" and e.method_number == 93, name)
    assert(e.size == #text and e.crc32 == crc32_reference(text), name)
    assert(e.compressed_size < #text // 10, name)
    assert(assert(Stream.read_all((assert(e:open())))) == text, name)
  end
  assert(assert(Stream.read_all((assert(by_path(entries, "empty"):open())))) == "")
  assert(by_path(entries, "empty").method == "zstd")
end

local function test_a_zstd_entry_asks_for_version_6_3_to_extract()
  local c = Stream.collect()
  local w = Zip.writer(c)
  assert(w:add_file("whole", "x", { method = "zstd" }))
  assert(w:add_file("streamed", Stream.from_string("x"), { method = "zstd" }))
  assert(w:add_file("plain", "x", { method = "deflate" }))
  assert(w:close())
  local raw = c:result()
  local lfhs: mut {integer} = {}
  local cds: mut {integer} = {}
  local from = 1
  while true do
    local at = raw:find("PK\3\4", from, true)
    if at == nil then break end
    lfhs[#lfhs + 1] = string.unpack("<I2", raw, at + 4)
    from = at + 4
  end
  from = 1
  while true do
    local at = raw:find("PK\1\2", from, true)
    if at == nil then break end
    cds[#cds + 1] = string.unpack("<I2", raw, at + 6)
    from = at + 4
  end
  assert(table.concat(lfhs, ",") == "63,63,20", table.concat(lfhs, ","))
  assert(table.concat(cds, ",") == "63,63,20", table.concat(cds, ","))
end

local function test_a_zstd_entry_written_by_hand_reads_back()
  local text = string.rep("by hand ", 500)
  local raw = zstd_zip_by_hand(zstd_frame(text), crc32_reference(text), #text)
  local r = assert(Zip.open_string(raw))
  local e = by_path(entries_of(r), "f")
  assert(e.method == "zstd" and e.size == #text)
  assert(read_f(raw) == text)
end

local function test_an_entry_of_a_method_this_reader_cannot_open_lists_with_no_name()
  local raw = zstd_zip_by_hand("bzip2 bytes", 0, 11, 12)
  local e = by_path(entries_of(assert(Zip.open_string(raw))), "f")
  assert(e.method == nil and e.method_number == 12 and e.size == 11)
  local body, trouble = e:open()
  assert(body == nil and tostring(trouble):find("unsupported compression method 12", 1, true) ~= nil,
    tostring(trouble))
end

local function test_an_entry_read_hands_its_method_back_to_a_writer()
  local c = Stream.collect()
  local w = Zip.writer(c, { deterministic = true })
  assert(w:add_file("z", "zz", { method = "zstd" }))
  assert(w:add_file("s", "ss", { method = "store" }))
  assert(w:close())
  local again = Stream.collect()
  local copy = Zip.writer(again, { deterministic = true })
  for _, e in ipairs(entries_of(assert(Zip.open_string(c:result())))) do
    local body = assert(Stream.read_all((assert(e:open()))))
    assert(copy:add_file(e.path, body, { method = e.method }))
  end
  assert(copy:close())
  assert(again:result() == c:result())
end

local function test_a_zstd_entry_with_a_wrong_crc32_is_refused()
  local text = string.rep("checked ", 100)
  local raw = zstd_zip_by_hand(zstd_frame(text), crc32_reference(text) ~ 1, #text)
  local data, trouble = read_f(raw)
  assert(data == nil and trouble:find("crc32 mismatch", 1, true) ~= nil, trouble)
end

local function test_a_zstd_entry_larger_than_its_recorded_size_fails()
  local text = string.rep("bounded ", 1000)
  local raw = zstd_zip_by_hand(zstd_frame(text), crc32_reference(text), 100)
  local data, trouble = read_f(raw)
  assert(data == nil and trouble:find("larger than its recorded size of 100 bytes", 1, true) ~= nil,
    trouble)
end

local function test_a_zstd_entry_smaller_than_its_recorded_size_fails()
  local text = string.rep("short ", 100)
  local raw = zstd_zip_by_hand(zstd_frame(text), crc32_reference(text), #text + 5)
  local data, trouble = read_f(raw)
  assert(data == nil and trouble:find("size mismatch", 1, true) ~= nil, trouble)
end

local function test_a_truncated_zstd_entry_is_refused()
  local text = string.rep("truncated ", 500)
  local frame = zstd_frame(text)
  for _, keep in ipairs({ #frame - 1, #frame - 4, #frame // 2, 3 }) do
    local raw = zstd_zip_by_hand(frame:sub(1, keep), crc32_reference(text), #text)
    local data, trouble = read_f(raw)
    assert(data == nil and trouble ~= "", "kept " .. tostring(keep))
  end
end

local function test_a_corrupt_zstd_entry_is_refused()
  local text = string.rep("corrupt ", 500)
  local frame = zstd_frame(text)
  -- A flipped byte in the middle of the frame, and one in its content
  -- checksum at the end: either fails the read, as the decoder or the
  -- entry's own CRC32 finds it.
  for _, at in ipairs({ #frame // 2, #frame }) do
    local bad = frame:sub(1, at - 1) .. string.char(string.unpack("B", frame, at) ~ 0xFF) .. frame:sub(at + 1)
    local data, trouble = read_f(zstd_zip_by_hand(bad, crc32_reference(text), #text))
    assert(data == nil and trouble ~= "", "flipped " .. tostring(at))
  end
end

local function test_a_second_zstd_frame_in_an_entry_counts_against_its_size()
  local text = string.rep("trailing ", 100)
  local frame = zstd_frame(text)
  -- A second frame decodes, so its bytes run past the recorded size.
  local data, trouble = read_f(zstd_zip_by_hand(frame .. zstd_frame("more"), crc32_reference(text), #text))
  assert(data == nil and trouble:find("larger than its recorded size", 1, true) ~= nil, trouble)
end

--- `entry` finds an entry by its path, the first where two share it,
--- and names a path the archive does not hold.
local function test_entry_finds_an_entry_by_path()
  local out = Stream.collect()
  local w = Zip.writer(out)
  assert(w:add_file("a.txt", "one"))
  assert(w:add_file("dir/b.txt", "two"))
  assert(w:add_file("a.txt", "again"))
  assert(w:close())
  local r = assert(Zip.open_string(out:result()))
  local b = assert(r:entry("dir/b.txt"))
  assert(assert(Stream.read_all((assert(b:open())))) == "two")
  local a = assert(r:entry("a.txt"))
  assert(assert(Stream.read_all((assert(a:open())))) == "one")
  local none, why = r:entry("c.txt")
  assert(none == nil and tostring(why) == 'zip: no entry "c.txt"', tostring(why))
  assert(r:close())
end

--- With `ignore_case`, a path matches whatever the case of its ASCII
--- letters, the first of the entries that match standing; without it,
--- only the exact path does.
local function test_entry_ignores_case_when_asked()
  local out = Stream.collect()
  local w = Zip.writer(out)
  assert(w:add_file("XL/Workbook.xml", "one"))
  assert(w:add_file("xl/workbook.XML", "two"))
  assert(w:close())
  local r = assert(Zip.open_string(out:result()))
  local found = assert(r:entry("xl/workbook.xml", { ignore_case = true }))
  assert(found.path == "XL/Workbook.xml", found.path)
  local none, why = r:entry("xl/workbook.xml")
  assert(none == nil and tostring(why) == 'zip: no entry "xl/workbook.xml"', tostring(why))
  assert(assert(r:entry("xl/workbook.XML")).path == "xl/workbook.XML")
  local missing, any_case = r:entry("xl/other.xml", { ignore_case = true })
  assert(missing == nil and tostring(any_case) == 'zip: no entry "xl/other.xml" in any case', tostring(any_case))
  assert(r:close())
  -- Only ASCII letters fold: É and é are other letters, as part names hold them.
  local accented = Stream.collect()
  local aw = Zip.writer(accented)
  assert(aw:add_file("\u{C9}t\u{E9}.txt", "summer"))
  assert(aw:close())
  local ar = assert(Zip.open_string(accented:result()))
  local folded, folded_why = ar:entry("\u{C9}T\u{E9}.TXT", { ignore_case = true })
  assert(folded ~= nil, folded_why)
  local other, _ = ar:entry("\u{E9}t\u{E9}.txt", { ignore_case = true })
  assert(other == nil)
  assert(ar:close())
end

--- `file_writer` takes an entry's body a piece at a time, compressed as
--- it comes, by every method, and the archive reads it back whole.
local function test_file_writer_writes_a_body_in_pieces()
  local methods: {Zip.Method} = { "store", "deflate", "zstd" }
  for _, method in ipairs(methods) do
    local out = Stream.collect()
    local w = Zip.writer(out)
    local body = assert(w:file_writer("big.txt", { method = method, mode = 0x1ed, mtime = 1700000000 }))
    local lines: mut {string} = {}
    for i = 1, 100 do
      local line = "line " .. tostring(i) .. "\n"
      lines[#lines + 1] = line
      assert(body:write(line))
    end
    assert(body:close())
    local empty = assert(w:file_writer("empty.txt", { method = method }))
    assert(empty:close())
    assert(w:add_file("after.txt", "next"))
    assert(w:close())
    local r = assert(Zip.open_string(out:result()))
    local big = assert(r:entry("big.txt"))
    assert(big.mode == 0x1ed and big.mtime == 1700000000, method)
    local text = assert(Stream.read_all((assert(big:open()))))
    assert(text == table.concat(lines), method .. ": " .. tostring(#text))
    assert(assert(Stream.read_all((assert((assert(r:entry("empty.txt"))):open())))) == "", method)
    assert(assert(Stream.read_all((assert((assert(r:entry("after.txt"))):open())))) == "next")
    assert(r:close())
  end
end

--- While a body is open the archive takes no other entry and does not
--- close; a body short of its promised size fails the archive; writing
--- to a closed body is refused; and aborting a body abandons the archive.
local function test_file_writer_holds_the_archive_while_open()
  local w = Zip.writer(Stream.collect())
  local body = assert(w:file_writer("a.txt"))
  local added, why = w:add_file("b.txt", "x")
  assert(not added and tostring(why) == "zip: b.txt: a.txt is still open", tostring(why))
  local second, swhy = w:file_writer("c.txt")
  assert(second == nil and tostring(swhy) == "zip: c.txt: a.txt is still open", tostring(swhy))
  local closed, cwhy = w:close()
  assert(not closed and tostring(cwhy) == "zip: a.txt is still open", tostring(cwhy))
  assert(body:write("abc"))
  assert(body:close())
  local late, lwhy = body:write("more")
  assert(not late and tostring(lwhy) == "zip: a.txt: the entry is closed", lwhy)
  assert(w:close())

  local short = Zip.writer(Stream.collect())
  local promised = assert(short:file_writer("p.txt", { size = 10 }))
  assert(promised:write("123"))
  local ended, ewhy = promised:close()
  assert(not ended and tostring(ewhy) == "zip: p.txt: body is 3 bytes, not 10 bytes", ewhy)
  local again, awhy = promised:close()
  assert(not again and tostring(awhy) == tostring(ewhy), awhy)
  local shut, shwhy = short:close()
  assert(not shut and tostring(shwhy) == tostring(ewhy), tostring(shwhy))

  local kept = Stream.collect()
  local abandoned = Zip.writer(kept)
  local part = assert(abandoned:file_writer("x.txt"))
  assert(part:write("partial"))
  assert(part:abort())
  assert(kept:result() == "", "the archive was not aborted")
  local committed, cmwhy = abandoned:close()
  assert(not committed and tostring(cmwhy) == "zip: x.txt: the entry was abandoned", tostring(cmwhy))

  local gone = Zip.writer(Stream.collect())
  local orphan = assert(gone:file_writer("o.txt"))
  assert(gone:abort())
  local wrote, wwhy = orphan:write("x")
  assert(not wrote and tostring(wwhy) == "zip: the writer is closed", wwhy)
  local finished, fwhy = orphan:close()
  assert(not finished and tostring(fwhy) == "zip: the writer is closed", fwhy)
end

local said = FailureFixture.said

local is_failure = FailureFixture.is_failure

--- A Reader whose every read times out.
local class TimingOut is Stream.Reader
  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    return nil, Failure.timeout()
  end

  function close(self): (true) | (nil, Failure) return true end
end

local function test_a_body_whose_source_times_out_keeps_the_kind_in_the_writer()
  local w = Zip.writer(Stream.collect())
  local slow: TimingOut = { skip = nil }
  local ok, why = w:add_file("f", slow)
  assert(not ok and is_failure(why, "timeout", 0), said(why))
  assert(tostring(why) == "zip: add_file: timed out", tostring(why))
end

local function test_a_file_that_is_no_zip_is_named(tmp: string)
  local path = tmp .. "/text.zip"
  assert(Fs.write(path, "not a zip file at all"))
  local none, why = Zip.open(path)
  assert(none == nil and is_failure(why, "other", 0, path), said(why))
end

local function test_a_failed_read_of_the_file_keeps_its_errno_and_path(tmp: string)
  local sys = require("cosmic.sys")
  -- A directory opens for reading, and every read of it fails.
  local path = tmp .. "/a.zip"
  assert(Fs.mkdirs(path))
  local none, why = Zip.open(path)
  assert(none == nil and is_failure(why, "system", sys.EISDIR, path), said(why))
end

--- Benches. 1000 small files, written to memory and read back.
local function sample_archive(): string
  local out = Stream.collect()
  local w = Zip.writer(out)
  for i = 1, 1000 do
    assert(w:add_file("dir/f" .. tostring(i), string.rep(tostring(i), 20)))
  end
  assert(w:close())
  return out:result()
end

local function bench_writer_1000_files(b: Bench.B)
  for _ = 1, b.n do
    local _ = sample_archive()
  end
end

local function bench_reader_1000_files(b: Bench.B)
  local zipped = sample_archive()
  b.reset()
  for _ = 1, b.n do
    local r = Zip.open_string(zipped)!
    for _, entry in ipairs(r:entries()!) do
      local body, why = Stream.read_all(entry:open()!)
      if body == nil then error(tostring(why)) end
    end
    assert(r:close())
  end
end
