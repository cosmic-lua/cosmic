--- A zip reader over a whole file or an in-memory string, walked
--- through the central directory with positional reads rather than a
--- sequential scan, plus a streaming writer. Store (method 0), deflate
--- (method 8, [`cosmic.compress`]'s "raw" format) and Zstandard (method
--- 93, its "zstd" format) are the methods understood. Zip64 is read and
--- written wherever an archive needs it: on the end-of-central-
--- directory record (more than 65535 entries, or a central directory
--- at or past the 4 GiB mark) and in each entry's extra field (a size
--- or a local header offset at or past 4 GiB).
---
--- Opening an archive reads its directory and no entry's body. It refuses
--- entries that together claim more bytes than lie before the directory, as
--- many entries over one body do, so reading every entry takes work in
--- proportion to the file and to what comes out of it. It refuses an archive
--- whose offsets do not count from the start of the file, as when bytes were put
--- ahead of it later: some readers follow the offsets and others correct them, so
--- they could be made to list different files. [`WriterOptions`]' `offset` writes
--- one that has bytes ahead of it, and `zip -A` can correct one. A symlink's target is
--- read as a walk reaches the entry, and one that cannot be read fails the walk there.

local type Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Compress = require("cosmic.compress")
local Stream = require("cosmic.stream")
local Clock = require("cosmic.clock")
local Time = require("cosmic.time")
local String = require("cosmic.string")

--- The raw compress table, [`cosmic.compress`]'s too, for `crc32`: a body's checksum
--- is no compressor's and the C sum keeps the bytes off the Lua loop.

local sums = require("internal.cosmic.compress")

local record Zip
  --- A zip's entry: a [`Stream.ArchiveEntry`] that also says how its body
  --- is stored. Its `kind` is "file", "dir", "symlink" (an entry whose
  --- external attributes say S_IFLNK, whose body is the target, also
  --- given as `linkpath`), or "other" for a symlink whose body is
  --- encrypted or has a method that is not read; its `mode` comes from the
  --- external attributes of an entry made by a Unix zip tool; and its
  --- `mtime` is the UTC time that an extra field gives (Info-ZIP's,
  --- PKWARE's or NTFS's; a 32-bit one only to 2038). Without one it is the DOS date and time read as UTC, to two
  --- seconds, which most tools write in their local time.
  interface Entry is Stream.ArchiveEntry
    --- As [`Stream.ArchiveEntry.path`].
    path: string
    --- As [`Stream.ArchiveEntry.kind`].
    kind: Stream.EntryKind
    --- As [`Stream.ArchiveEntry.mode`].
    mode: integer
    --- As [`Stream.ArchiveEntry.size`].
    size: integer
    --- As [`Stream.ArchiveEntry.mtime`].
    mtime: integer
    --- As [`Stream.ArchiveEntry.linkpath`].
    linkpath: string
    --- The size of the body as stored, compressed.
    compressed_size: integer
    --- How the body is stored, as the name [`Writer`]'s [`add_file`]
    --- takes, so an entry's method can be handed back to a writer: nil
    --- for a method this reader cannot open. Listing such an entry
    --- works; only its `open` fails. `method_number` says which it was.
    method?: Zip.Method
    --- Zip's number for the method: 0 for stored, 8 for deflated, 93
    --- for Zstandard, any other number for a method `method` leaves nil.
    method_number: integer
    --- Whether the body is encrypted. Such an entry is listed; its `open`
    --- fails. A symlink's target is its body, so an encrypted one is "other".
    encrypted: boolean
    --- The CRC-32 the archive records for the uncompressed body.
    crc32: integer
    --- Where the entry's local file header starts in the file.
    offset: integer
    --- This entry's uncompressed body. Verifies the CRC32 as it reads
    --- the last byte, failing there on a mismatch, and fails as soon
    --- as the body runs past its recorded size. Fails once the
    --- Reader it came from is closed.
    open: function(Entry): (Stream.Reader) | (nil, Failure)
  end

  --- How [`Reader`]'s `entry` matches a path.
  record LookupOptions
    --- Match whatever the case of the path's ASCII letters.
    ignore_case?: boolean
  end

  interface Reader is Stream.ArchiveReader
    --- Every entry, in central directory order: built on the first
    --- call, which must come before `close`, and kept for later ones.
    --- Nil and a Failure, as `next` returns, when the reader is closed first
    --- or the target of any symlink cannot be read.
    entries: function(Reader): ({Entry}) | (nil, Failure)
    --- The next entry in central directory order, read straight off
    --- the directory, so walking an archive of any size holds one
    --- entry at a time; `false` after the last. A Failure, such as a
    --- symlink's target that cannot be read, is final: every later call
    --- returns it. Independent of `entries`.
    next: function(Reader): (Entry | false) | (nil, Failure)
    --- The entry whose path is `path`, from the list `entries` builds, so
    --- the same rules hold: the first call must come before `close`.
    --- The first in directory order where an archive holds the path twice.
    --- With `ignore_case`, the path matches whatever the case of its ASCII
    --- letters, as a package format's part names do (Open Packaging
    --- Conventions: a spreadsheet's, a document's), and the first of the
    --- entries that match stands. Nil and a Failure when the archive holds no
    --- such entry, or as `entries` returns.
    entry: function(Reader, path: string, opts?: LookupOptions): (Entry) | (nil, Failure)
    --- Releases the file the archive is read from, if it has one; no
    --- entry can be opened afterward.
    close: function(Reader): (true) | (nil, Failure)
  end

  --- How [`add_file`] stores an entry's bytes: "deflate" compresses them
  --- (zip's method 8), "zstd" compresses them as Zstandard (method 93,
  --- which needs a reader of APPNOTE 6.3.7 or later), "store" keeps them
  --- as they are (method 0).
  type Method = Stream.EntryMethod

  --- What [`Writer`] may be told about an entry: [`Stream.EntryOptions`],
  --- whose `method` a zip is the one to read.
  type EntryOptions = Stream.EntryOptions

  record WriterOptions
    --- Every entry's timestamp becomes 1980-01-01 00:00:00, with no
    --- extra field, so the same tree zips to the same bytes.
    deterministic?: boolean
    --- How many bytes precede this zip in the file it is written into
    --- (an executable it is appended to, say): every offset the zip
    --- records counts from the start of that file. 0 by default.
    offset?: integer
  end

  --- Once any call fails, the underlying Stream.Writer is aborted and every
  --- later call, `close` included, returns that failure. A call after
  --- `close` fails too.
  interface Writer is Stream.ArchiveWriter
    --- Adds a file at `path` with `data` as its body; returns `true`,
    --- or nil and a Failure. Refuses a path ending in `/`, which zip reads as a directory.
    --- A [`Stream.Reader`] body is read in chunks through the deflater
    --- and a running CRC32, so memory stays bounded however long it
    --- is: its sizes and CRC32 follow the data in a data descriptor
    --- (general-purpose bit 3) rather than the local header, so the
    --- output needs no seeking. Without `opts.size`, a streamed entry
    --- fails once it, or its compressed form, reaches 4 GiB; with
    --- `opts.size` of 2 GiB or more, it is written as zip64. The
    --- reader is read to its end but not closed.
    add_file: function(self: Writer, path: string, data: Codec.Bytes | Stream.Reader, opts?: EntryOptions): (true) | (nil, Failure)
    --- Adds a directory entry at `path`, to which a trailing `/` is
    --- added if missing. Returns `true`, or nil and a Failure.
    add_dir: function(self: Writer, path: string, opts?: EntryOptions): (true) | (nil, Failure)
    --- Adds a symbolic link at `path` pointing at `target`, as Info-ZIP
    --- does: an entry whose external attributes say S_IFLNK and whose
    --- stored body is the target, which [`Reader`] returns as a
    --- "symlink" with `linkpath`. Returns `true`, or nil and a
    --- Failure. Refuses what a reader would refuse the archive for:
    --- a target longer than 4096 bytes or holding a NUL byte, and a
    --- path ending in `/`.
    add_symlink: function(self: Writer, path: string, target: string, opts?: EntryOptions): (true) | (nil, Failure)
    --- A file at `path` whose body is what is written to the
    --- [`Stream.Writer`] it returns, compressed as it comes, as
    --- [`add_file`] writes a [`Stream.Reader`] body: for a body made a
    --- piece at a time, such as a document [`cosmic.xml`] writes, which
    --- is then never held whole. Closing it ends the entry; until then
    --- the archive takes no other entry and does not close, and aborting
    --- it abandons the archive, whose bytes are written already, so the
    --- archive's `close` then fails. Closing the archive while the entry's
    --- body is open is refused without failing the archive. A body that fails, by its
    --- encoder or the underlying Writer, fails the archive. `opts.size`,
    --- when given, is what the body must come to, as for [`add_file`]: a
    --- size of 2 GiB or more is written zip64, and a body without one
    --- fails at 4 GiB. Nil and a Failure where [`add_file`] refuses the path or
    --- the method, or where the archive has failed or closed or another
    --- body is still open.
    file_writer: function(self: Writer, path: string, opts?: EntryOptions): (Stream.Writer) | (nil, Failure)
    --- Writes the central directory and closes the underlying
    --- Stream.Writer, committing it. Returns `true`, or nil and a Failure.
    close: function(self: Writer): (true) | (nil, Failure)
    --- Abandons the archive: aborts the underlying Stream.Writer.
    abort: function(self: Writer): (true) | (nil, Failure)
  end
end

-- A Reader or Writer here is made as cosmic/stream.tl's "How an object of
-- this module is made" says: a record of its own per kind, implementing
-- the public interface it is returned as, with its methods on that record
-- and its state in fields. The one exception is an entry's `open`, which
-- needs the file the reader reads: it is a closure of that reader, shared
-- by all its entries through their metatable, so that an entry stays the
-- one table of the fields its public record declares.

local chunk_size <const> = 1 << 16
local LFH_SIG <const> = "PK\3\4"
local CDFH_SIG <const> = "PK\1\2"
local EOCD_SIG <const> = "PK\5\6"
local Z64_EOCD_SIG <const> = "PK\6\6"
local Z64_LOC_SIG <const> = "PK\6\7"
local U32_MAX <const> = 0xFFFFFFFF
local DESCRIPTOR_SIG <const> = "PK\7\8"
--- General-purpose bit 3: the CRC32 and sizes follow the data.
local FLAG_DESCRIPTOR <const> = 8
--- A streamed entry of at least this many bytes (as `opts.size` says)
--- is written as zip64 from its local header on.
local STREAM_ZIP64_AT <const> = 1 << 31
--- Zip's compression method number for Zstandard.
local ZSTD <const> = 93
--- The [`Zip.Method`] name of each zip method number this reader opens.
local METHOD_NAMES: {integer:Zip.Method} = { [0] = "store", [8] = "deflate", [ZSTD] = "zstd" }
--- The zip method number of each [`Zip.Method`] name.
local METHOD_NUMBERS: mut {string:integer} = {}
for number, name in pairs(METHOD_NAMES) do
  METHOD_NUMBERS[name] = number
end
--- The "version needed to extract" of a Zstandard entry, 6.3: the value
--- libzip, Python's zipfile and Info-ZIP give method 93. An entry that
--- needs both this and zip64 says the larger.
local VERSION_ZSTD <const> = 63
--- The "version needed to extract" of a zip64 entry, 4.5.
local VERSION_ZIP64 <const> = 45
local VERSION_DEFAULT <const> = 20
--- The longest symlink target read out of an entry body.
local LINK_LIMIT <const> = 4096
--- The longest compressed body of a symlink: the longest target, and more
--- than any method adds to one it cannot shrink.
local LINK_BODY_LIMIT <const> = LINK_LIMIT + 1024

--- What a function of this module returns when it refuses what it
--- read or was asked: nil and a Failure of `why` under the module's
--- name. A failure it met (a read's, a write's) is passed on as it is.
local refuse <const> = Failure.refuser("zip")

------------------------------------------------------------------
-- DOS date/time, Unix epoch seconds; no timezone -- both sides are UTC
------------------------------------------------------------------

local NS_PER_SECOND <const> = Clock.seconds(1)
--- 1980-01-01T00:00:00Z and 2107-12-31T23:59:59Z, the first and last
--- moments a DOS date holds: its year is seven bits from 1980.
local DOS_FIRST <const> = 315532800
local DOS_LAST <const> = 4354819199

--- The DOS date last asked about, and its midnight in Unix epoch seconds:
--- the entries of one archive mostly share a date, and the calendar need
--- not be asked about it again for each.
local record LastDay
  mut date: integer
  mut midnight: integer
end

local last_dos: LastDay = { date = -1, midnight = 0 }

--- A DOS date and time as Unix epoch seconds. A field its bits can
--- spell but no clock or calendar has is clamped to the nearest it
--- could be: month 13 to December, hour 24 to 23, a second of 60 to 59,
--- and a day past its month's end (February 31) to the month's last.
local function dos_to_unix(date: integer, clock: integer): integer
  if date ~= last_dos.date then
    local c: Time.Wall = {
      year = ((date >> 9) & 0x7F) + 1980,
      month = math.min(math.max((date >> 5) & 0x0F, 1), 12),
      day = math.max(date & 0x1F, 1),
      hour = 0, minute = 0, second = 0, ns = 0,
    }
    local ns, _ = Time.from_civil(c)
    -- Only a day past the month's end can be refused now.
    while ns == nil do
      c.day = c.day - 1
      ns, _ = Time.from_civil(c)
    end
    last_dos.date, last_dos.midnight = date, assert(ns) // NS_PER_SECOND
  end
  return last_dos.midnight + math.min((clock >> 11) & 0x1F, 23) * 3600 +
    math.min((clock >> 5) & 0x3F, 59) * 60 + math.min((clock & 0x1F) * 2, 59)
end

--- The ids of the extra fields that hold a UTC time: Info-ZIP's "extended
--- timestamp" and the "Unix" field before it, PKWARE's "UNIX", which starts
--- as that one does, and NTFS's.
local EXTENDED_TIME <const> = 0x5455
local UNIX_TIMES <const> = 0x5855
local PKWARE_UNIX <const> = 0x000D
local NTFS_TIMES <const> = 0x000A
--- The seconds from 1601-01-01, where an NTFS time starts, to 1970-01-01.
local NTFS_EPOCH <const> = 11644473600

--- The modification time that a field of a central directory entry's extra
--- field gives, in Unix epoch seconds: `size` bytes of `extra` at `at`, of
--- kind `id`. Nil for a field of another kind, one cut short, and a time that
--- is not set or that is past the last a DOS date holds. Nil also for a 32-bit
--- time with its top bit set, which some tools mean as one before 1970 and
--- others as one after 2038: the DOS date stands instead.
local function utc_time(extra: string, id: integer, at: integer, size: integer): integer?
  if id == EXTENDED_TIME and size >= 5 and (extra:byte(at)! & 1) == 1 then
    local epoch = string.unpack("<i4", extra, at + 1)
    if epoch >= 0 then return epoch end
  elseif (id == UNIX_TIMES or id == PKWARE_UNIX) and size >= 8 then
    local epoch = string.unpack("<i4", extra, at + 4) -- after the time of the last access
    if epoch >= 0 then return epoch end
  elseif id == NTFS_TIMES and size >= 32 then
    -- Four bytes that are reserved, then attributes, of which tag 1 is the
    -- times. 7-Zip, WinRAR and WinZip write that one first, and alone.
    local tag, length, ticks = string.unpack("<I2I2i8", extra, at + 4)
    if tag ~= 1 or length < 24 or ticks <= 0 then return nil end
    local epoch = ticks // 10000000 - NTFS_EPOCH
    if epoch <= DOS_LAST then return epoch end
  end
  return nil
end

--- The first UTC modification time in a central directory entry's extra
--- field, or nil.
local function extra_time(extra: string): integer?
  local at = 1
  while at + 3 <= #extra do
    local id, size = string.unpack("<I2I2", extra, at)
    if size > #extra - at - 3 then return nil end
    local found = utc_time(extra, id, at + 4, size)
    if found ~= nil then return found end
    at = at + 4 + size
  end
  return nil
end

--- The DOS date [`unix_to_dos`] made last, and its midnight: the entries written to an archive mostly share a date too.
local last_unix: LastDay = { date = 0, midnight = 0 }

--- Unix epoch seconds as a DOS date and time, to two seconds: a moment
--- before 1980 or after 2107, which a DOS date cannot hold, becomes the
--- nearer end of that range.
local function unix_to_dos(epoch: integer): integer, integer
  local held = math.min(math.max(epoch, DOS_FIRST), DOS_LAST)
  local second = held - last_unix.midnight
  if second < 0 or second >= 86400 then
    second = held % 86400
    local c = Time.civil(held * NS_PER_SECOND)
    last_unix.date, last_unix.midnight = ((c.year - 1980) << 9) | (c.month << 5) | c.day, held - second
  end
  return last_unix.date, ((second // 3600) << 11) | (((second % 3600) // 60) << 5) | ((second % 60) // 2)
end

--- The refusal of `text`, which `what` names, when it holds a NUL byte:
--- every system call would take it as the end of the string and never
--- see the rest. "" when it holds none. With `first` and `last`, only
--- those positions of `text` are searched, so a name need not be cut
--- out of the buffer it lies in to be checked.
local function nul_refusal(text: string, what: string, first?: integer, last?: integer): string
  local nul = text:find("\0", first or 1, true)
  if nul == nil or (last ~= nil and nul > last) then return "" end
  return "zip: NUL byte " .. what
end

------------------------------------------------------------------
-- reading
------------------------------------------------------------------

--- The end-of-central-directory record's offset: the last signature in the
--- file's last 64 KiB. Readers disagree about which record stands where its
--- comment runs past the end of the file, and where an earlier record's
--- comment covers it and runs exactly to that end, so both are refused.
local function find_eocd(bytes: Fs.Positional): (integer) | (nil, Failure)
  local size = bytes.size
  local window = if size < 65557 then size else 65557 end
  local start = size - window
  local chunk, trouble = bytes.read_at(start, window)
  if chunk == nil then return nil, trouble end
  local last: integer?
  local covered = false
  local stop = 0
  local from = 1
  while true do
    local i = chunk:find(EOCD_SIG, from, true)
    if i == nil or i > #chunk - 21 then break end
    covered = covered or stop == #chunk
    last, stop = i, i + 21 + string.unpack("<I2", chunk, i + 20)
    from = i + 1
  end
  if last == nil then return refuse("end of central directory record not found") end
  if covered then
    return refuse("the archive's comment holds another end of central directory record")
  end
  if stop > #chunk then
    return refuse("the end of central directory record's comment is cut short")
  end
  return start + last - 1
end

--- `usize`, `csize` and `local_offset` from a central directory
--- entry's extra field, replaced by the zip64 (id 1) extra field's
--- 8-byte values wherever the 32-bit field was the 0xFFFFFFFF sentinel.
local function apply_zip64_extra(extra: string, usize: integer, csize: integer,
                                 local_offset: integer): integer, integer, integer
  local at = 1
  while at + 3 <= #extra do
    local id, sz = string.unpack("<I2I2", extra, at)
    if id == 1 then
      local data = extra:sub(at + 4, at + 4 + sz - 1)
      local p = 1
      if usize == U32_MAX and p + 7 <= #data then
        usize = string.unpack("<I8", data, p)
        p = p + 8
      end
      if csize == U32_MAX and p + 7 <= #data then
        csize = string.unpack("<I8", data, p)
        p = p + 8
      end
      if local_offset == U32_MAX and p + 7 <= #data then
        local_offset = string.unpack("<I8", data, p)
        p = p + 8
      end
      return usize, csize, local_offset
    end
    at = at + 4 + sz
  end
  return usize, csize, local_offset
end

--- A Reader over `left` bytes at `pos` in the file, read through
--- `bytes` in chunks -- so an entry can be opened directly, at any
--- offset, without walking whatever came before it. `held`, when set,
--- is the start of those bytes, already read along with the local
--- header. Its methods live on a shared metatable.
local class SpanReader is Stream.Reader
  bytes: Fs.Positional
  mut pos: integer
  mut left: integer
  mut held?: string
  --- The failure every read returns after the first, its kind kept.
  mut failed?: Failure

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    local left = self.left
    if left <= 0 then return false end
    local want = max_bytes or chunk_size
    if want > left then want = left end
    local chunk: string
    local held = self.held
    if held ~= nil then
      if want >= #held then
        chunk, self.held = held, nil
      else
        chunk, self.held = held:sub(1, want), held:sub(want + 1)
      end
    else
      local got, trouble = self.bytes.read_at(self.pos, want)
      if got == nil then
        self.failed = trouble
        return nil, trouble
      end
      if #got == 0 then
        local why = Failure.new("zip: entry body runs past the end of the file")
        self.failed = why
        return nil, why
      end
      chunk = got
    end
    self.pos = self.pos + #chunk
    self.left = left - #chunk
    return chunk
  end

  function close(self): (true) | (nil, Failure)
    self.left = 0
    self.held = nil
    return true
  end
end

--- Wraps `inner`, accumulating a CRC32 as it is read and comparing it
--- against `crc` at end of file; fails the moment more than `size`
--- bytes arrive, so a body lying about its size is never expanded
--- much past it.
local class CheckedReader is Stream.Reader
  inner: Stream.Reader
  crc: integer
  size: integer
  mut seen: integer
  mut state?: integer
  --- The failure every read returns after the first, its kind kept.
  mut failed?: Failure

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    local chunk, trouble = self.inner:read(max_bytes)
    if chunk == nil then
      self.failed = trouble
      return nil, trouble
    end
    if chunk == false then
      local why: string
      if self.seen ~= self.size then
        why = "zip: size mismatch: " .. String.counted(self.seen, "byte") .. ", recorded " ..
          String.counted(self.size, "byte")
      elseif (self.state or 0) ~= self.crc then
        why = "zip: crc32 mismatch"
      else
        return false
      end
      local failure = Failure.new(why)
      self.failed = failure
      return nil, failure
    end
    local seen = self.seen + #chunk
    self.seen = seen
    if seen > self.size then
      local failure = Failure.new("zip: entry is larger than its recorded size of " .. String.counted(self.size, "byte"))
      self.failed = failure
      return nil, failure
    end
    self.state = sums.crc32(chunk, self.state)
    return chunk
  end

  function close(self): (true) | (nil, Failure)
    return self.inner:close()
  end
end

--- How much of a small entry's body is read in the same read as its
--- local header, on the guess that its local extra field is no longer
--- than this plus its central one.
local EXTRA_SLACK <const> = 64
--- The largest compressed body read along with its local header.
local HELD_LIMIT <const> = 1 << 16

--- An entry's `open`, through `bytes`: seeks past its local header
--- (whose extra field length can differ from the central
--- directory's) to its compressed body, decompresses it when needed,
--- and checks its CRC32. Every field it needs is on the entry itself,
--- so one of these serves a whole reader. A small body comes in the
--- same read as the header.
local function open_entry(bytes: Fs.Positional, e: Zip.Entry): (Stream.Reader) | (nil, Failure)
  if e.encrypted then return refuse("the entry is encrypted") end
  local csize = e.compressed_size
  local guess = 30
  if csize <= HELD_LIMIT then guess = 30 + #e.path + EXTRA_SLACK + csize end
  local header, trouble = bytes.read_at(e.offset, guess)
  if header == nil then return nil, trouble end
  if #header < 30 or header:sub(1, 4) ~= LFH_SIG then return refuse("bad local file header") end
  local name_len, extra_len = string.unpack("<I2I2", header, 27)
  local skip = 30 + name_len + extra_len
  local held: string?
  if #header > skip then
    held = header:sub(skip + 1, skip + csize)
    if held == "" then held = nil end
  end
  local raw: SpanReader = {
    bytes = bytes, pos = e.offset + skip, left = csize, held = held, failed = nil, skip = nil,
  }
  local body: Stream.Reader
  local method = e.method_number
  if method == 0 then
    body = raw
  elseif method == 8 then
    local inflater, itrouble = Compress.decoder("raw")
    if inflater == nil then return nil, itrouble end
    body = Stream.transform(raw, inflater)
  elseif method == ZSTD then
    -- The decoder keeps its default 128 MiB window. A declared window
    -- is only address space until decoded bytes fill it, and those are
    -- bounded by the entry's recorded size through CheckedReader. A
    -- limit derived from that size would refuse cosmic's own encoder
    -- output, which declares a 2 MiB window even for an empty entry.
    local decoder, dtrouble = Compress.decoder("zstd")
    if decoder == nil then return nil, dtrouble end
    body = Stream.transform(raw, decoder)
  else
    return refuse("unsupported compression method " .. tostring(method))
  end
  local checked: CheckedReader = {
    inner = body, crc = e.crc32, size = e.size, seen = 0, state = nil, failed = nil, skip = nil,
  }
  return checked
end

local S_IFMT <const> = 0xF000
local S_IFDIR <const> = 0x4000
local S_IFREG <const> = 0x8000
local S_IFLNK <const> = 0xA000

--- How much of the central directory is read at a time.
local CD_WINDOW <const> = 1 << 16

--- An entry of the central directory, which opens through the reader's
--- `bytes`.
local class ReadEntry is Zip.Entry
  --- How the reader that listed it reads the file.
  bytes: Fs.Positional

  function open(self): (Stream.Reader) | (nil, Failure)
    return open_entry(self.bytes, self)
  end
end

--- A position in the central directory, which is read `CD_WINDOW`
--- bytes at a time rather than all at once.
local record Cursor
  bytes: Fs.Positional
  --- The window, and the index in it of the next unread byte.
  mut buf: string
  mut at: integer
  --- The file offsets just past the window, and just past the
  --- central directory.
  mut fill: integer
  limit: integer
  --- Where the central directory starts, before which every entry's
  --- local header and body lie.
  start: integer
  --- What the entries so far take up there, at the least.
  mut bodies: integer
end

local function cursor(bytes: Fs.Positional, cd_offset: integer, cd_size: integer): Cursor
  return {
    bytes = bytes, buf = "", at = 1, fill = cd_offset, limit = cd_offset + cd_size, start = cd_offset,
    bodies = 0,
  }
end

--- Makes sure the window holds at least `n` unread bytes.
local function need(c: Cursor, n: integer): (true) | (nil, Failure)
  local avail = #c.buf - c.at + 1
  if avail >= n then return true end
  local want = n - avail
  if want < CD_WINDOW then want = CD_WINDOW end
  local left = c.limit - c.fill
  if want > left then want = left end
  if avail + want < n then return nil, Failure.new("zip: malformed central directory") end
  local chunk, trouble = c.bytes.read_at(c.fill, want)
  if chunk == nil then return nil, trouble end
  if #chunk ~= want then return nil, Failure.new("zip: truncated central directory") end
  c.buf = if avail > 0 then (c.buf:sub(c.at) .. chunk) else chunk end
  c.at = 1
  c.fill = c.fill + want
  return true
end

--- A central directory file header's fixed part, after its signature.
local CDFH_FIELDS <const> = "<I2I2I2I2I2I2I4I4I4I2I2I2I2I2I4I4"

--- An entry that was only checked, and has no body to open.
local class CheckedEntry is Zip.Entry
  function open(self): (Stream.Reader) | (nil, Failure)
    return refuse("the entry was only checked, and has no body to open")
  end
end

--- What [`next_record`] returns for an entry it was asked only to check.
local CHECKED: CheckedEntry = {
  path = "", kind = "file", linkpath = "", mode = 0, size = 0, mtime = 0, compressed_size = 0,
  method = "store", method_number = 0, encrypted = false, crc32 = 0, offset = 0,
}

--- The central directory's next entry, false at its end, or nil and a
--- Failure. A symlink's `linkpath` is left "": its target is its body,
--- which [`with_target`] reads. With `bare`, the entry is only checked,
--- and `CHECKED` returned in its place.
local function next_record(c: Cursor, bare?: boolean):
    (Zip.Entry | false) | (nil, Failure)
  if c.at > #c.buf and c.fill >= c.limit then return false end
  local ok, trouble = need(c, 46)
  if not ok then return nil, trouble end
  local buf, at = c.buf, c.at
  if buf:sub(at, at + 3) ~= CDFH_SIG then return refuse("malformed central directory") end
  local made_by, _version, flags, method, mtime_dos, mdate_dos, crc, csize, usize,
    name_len, extra_len, comment_len, _disk, _internal, ext_attrs, local_offset =
    string.unpack(CDFH_FIELDS, buf, at + 4)
  local whole = 46 + name_len + extra_len + comment_len
  local whole_ok, whole_trouble = need(c, whole)
  if not whole_ok then return nil, whole_trouble end
  buf, at = c.buf, c.at
  c.at = at + whole
  local name_start = at + 46
  local name_end = name_start + name_len - 1
  local refusal = nul_refusal(buf, "in an entry name", name_start, name_end)
  if refusal ~= "" then return nil, Failure.new(refusal) end
  local mode = 0
  local unix_type = 0
  if (made_by >> 8) == 3 then -- made by a Unix tool
    mode = (ext_attrs >> 16) & 0xFFF
    unix_type = (ext_attrs >> 16) & S_IFMT
  end
  local kind: Stream.EntryKind = "file"
  if (name_len > 0 and buf:byte(name_end) == 47) or unix_type == S_IFDIR then -- '/'
    kind = "dir"
  elseif unix_type == S_IFLNK then
    kind = if (flags & 1) == 0 and METHOD_NAMES[method] ~= nil then "symlink" else "other" end
  end
  -- [`open_reader`]'s first pass checks this too, so an entry with a zip64
  -- value no Lua integer holds (2^63 or more reads negative) is refused
  -- there rather than listed with a negative size.
  if extra_len > 0 and (usize == U32_MAX or csize == U32_MAX or local_offset == U32_MAX) then
    local extra = buf:sub(name_end + 1, name_end + extra_len)
    usize, csize, local_offset = apply_zip64_extra(extra, usize, csize, local_offset)
    if usize < 0 or csize < 0 or local_offset < 0 then
      return refuse("a zip64 extra field's size or offset is past 2^63")
    end
  end
  -- An entry's local header (30 bytes at least) and compressed body lie
  -- before the central directory: APPNOTE 4.3.6 puts every local
  -- header, body and data descriptor ahead of it and the zip64 end
  -- records after it, and [`open_reader`] has already found it inside the
  -- file. An entry that does not fit there is refused on
  -- [`open_reader`]'s first pass, rather than listed and failing only when
  -- opened (through [`Zip.open`], an offset near 2^63 fails as pread's
  -- bare "Invalid argument"). Written as subtractions, which cannot
  -- overflow for values already known not to be negative.
  local cd_offset = c.start
  if local_offset > cd_offset - 30 or csize > cd_offset - 30 - local_offset then
    return refuse("entry " .. buf:sub(name_start, name_end) .. " (offset " ..
        tostring(local_offset) .. ", " .. String.counted(csize, "compressed byte") .. ") runs past " ..
        "the start of the central directory at " .. tostring(cd_offset))
  end
  -- Entries that share a body would each be read in full, so a small file
  -- could ask for any amount of work. Those that lie apart fit together
  -- before the central directory, so the work of reading every entry is held
  -- to the size of the file. Neither term passes `cd_offset`, so the sum
  -- cannot overflow.
  c.bodies = c.bodies + 30 + csize
  if c.bodies > cd_offset then
    return refuse("entries overlap: up to " .. buf:sub(name_start, name_end) .. ", they take more than the " ..
        String.counted(cd_offset, "byte") .. " before the central directory")
  end
  if kind == "symlink" then
    if usize > LINK_LIMIT then
      return refuse("symlink " .. buf:sub(name_start, name_end) .. " has a " .. tostring(usize) .. "-byte target")
    end
    if csize > LINK_BODY_LIMIT then
      return refuse("symlink " .. buf:sub(name_start, name_end) .. " has a " .. tostring(csize) ..
          "-byte compressed target")
    end
  end
  if bare == true then return CHECKED end
  local mtime: integer? = nil
  if extra_len > 0 then mtime = extra_time(buf:sub(name_end + 1, name_end + extra_len)) end
  local entry: ReadEntry = {
    path = buf:sub(name_start, name_end),
    kind = kind,
    size = usize,
    compressed_size = csize,
    method = METHOD_NAMES[method],
    method_number = method,
    encrypted = (flags & 1) ~= 0,
    crc32 = crc,
    mode = mode,
    mtime = mtime or dos_to_unix(mdate_dos, mtime_dos),
    linkpath = "",
    offset = local_offset,
    bytes = c.bytes,
  }
  return entry
end

--- A symlink entry's target: its body, which [`next_record`] has held to
--- a small size.
local function read_link(entry: Zip.Entry): (string) | (nil, Failure)
  local body, trouble = entry:open()
  if body == nil then return nil, trouble end
  local target, rtrouble = Stream.read_all(body)
  if target == nil then return nil, Failure.within(rtrouble, entry.path) end
  local refusal = nul_refusal(target, "in the target of symlink " .. entry.path)
  if refusal ~= "" then return nil, Failure.new(refusal) end
  return target
end

--- The central directory's next entry, as [`next_record`] returns it, with
--- a symlink's target read into its `linkpath`.
local function with_target(c: Cursor): (Zip.Entry | false) | (nil, Failure)
  local entry, etrouble = next_record(c)
  if entry == nil then return nil, etrouble end
  if entry ~= false and entry.kind == "symlink" then
    local target, ltrouble = read_link(entry)
    if target == nil then return nil, ltrouble end
    if entry is ReadEntry then
      local whole: ReadEntry = {
        path = entry.path, kind = entry.kind, mode = entry.mode, size = entry.size, mtime = entry.mtime,
        linkpath = target, compressed_size = entry.compressed_size, method = entry.method,
        method_number = entry.method_number, encrypted = entry.encrypted, crc32 = entry.crc32, offset = entry.offset,
        bytes = entry.bytes,
      }
      return whole
    end
  end
  return entry
end

--- What [`Zip.open`] and [`Zip.open_string`] return.
local class EntryReader is Zip.Reader
  bytes: Fs.Positional
  --- What `close` calls, once: it releases the file `bytes` reads.
  closer: function(): (true) | (nil, Failure)
  cd_offset: integer
  cd_size: integer
  --- Where `next` is in the directory.
  walk: Cursor
  --- The failure every `next` returns after the first.
  mut failed?: Failure
  --- What `entries` has built, once it has.
  mut listed?: {Zip.Entry}
  --- `listed` by path, once `entry` has looked one up.
  mut by_path?: {string: Zip.Entry}
  --- `listed` by path with its ASCII letters lowercased, once `entry` has
  --- looked one up so.
  mut by_folded?: {string: Zip.Entry}
  mut closed: boolean

  function next(self): (Zip.Entry | false) | (nil, Failure)
    if self.closed then return refuse("the reader is closed") end
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    local entry, etrouble = with_target(self.walk)
    if entry == nil then
      self.failed = etrouble
      return nil, etrouble
    end
    return entry
  end

  function entries(self): ({Zip.Entry}) | (nil, Failure)
    local listed = self.listed
    if listed ~= nil then return listed end
    local all: mut {Zip.Entry} = {}
    local c = cursor(self.bytes, self.cd_offset, self.cd_size)
    while true do
      local entry, etrouble = with_target(c)
      -- Only a complete list is kept: one cut short by a closed
      -- reader is refused, here and on every later call.
      if entry == nil then return nil, etrouble end
      if entry == false then break end
      all[#all + 1] = entry
    end
    self.listed = all
    return all
  end

  function entry(self, path: string, opts?: Zip.LookupOptions): (Zip.Entry) | (nil, Failure)
    local fold = opts ~= nil and opts.ignore_case == true
    local index = if fold then self.by_folded else self.by_path end
    if index == nil then
      local all, trouble = self:entries()
      if all == nil then return nil, trouble end
      local made: mut {string: Zip.Entry} = {}
      for _, e in ipairs(all) do
        local key = if fold then e.path:lower() else e.path end
        if made[key] == nil then made[key] = e end
      end
      if fold then self.by_folded = made else self.by_path = made end
      index = made
    end
    local found = index[if fold then path:lower() else path end]
    if found == nil then
      return refuse("no entry " .. string.format("%q", path) .. (if fold then " in any case" else "" end))
    end
    return found
  end

  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    return self.closer()
  end
end

local function open_reader(bytes: Fs.Positional, closer: function(): (true) | (nil, Failure)):
    (Zip.Reader) | (nil, Failure)
  local eocd_off, trouble = find_eocd(bytes)
  if eocd_off == nil then return nil, trouble end
  local fixed, ftrouble = bytes.read_at(eocd_off, 22)
  if fixed == nil then return nil, ftrouble end
  local total, cd_size, cd_offset = string.unpack("<I2I4I4", fixed, 11)
  -- The central directory must end before whichever end record
  -- follows it.
  local cd_limit = eocd_off
  if eocd_off >= 20 then
    local loc, loc_trouble = bytes.read_at(eocd_off - 20, 20)
    if loc == nil then return nil, loc_trouble end
    if #loc == 20 and loc:sub(1, 4) == Z64_LOC_SIG then
      local z64_off = string.unpack("<I8", loc, 9)
      if z64_off < 0 or z64_off > eocd_off - 20 - 56 then
        return refuse("zip64 end of central directory lies outside the file")
      end
      local rec, rec_trouble = bytes.read_at(z64_off, 56)
      if rec == nil then return nil, rec_trouble end
      if #rec ~= 56 or rec:sub(1, 4) ~= Z64_EOCD_SIG then
        return refuse("bad zip64 end of central directory record")
      end
      total, cd_size, cd_offset = string.unpack("<I8I8I8", rec, 33)
      cd_limit = z64_off
    end
  end
  if cd_offset < 0 or cd_size < 0 or cd_offset > cd_limit or cd_size > cd_limit - cd_offset then
    return refuse("central directory (offset " .. tostring(cd_offset) .. ", " ..
        String.counted(cd_size, "byte") .. ") lies outside the file")
  end
  -- Some readers look for the directory at its stated offset, others at its size ahead of the end record.
  if cd_offset + cd_size ~= cd_limit then
    return refuse("central directory (offset " .. tostring(cd_offset) .. ", " ..
        String.counted(cd_size, "byte") .. ") does not end at its end record, at " .. tostring(cd_limit) ..
        ": where bytes were put ahead of the archive, `zip -A` may correct its offsets")
  end
  if total < 0 or total > cd_size // 46 then
    return refuse(String.counted(total, "entry", "entries") .. " cannot fit a " .. tostring(cd_size) ..
        "-byte central directory")
  end

  -- One pass over the whole directory up front, keeping no entry, so
  -- a malformed one, or a count that disagrees with the end record,
  -- fails here rather than partway through a walk. No body is read: a
  -- symlink's target is, when a walk reaches its entry.
  local count = 0
  local check = cursor(bytes, cd_offset, cd_size)
  while true do
    local entry, etrouble = next_record(check, true)
    if entry == nil then return nil, etrouble end
    if entry == false then break end
    count = count + 1
  end
  if count ~= total then
    return refuse("central directory holds " .. String.counted(count, "entry", "entries") ..
        ", but the end record says " .. tostring(total))
  end

  local zr: EntryReader = {
    bytes = bytes, closer = closer, cd_offset = cd_offset, cd_size = cd_size,
    walk = cursor(bytes, cd_offset, cd_size), failed = nil, listed = nil, by_path = nil, by_folded = nil,
    closed = false,
  }
  return zr
end

--- A reader over the zip file at `path`, walked with positional reads
--- rather than loaded whole into memory. Returns nil and a Failure that
--- names `path` for a file that cannot be opened or read, with its errno,
--- and for one that is no zip or whose central directory is damaged: the
--- whole directory is checked here, a body only as it is read.
function Zip.open(path: string): (Zip.Reader) | (nil, Failure)
  local file, trouble = Fs.open_read(path)
  if file == nil then return nil, trouble end
  -- The length of the file opened, so it is the same file every read
  -- goes to. The reader closes it.
  local st, _, serrno = sys.fstat(file.fd)
  if st == nil then
    local _, _ = file:close()
    return nil, Failure.system(serrno, path)
  end
  -- Once closed, its descriptor may already name some other file: `bytes.close`
  -- ends the reads first.
  local bytes = Fs.positional(file.fd, st.size, path)
  local reader, otrouble = open_reader(bytes, function(): (true) | (nil, Failure)
    bytes.close()
    return file:close()
  end)
  if reader == nil then
    bytes.close()
    local _, _ = file:close()
    return nil, Failure.about(otrouble, path)
  end
  return reader
end

--- A reader over a zip already in memory as `data`. Returns nil and a
--- Failure for bytes that are no zip or whose central directory is damaged,
--- as [`Zip.open`] does.
function Zip.open_string(data: Codec.Bytes): (Zip.Reader) | (nil, Failure)
  local bytes = Fs.positional_string(data)
  local reader, trouble = open_reader(bytes, function(): (true) | (nil, Failure)
    bytes.close()
    return true
  end)
  if reader == nil then return nil, trouble end
  return reader
end

------------------------------------------------------------------
-- writing
------------------------------------------------------------------

--- The "version made by" field: host system 3 (Unix) in the high byte,
--- specification version 2.0 in the low.
local UNIX_MADE_BY <const> = (3 << 8) | 20
local DOS_DIR_ATTR <const> = 0x10

local function zip64_extra(values: {integer}): string
  if #values == 0 then return "" end
  return string.pack("<I2I2" .. string.rep("I8", #values), 1, 8 * #values, table.unpack(values))
end

--- An entry's time, as both of its headers hold it.
local record Stamp
  dos_time: integer
  dos_date: integer
  --- An "extended timestamp" extra field with the time in UTC, or "".
  utc: string
end

--- 1980-01-01 00:00:00, with no extra field.
local NO_TIME: Stamp = { dos_time = 0, dos_date = 0x21, utc = "" }

--- The [`Stamp`] of `mtime`, in Unix epoch seconds: of no time when it is
--- nil or the writer is deterministic. The extra field holds the times that
--- all tools read alike, from 1970 to 2038.
local function stamp_of(self: EntryWriter, mtime?: integer): Stamp
  if mtime == nil or self.deterministic then return NO_TIME end
  local dos_date, dos_time = unix_to_dos(mtime)
  local utc = if mtime >= 0 and mtime <= 0x7FFFFFFF then string.pack("<I2I2I1I4", EXTENDED_TIME, 5, 1, mtime) else "" end
  return { dos_time = dos_time, dos_date = dos_date, utc = utc }
end

--- A local file header. Sizes that do not fit 32 bits become the
--- 0xFFFFFFFF sentinel, with both real sizes in a zip64 extra field
--- (a local header's zip64 field always holds both).
local function local_header(name: string, method: integer, stamp: Stamp,
                            crc: integer, csize: integer, usize: integer, flags?: integer, wide?: boolean): string
  local extra = stamp.utc
  local version = if method == ZSTD then VERSION_ZSTD else VERSION_DEFAULT end
  if wide == true or usize >= U32_MAX or csize >= U32_MAX then
    extra = zip64_extra({ usize, csize }) .. extra
    -- Whenever the field is there, the fields it stands for are the
    -- sentinel (a streamed entry's, which announces zip64 before it
    -- knows either size, included).
    usize, csize, version = U32_MAX, U32_MAX, math.max(version, VERSION_ZIP64)
  end
  return LFH_SIG .. string.pack("<I2I2I2I2I2I4I4I4I2I2", version, flags or 0, method, stamp.dos_time,
    stamp.dos_date, crc, csize, usize, #name, #extra) .. name .. extra
end

--- A central directory header. Each of the uncompressed size, the
--- compressed size and the local header offset that does not fit 32
--- bits becomes the sentinel, with its real value in the zip64 extra
--- field, in that order.
local function central_header(name: string, method: integer, stamp: Stamp,
                              crc: integer, csize: integer, usize: integer, ext_attrs: integer, local_offset: integer,
                              flags?: integer): string
  local wide: mut {integer} = {}
  if usize >= U32_MAX then
    wide[#wide + 1] = usize
    usize = U32_MAX
  end
  if csize >= U32_MAX then
    wide[#wide + 1] = csize
    csize = U32_MAX
  end
  if local_offset >= U32_MAX then
    wide[#wide + 1] = local_offset
    local_offset = U32_MAX
  end
  local extra = zip64_extra(wide) .. stamp.utc
  local version = if method == ZSTD then VERSION_ZSTD else VERSION_DEFAULT end
  if #wide > 0 then version = math.max(version, VERSION_ZIP64) end
  return CDFH_SIG .. string.pack(CDFH_FIELDS, UNIX_MADE_BY, version, flags or 0, method, stamp.dos_time,
    stamp.dos_date, crc, csize, usize, #name, #extra, 0, 0, 0, ext_attrs, local_offset) .. name .. extra
end

--- What an entry's body came to, which its central directory record
--- carries.
local record Written
  mut crc: integer
  mut usize: integer
  mut csize: integer
end

--- The most bytes an entry's path may have: its length is two bytes.
local PATH_LIMIT <const> = 0xFFFF

--- The external attributes of an entry of Unix type `type_bits`
--- (`S_IFREG`, `S_IFDIR` or `S_IFLNK`) and permission bits `mode`.
local function attributes(type_bits: integer, mode: integer): integer
  return ((type_bits | (mode & 0xFFF)) << 16) | (if type_bits == S_IFDIR then DOS_DIR_ATTR else 0 end)
end

--- Writes the body's compressed bytes `data`, counting them.
local function emit(self: FeedWriter, data: string): (true) | (nil, Failure)
  if data == "" then return true end
  local done = self.done
  done.csize = done.csize + #data
  if not self.wide and done.csize >= U32_MAX then return self.fail(self.too_big) end
  return self.put(data)
end

--- Counts and sums `chunk`, compresses it if the body is, and emits it.
local function feed_chunk(self: FeedWriter, chunk: string): (true) | (nil, Failure)
  local done = self.done
  done.usize = done.usize + #chunk
  if not self.wide and done.usize >= U32_MAX then return self.fail(self.too_big) end
  done.crc = sums.crc32(chunk, done.crc)
  local encoder = self.encoder
  if encoder == nil then return emit(self, chunk) end
  local out, etrouble = encoder:update(chunk)
  if out == nil then return self.fail(etrouble) end
  return emit(self, out)
end

--- What a streamed body is copied to: compressed, if it is, as it goes,
--- into the writer's sink, counting what it comes to in `done`.
local class FeedWriter is Stream.Writer
  --- Puts bytes through the entry writer's sink, counting them into its offset, and fails that sink with a reason: the
  --- writer is no type of this record, whose class stands above the writer's.
  put: function(string): (true) | (nil, Failure)
  fail: function(string | Failure): (true) | (nil, Failure)
  done: Written
  --- The body's deflater or zstd encoder, or nil for a stored one.
  encoder?: Compress.Stream
  --- Whether the entry is written as zip64, so that its sizes may pass 4 GiB.
  wide: boolean
  too_big: string

  function write(self, chunk: string): (true) | (nil, Failure)
    return feed_chunk(self, chunk)
  end

  function close(self): (true) | (nil, Failure)
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return true
  end
end

--- Writes `data` through the sink, counting it into the offset.
local function put(self: EntryWriter, data: string): (true) | (nil, Failure)
  local ok, trouble = self.sink:put(data)
  if not ok then return nil, trouble end
  self.offset = self.offset + #data
  return true
end

--- A string body, compressed up front so its CRC32 and sizes go in
--- the local header. Fills `done` with what it came to.
local function write_whole(self: EntryWriter, path: string, data: string, method: integer,
                           stamp: Stamp, done: Written): (true) | (nil, Failure)
  local payload = data
  done.crc, done.usize = sums.crc32(data), #data
  if method == 8 then
    local packed, dtrouble = Compress.encode("raw", data)
    if packed == nil then return nil, dtrouble end
    payload = packed
  elseif method == ZSTD then
    local encoder, etrouble = Compress.encoder("zstd")
    if encoder == nil then return nil, etrouble end
    local packed, ptrouble = Stream.run(encoder, data)
    if packed == nil then return nil, ptrouble end
    payload = packed
  end
  done.csize = #payload
  local ok, trouble = put(self, local_header(path, method, stamp, done.crc, done.csize,
    done.usize))
  if not ok then return nil, trouble end
  return put(self, payload)
end

--- A streamed body's state between its local header and its data
--- descriptor.
local record Streamed
  path: string
  method: integer
  stamp: Stamp
  local_offset: integer
  type_bits: integer
  mode: integer
  hint?: integer
  done: Written
  feed: FeedWriter
end

--- Starts a body whose CRC32 and sizes are known only once it is all
--- written: its local header, and the writer that compresses and counts
--- it. `hint` is the size `opts.size` promised, if any.
local function begin_streamed(self: EntryWriter, path: string, method: integer, stamp: Stamp,
                              type_bits: integer, mode: integer, hint: integer?):
    (Streamed) | (nil, Failure)
  local encoder: Compress.Stream?
  if method == 8 then
    local made, dtrouble = Compress.encoder("raw")
    if made == nil then return nil, dtrouble end
    encoder = made
  elseif method == ZSTD then
    local made, etrouble = Compress.encoder("zstd")
    if made == nil then return nil, etrouble end
    encoder = made
  end
  local wide = hint ~= nil and hint >= STREAM_ZIP64_AT
  local local_offset = self.offset
  local ok, trouble = put(self, local_header(path, method, stamp, 0, 0, 0,
    FLAG_DESCRIPTOR, wide))
  if not ok then return nil, trouble end
  local done: Written = { crc = 0, usize = 0, csize = 0 }
  local feed: FeedWriter = {
    put = function(data: string): (true) | (nil, Failure) return put(self, data) end,
    fail = function(why: string | Failure): (true) | (nil, Failure) return self.sink:fail(why) end,
    done = done, encoder = encoder, wide = wide,
    too_big = "zip: " .. path .. ": a streamed entry of 4 GiB or more needs opts.size",
  }
  local made: Streamed = {
    path = path, method = method, stamp = stamp,
    local_offset = local_offset, type_bits = type_bits, mode = mode, hint = hint, done = done,
    feed = feed,
  }
  return made
end

--- Ends a streamed body: what its encoder holds back, its data
--- descriptor, and the central directory record that lists it.
local function finish_streamed(self: EntryWriter, st: Streamed): (true) | (nil, Failure)
  local sink = self.sink
  local done = st.done
  local encoder = st.feed.encoder
  if encoder ~= nil then
    local tail, ftrouble = encoder:finish()
    if tail == nil then return sink:fail(ftrouble) end
    local ok, trouble = emit(st.feed, tail)
    if not ok then return nil, trouble end
  end
  local hint = st.hint
  if hint ~= nil and hint ~= done.usize then
    return sink:fail("zip: " .. st.path .. ": body is " .. String.counted(done.usize, "byte") .. ", not " ..
        String.counted(hint, "byte"))
  end
  local descriptor = if st.feed.wide then
    DESCRIPTOR_SIG .. string.pack("<I4I8I8", done.crc, done.csize, done.usize)
    else
    DESCRIPTOR_SIG .. string.pack("<I4I4I4", done.crc, done.csize, done.usize)
    end
  local ok, trouble = put(self, descriptor)
  if not ok then return nil, trouble end
  table.insert(self.cd_parts, central_header(st.path, st.method, st.stamp, done.crc,
    done.csize, done.usize, attributes(st.type_bits, st.mode), st.local_offset, FLAG_DESCRIPTOR))
  self.count = self.count + 1
  return true
end

--- What [`Zip.Writer`]'s [`file_writer`] returns: an entry's body, written
--- a piece at a time.
local class BodyWriter is Stream.Writer
  owner: EntryWriter
  streamed: Streamed
  mut ended: boolean
  --- What the first `close` or `abort` failed with: nil for success.
  mut outcome?: Failure

  function write(self, chunk: string): (true) | (nil, Failure)
    if self.ended then
      return nil, Failure.new("zip: " .. self.streamed.path .. ": the entry is closed")
    end
    local usable, why = self.owner.sink:usable()
    if not usable then return nil, why end
    return self.streamed.feed:write(chunk)
  end

  function close(self): (true) | (nil, Failure)
    if self.ended then
      local outcome = self.outcome
      if outcome ~= nil then return nil, outcome end
      return true
    end
    self.ended = true
    self.owner.open = nil
    local usable, why = self.owner.sink:usable()
    if not usable then
      self.outcome = why
      return nil, why
    end
    local finished, finish_why = finish_streamed(self.owner, self.streamed)
    if not finished then
      self.outcome = finish_why
      return nil, finish_why
    end
    return true
  end

  function abort(self): (true) | (nil, Failure)
    if self.ended then return true end
    self.ended = true
    self.owner.open = nil
    -- The entry's header is written already: the archive cannot be whole,
    -- so its own close returns this rather than committing.
    local abandoned = Failure.new("zip: " .. self.streamed.path .. ": the entry was abandoned")
    self.outcome = abandoned
    local _, _ = self.owner.sink:fail(abandoned)
    return true
  end
end

--- Why `self` takes no entry at `path` now, or nil: it failed or closed
--- (the failure it keeps, as it is), an entry written a piece at a time
--- is still open, or the path is one no archive holds.
local function refusal_of(self: EntryWriter, path: string): Failure?
  local usable, why = self.sink:usable()
  if not usable then return why end
  local open = self.open
  if open ~= nil then
    return Failure.new("zip: " .. path .. ": " .. open.streamed.path .. " is still open")
  end
  local refusal = nul_refusal(path, "in a path")
  if refusal ~= "" then return Failure.new(refusal) end
  if #path > PATH_LIMIT then return Failure.new("zip: path longer than 65535 bytes") end
  return nil
end

--- One entry of Unix type `type_bits`: its local header, `body`, and
--- the central directory record that lists it. `hint` is a streamed
--- body's promised size.
local function put_entry(self: EntryWriter, path: string, body: string | Stream.Reader,
                         method_name: Zip.Method, type_bits: integer, mode: integer, mtime?: integer,
                         hint?: integer): (true) | (nil, Failure)
  local refusal = refusal_of(self, path)
  if refusal ~= nil then return nil, refusal end
  local method = assert(METHOD_NUMBERS[method_name])
  local stamp = stamp_of(self, mtime)
  if body is string then
    local local_offset = self.offset
    local done: Written = { crc = 0, usize = 0, csize = 0 }
    local ok, trouble = write_whole(self, path, body, method, stamp, done)
    if not ok then return nil, trouble end
    table.insert(self.cd_parts, central_header(path, method, stamp, done.crc,
      done.csize, done.usize, attributes(type_bits, mode), local_offset, 0))
    self.count = self.count + 1
    return true
  end
  local st, strouble = begin_streamed(self, path, method, stamp, type_bits, mode, hint)
  if st == nil then return nil, strouble end
  local copied, ctrouble = Stream.copy(body, st.feed)
  if copied == nil then
    -- A failed write is the sink's already, said as the Writer said it.
    local usable, failure = self.sink:usable()
    if not usable then return nil, failure end
    return self.sink:fail(Failure.within(ctrouble, "zip: add_file"))
  end
  return finish_streamed(self, st)
end

--- What [`Zip.writer`] returns.
local class EntryWriter is Zip.Writer
  sink: Stream.Sticky
  deterministic: boolean
  --- How many bytes of the file have been written, which a local
  --- header's offset counts from; the central directory's offset is
  --- where it ends.
  mut offset: integer
  --- The central directory records of the entries so far, and how many
  --- there are.
  mut cd_parts: mut {string}
  mut count: integer
  --- The entry [`file_writer`] returned, while it is open.
  mut open?: BodyWriter

  function add_file(self, path: string, data: string | Stream.Reader,
                    opts?: Zip.EntryOptions): (true) | (nil, Failure)
    opts = opts or {}
    local size = opts.size
    if size ~= nil and size < 0 then
      error("zip: opts.size must be at least 0", 2)
    end
    -- A trailing `/` is what marks a directory: a file of that name
    -- would read back as one.
    if path:sub(-1) == "/" then
      return nil, Failure.new("zip: a file's path ends in /: " .. path)
    end
    return put_entry(self, path, data, opts.method or "deflate", S_IFREG, opts.mode or 0x1a4,
      opts.mtime, opts.size)
  end

  function file_writer(self, path: string, opts?: Zip.EntryOptions): (Stream.Writer) | (nil, Failure)
    opts = opts or {}
    local size = opts.size
    if size ~= nil and size < 0 then
      error("zip: opts.size must be at least 0", 2)
    end
    if path:sub(-1) == "/" then
      return nil, Failure.new("zip: a file's path ends in /: " .. path)
    end
    local method_name: Zip.Method = opts.method or "deflate"
    local refusal = refusal_of(self, path)
    if refusal ~= nil then return nil, refusal end
    local st, why = begin_streamed(self, path, assert(METHOD_NUMBERS[method_name]), stamp_of(self, opts.mtime), S_IFREG,
      opts.mode or 0x1a4, size)
    if st == nil then return nil, why end
    local body: BodyWriter = { owner = self, streamed = st, ended = false, outcome = nil }
    self.open = body
    return body
  end

  function add_dir(self, path: string, opts?: Zip.EntryOptions): (true) | (nil, Failure)
    opts = opts or {}
    local dirpath = if path:sub(-1) == "/" then path else path .. "/" end
    return put_entry(self, dirpath, "", "store", S_IFDIR, opts.mode or 0x1ed, opts.mtime)
  end

  function add_symlink(self, path: string, target: string, opts?: Zip.EntryOptions): (true) | (nil, Failure)
    -- What a reader refuses an archive for, refused before it is written.
    if path:sub(-1) == "/" then
      return nil, Failure.new("zip: a symlink's path ends in /: " .. path)
    end
    if #target > LINK_LIMIT then
      return nil, Failure.new("zip: symlink " .. path .. " has a " .. tostring(#target) .. "-byte target")
    end
    local refusal = nul_refusal(target, "in the target of symlink " .. path)
    if refusal ~= "" then return nil, Failure.new(refusal) end
    opts = opts or {}
    return put_entry(self, path, target, "store", S_IFLNK, opts.mode or 0x1ff, opts.mtime)
  end

  function close(self): (true) | (nil, Failure)
    local sink = self.sink
    -- Closed or failed already: close returns that without writing.
    local usable, _ = sink:usable()
    if not usable then return sink:close("") end
    local open = self.open
    if open ~= nil then
      return nil, Failure.new("zip: " .. open.streamed.path .. " is still open")
    end
    local count = self.count
    local cd = table.concat(self.cd_parts)
    local cd_offset = self.offset
    local cd_size = #cd
    local trailer = { cd }
    local needs_zip64 = count >= 0xFFFF or cd_size >= U32_MAX or cd_offset >= U32_MAX
    if needs_zip64 then
      local zip64_eocd_offset = cd_offset + cd_size
      trailer[#trailer + 1] = Z64_EOCD_SIG .. string.pack("<I8I2I2I4I4I8I8I8I8", 44, (3 << 8) | 45,
        45, 0, 0, count, count, cd_size, cd_offset)
      trailer[#trailer + 1] = Z64_LOC_SIG .. string.pack("<I4I8I4", 0, zip64_eocd_offset, 1)
    end
    local eocd_count = if needs_zip64 then 0xFFFF else count end
    local eocd_cd_size = if needs_zip64 then U32_MAX else cd_size end
    local eocd_cd_offset = if needs_zip64 then U32_MAX else cd_offset end
    trailer[#trailer + 1] = EOCD_SIG .. string.pack("<I2I2I2I2I4I4I2", 0, 0, eocd_count,
      eocd_count, eocd_cd_size, eocd_cd_offset, 0)
    self.cd_parts = {}
    return sink:close(table.concat(trailer))
  end

  function abort(self): (true) | (nil, Failure)
    return self.sink:abort()
  end
end

--- A streaming writer over `w`. A string body is written with its CRC32
--- and sizes in its local header; a [`Stream.Reader`] body, whose CRC32
--- and sizes are known only once it is read, with them in a data
--- descriptor after it (the central directory, which the reader goes by,
--- has them either way). A reader that walks local headers forward
--- without the central directory (Java's ZipInputStream) cannot find
--- the end of a stored entry written so; knowing its sizes up front
--- would mean reading the body twice or seeking.
function Zip.writer(w: Stream.Writer, opts?: Zip.WriterOptions): Zip.Writer
  opts = opts or {}
  local zw: EntryWriter = {
    sink = Stream.sticky(w, "zip"), deterministic = opts.deterministic == true,
    offset = opts.offset or 0, cd_parts = {}, count = 0, open = nil,
  }
  return zw
end

return Zip
