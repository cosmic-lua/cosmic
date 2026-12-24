--- [`cosmic.tar`] against the archives that the tests of Go's archive/tar read, made by GNU tar, BSD tar, star and Go itself,
--- and some damaged ones. [`WANT`] holds what Go's tests expect of each, but for the places that say why not.
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local Tar = require("cosmic.tar")
local Test = require("cosmic.test")

local DIRECTORY <const> = "vendor/go-tar-tests/src/archive/tar/testdata"

Test.policy{ grants = { { path = "vendor/go-tar-tests/src/archive/tar/testdata", letters = "r" } } }

--- `text` as a line of [`WANT`] spells it: a long one by its length and its start, a newline as `\n` and any other byte
--- that is not printable ASCII as `?`.
local function shown(text: string): string
  if #text > 40 then text = text:sub(1, 20) .. "...(" .. tostring(#text) .. ")" end
  return (text:gsub("\n", "\\n"):gsub("[^ -~]", "?"))
end

--- What the reader makes of `data`, a line for each entry: its kind, mode, size, time, owner, path and target, and its
--- body. The last line is the failure, if there is one.
local function listing(data: string): {string}
  local lines: mut {string} = {}
  local reader = Tar.reader(Stream.from_string(data))
  while true do
    local entry, why = reader:next()
    if entry == nil then
      lines[#lines + 1] = tostring(why)
      break
    end
    if entry == false then break end
    local body, trouble = Stream.read_all(assert(entry:open()))
    lines[#lines + 1] = ("%s %o %d %d %d:%d %s%s [%s]"):format(entry.kind, entry.mode, entry.size, entry.mtime, entry.uid,
      entry.gid, shown(entry.path), if entry.linkpath ~= "" then " -> " .. shown(entry.linkpath) else "" end,
      shown(body or tostring(trouble)))
  end
  return lines
end

--- The lines of each archive. A sparse file is `other` here, with the bytes that the archive stores as its size and, in the
--- newer formats, the name that GNU tar puts in the header for a reader that knows no sparse files. Go expands it.
local WANT <const>: {string: {string}} = {
  ["file-and-dir.tar"] = {
    "file 0 5 0 0:0 small.txt [Kilts]",
    "dir 0 0 0 0:0 dir/ []",
  },
  -- `D`, a directory with the list of what it holds, is `other` too.
  ["gnu-incremental.tar"] = {
    "other 755 14 1441973427 1000:1000 test2/ [Yfoo?Ysparse??]",
    "file 644 64 1441973363 1000:1000 test2/foo [fewafewa\\nfewa\\nfeawfe...(64)]",
    "other 644 0 1441973427 1000:1000 test2/sparse []",
  },
  -- Go cuts the name at the NUL.
  ["gnu-long-nul.tar"] = { "tar: NUL byte inside a GNU long name" },
  ["gnu-multi-hdrs.tar"] = { "symlink 0 0 0 0:0 GNU2/GNU2/long-path-name -> GNU4/GNU4/long-linkpath-name []" },
  ["gnu-nil-sparse-data.tar"] = { "other 0 1000 0 0:0 sparse.db [01234567890123456789...(1000)]" },
  ["gnu-nil-sparse-hole.tar"] = { "other 0 0 0 0:0 sparse.db []" },
  ["gnu-not-utf8.tar"] = { "file 644 0 0 1000:1000 hi????bye []" },
  ["gnu-sparse-big.tar.base64"] = { "other 0 3072 0 0:0 gnu-sparse [????????????????????...(3072)]" },
  ["gnu-utf8.tar"] = { "file 644 0 0 1000:1000 ????????????????????...(162) []" },
  ["gnu.tar"] = {
    "file 640 5 1244428340 73025:5000 small.txt [Kilts]",
    "file 640 11 1244436044 73025:5000 small2.txt [Google.com\\n]",
  },
  ["hardlink.tar"] = {
    "file 644 15 1425484303 1000:100 file.txt [Slartibartfast\\n]",
    "hardlink 644 0 1425484303 1000:100 hard.txt -> file.txt []",
  },
  ["hdr-only.tar"] = {
    "dir 750 0 1442273732 319973:5000 dir/ []",
    "other 640 0 1442273806 319973:5000 fifo []",
    "file 640 46 1442273747 319973:5000 file [The quick brown fox ...(46)]",
    "hardlink 640 0 1442273747 319973:5000 hardlink -> file []",
    "other 666 0 1442264573 319973:5000 null []",
    "other 660 0 1442264573 319973:5000 sda []",
    "symlink 777 0 1442273756 319973:5000 symlink -> file []",
    "symlink 777 0 1442274044 319973:5000 badlink -> missing []",
    "dir 750 0 1442273732 319973:5000 dir/ []",
    "other 640 0 1442273806 319973:5000 fifo []",
    "file 640 46 1442273747 319973:5000 file [The quick brown fox ...(46)]",
    "hardlink 640 0 1442273747 319973:5000 hardlink -> file []",
    "other 666 0 1442264573 319973:5000 null []",
    "other 660 0 1442264573 319973:5000 sda []",
    "symlink 777 0 1442273756 319973:5000 symlink -> file []",
    "symlink 777 0 1442274044 319973:5000 badlink -> missing []",
  },
  -- Written by a fault of Go before 1.8, which Go reads around. GNU tar reads this name.
  ["invalid-go17.tar"] = { "file 0 0 0 2097152:0 foo []" },
  ["issue10968.tar"] = { "tar: header size field is a base-256 value past the integer range" },
  ["issue11169.tar"] = { "stream: skip past the end of the data" },
  ["issue12435.tar"] = { "tar: bad header checksum" },
  ["neg-size.tar.base64"] = { "tar: header size field is a base-256 value past the integer range" },
  ["nil-uid.tar"] = { "file 664 14 1365454838 0:0 P1050238.JPG.log [44,44,POWERON?]" },
  ["pax-bad-hdr-file.tar"] = { "tar: malformed pax record" },
  -- Go refuses the time `999xxx9324.4`. Here the header's stands.
  ["pax-bad-mtime-file.tar"] = { "file 640 684 1442282516 319973:5000 foo [iRFmWghs3CK9/2HSvRja...(684)]" },
  -- Go lets one header name every entry.
  ["pax-global-records.tar"] = { "tar: a pax global header gives every entry one path" },
  ["pax-multi-hdrs.tar"] = { "symlink 0 0 0 0:0 bar -> PAX4/PAX4/long-linkpath-name []" },
  ["pax-nil-sparse-data.tar"] = { "other 0 1512 0 0:0 GNUSparseFile.0/sparse.db [1\\n0\\n1000\\n???????????...(1512)]" },
  ["pax-nil-sparse-hole.tar"] = { "other 0 512 0 0:0 GNUSparseFile.0/sparse.db [1\\n1000\\n0\\n???????????...(512)]" },
  ["pax-nul-path.tar"] = { "tar: NUL byte inside a pax path" },
  ["pax-nul-xattrs.tar"] = { "tar: malformed pax record" },
  ["pax-path-hdr.tar"] = { "tar: the archive ends between an entry's headers" },
  ["pax-pos-size-file.tar"] = { "file 640 999 1442282516 319973:5000 foo [iRFmWghs3CK9/2HSvRja...(999)]" },
  ["pax-records.tar"] = { "file 0 0 0 0:0 file []" },
  ["pax-sparse-big.tar.base64"] = { "other 0 3584 0 0:0 GNUSparseFile.0/pax-sparse [6\\n9999999488\\n512\\n199...(3584)]" },
  ["pax.tar"] = {
    "file 664 7 1350244992 1000:1000 a/123456789101112131...(194) [shaner\\n]",
    "symlink 777 0 1350266320 1000:1000 a/b -> 12345678910111213141...(192) []",
  },
  ["sparse-formats.tar"] = {
    "other 644 95 1392395740 1000:1000 sparse-gnu [GoGoGoGoGoGoGoGoGoGo...(95)]",
    "other 644 95 1392342187 1000:1000 sparse-posix-0.0 [GoGoGoGoGoGoGoGoGoGo...(95)]",
    "other 644 95 1392340456 1000:1000 ./GNUSparseFile.1234/sparse-posix-0.1 [GoGoGoGoGoGoGoGoGoGo...(95)]",
    "other 644 1119 1392337404 1000:1000 ./GNUSparseFile.1234/sparse-posix-1.0 [95\\n1\\n1\\n3\\n1\\n5\\n1\\n7\\n1\\n9...(1119)]",
    "file 644 4 1392398319 1000:1000 end [end\\n]",
  },
  ["star.tar"] = {
    "file 640 5 1244592783 73025:5000 small.txt [Kilts]",
    "file 640 11 1244592783 73025:5000 small2.txt [Google.com\\n]",
  },
  ["trailing-slash.tar"] = { "dir 0 0 0 0:0 123456789/123456789/...(300) []" },
  ["ustar-file-devs.tar"] = { "file 644 0 0 0:0 file []" },
  ["ustar-file-reg.tar"] = { "file 640 684 1442282516 319973:5000 foo [iRFmWghs3CK9/2HSvRja...(684)]" },
  ["ustar.tar"] = { "file 644 6 1360135598 501:20 longname/longname/lo...(143) [hello\\n]" },
  ["v7.tar"] = {
    "file 444 5 1244593104 73025:5000 small.txt [Kilts]",
    "file 444 11 1244593104 73025:5000 small2.txt [Google.com\\n]",
  },
  ["writer-big-long.tar.base64"] = {
    "file 644 17179869184 1399583047 1000:1000 longname/longname/lo...(144) [tar: truncated archive]",
    "tar: cannot skip to the next entry: stream: skip past the end of the data",
  },
  ["writer-big.tar"] = {
    "file 640 17179869184 1254699560 73025:5000 tmp/16gig.txt [tar: truncated archive]",
    "tar: cannot skip to the next entry: stream: skip past the end of the data",
  },
  ["writer.tar"] = {
    "file 640 5 1246508266 73025:5000 small.txt [Kilts]",
    "file 640 11 1245217492 73025:5000 small2.txt [Google.com\\n]",
    "symlink 777 0 1314603082 1000:1000 link.txt -> small.txt []",
  },
  ["xattrs.tar"] = {
    "file 644 5 1386065770 1000:10 small.txt [Kilts]",
    "file 644 11 1386065770 1000:10 small2.txt [Google.com\\n]",
  },
}

local function test_the_archives_of_go_are_read_as_go_reads_them()
  local files = assert(Fs.list(DIRECTORY))
  for _, file in ipairs(files) do
    local data = assert(Fs.read(DIRECTORY .. "/" .. file))
    if file:sub(-7) == ".base64" then data = assert(Codec.unbase64_lines(data)) end
    local got, want = table.concat(listing(data), "\n"), table.concat(WANT[file] or {}, "\n")
    assert(got == want, ("%s:\ngot\n%s\nwant\n%s"):format(file, got, want))
  end
  assert(#files == 42, "the archives are there: " .. tostring(#files))
end
