--- [`cosmic.zip`] against the archives that the tests of Go's archive/zip read, made by the zip programs of several systems,
--- and some damaged ones. [`WANT`] holds what Go's tests expect of each, but for the places that say why not.
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Zip = require("cosmic.zip")

local DIRECTORY <const> = "vendor/go-zip-tests/src/archive/zip/testdata"

Test.policy{ grants = { { path = "vendor/go-zip-tests/src/archive/zip/testdata", letters = "r" } } }

--- `text` with a newline as `\n`, and one that is long or not printable by its length.
local function shown(text: string): string
  if #text > 40 or text:find("[^ -~\n]") ~= nil then return tostring(#text) .. " bytes" end
  return (text:gsub("\n", "\\n"))
end

--- What the reader makes of `data`, a line for each entry: its kind, mode, size, time, path and target, and its body. The
--- last line is the failure, if there is one.
local function listing(data: string): {string}
  local reader, why = Zip.open_string(data)
  if reader == nil then return { tostring(why) } end
  local lines: mut {string} = {}
  for _, entry in ipairs(assert(reader:entries())) do
    local body, trouble = Stream.read_all(assert(entry:open()))
    lines[#lines + 1] = ("%s %o %d %d %s%s [%s]"):format(entry.kind, entry.mode, entry.size, entry.mtime, entry.path,
      if entry.linkpath ~= "" then " -> " .. entry.linkpath else "" end, shown(body or tostring(trouble)))
  end
  return lines
end

--- The lines of each archive. A time is the UTC one of an extra field, or else the entry's DOS fields read as UTC.
local WANT <const>: {string: {string}} = {
  -- It holds a second end record, for other entries.
  ["comment-truncated.zip"] = { "zip: the end of central directory record's comment is cut short" },
  ["crc32-not-streamed.zip"] = {
    "file 644 4 1331254750 foo.txt [foo\\n]",
    "file 644 4 1331254752 bar.txt [bar\\n]",
  },
  ["dd.zip"] = { "file 0 25 1296651980 filename [This is a test textfile.\\n]" },
  ["dupdir.zip"] = {
    "dir 0 0 1640736000 a/ []",
    "file 0 0 1640736000 a/b []",
    "dir 0 0 1640736000 a/b/ []",
    "file 0 0 1640736000 a/b/c []",
  },
  ["go-no-datadesc-sig.zip.base64"] = {
    "file 644 4 1331254750 foo.txt [foo\\n]",
    "file 644 4 1331254752 bar.txt [bar\\n]",
  },
  ["go-with-datadesc-sig.zip"] = {
    "file 0 4 315532800 foo.txt [foo\\n]",
    "file 0 4 315532800 bar.txt [bar\\n]",
  },
  ["readme.zip"] = { "file 644 1096 1283443019 README [1096 bytes]" },
  ["subdir.zip"] = {
    "dir 750 0 1618860596 a/ []",
    "dir 750 0 1618860599 a/b/ []",
    "file 640 0 1618860599 a/b/c []",
  },
  ["symlink.zip"] = { "symlink 777 9 1328306208 symlink -> ../target [../target]" },
  ["test-badbase.zip"] = { "zip: central directory (offset 954, 90 bytes) does not end at its end record, at 1122: where bytes were put ahead of the archive, `zip -A` may correct its offsets" },
  -- Go finds the directory by its size where the offset leads elsewhere. Here the offset must be right.
  ["test-baddirsz.zip"] = { "zip: central directory (offset 954, 152 bytes) does not end at its end record, at 1122: where bytes were put ahead of the archive, `zip -A` may correct its offsets" },
  -- As above: bytes were put ahead of the archive, and its offsets not moved.
  ["test-prefix.zip"] = { "zip: central directory (offset 954, 168 bytes) does not end at its end record, at 1165: where bytes were put ahead of the archive, `zip -A` may correct its offsets" },
  ["test-trailing-junk.zip"] = {
    "file 644 26 1283652721 test.txt [This is a test text file.\\n]",
    "file 644 785 1283665978 gophercolor16x16.png [785 bytes]",
  },
  ["test.zip"] = {
    "file 644 26 1283652721 test.txt [This is a test text file.\\n]",
    "file 644 785 1283665978 gophercolor16x16.png [785 bytes]",
  },
  ["time-22738.zip"] = { "file 0 0 946684800 file []" },
  ["time-7zip.zip"] = { "file 0 0 1509509517 test.txt []" },
  ["time-go.zip"] = { "file 0 0 1509509517 test.txt []" },
  ["time-infozip.zip"] = { "file 644 0 1509509517 test.txt []" },
  ["time-osx.zip"] = { "file 644 0 1509509517 test.txt []" },
  ["time-win7.zip"] = { "file 0 0 1509484318 test.txt []" },
  ["time-winrar.zip"] = { "file 0 0 1509509517 test.txt []" },
  ["time-winzip.zip"] = { "file 0 0 1509509517 test.txt []" },
  ["unix.zip"] = {
    "file 666 8 1323338664 hello [8 bytes]",
    "file 666 6 1323338690 dir/bar [6 bytes]",
    "dir 777 0 1323338886 dir/empty/ []",
    "file 444 12 1323338768 readonly [12 bytes]",
  },
  ["utf8-7zip.zip"] = { "file 0 0 1510002567 世界 []" },
  ["utf8-infozip.zip"] = { "file 644 0 1510002567 世界 []" },
  ["utf8-osx.zip"] = { "file 644 0 1510002567 世界 []" },
  ["utf8-winrar.zip"] = { "file 0 0 1510002567 世界 []" },
  ["utf8-winzip.zip"] = { "file 0 0 1510002567 世界 []" },
  ["winxp.zip"] = {
    "file 0 8 1323338664 hello [8 bytes]",
    "file 0 6 1323338690 dir/bar [6 bytes]",
    "dir 0 0 1323338886 dir/empty/ []",
    "file 0 12 1323338768 readonly [12 bytes]",
  },
  ["zip64-2.zip"] = { "file 644 36 1344623612 README [This small file is in ZIP64 format.\\n]" },
  ["zip64.zip"] = { "file 644 36 1344609212 README [This small file is in ZIP64 format.\\n]" },
}

local function test_the_archives_of_go_are_read_as_go_reads_them()
  local files = assert(Fs.list(DIRECTORY))
  for _, file in ipairs(files) do
    local data = assert(Fs.read(DIRECTORY .. "/" .. file))
    if file:sub(-7) == ".base64" then data = assert(Codec.unbase64_lines(data)) end
    local got, want = table.concat(listing(data), "\n"), table.concat(WANT[file] or {}, "\n")
    assert(got == want, ("%s:\ngot\n%s\nwant\n%s"):format(file, got, want))
  end
  assert(#files == 31, "the archives are there: " .. tostring(#files))
end
