--- A streaming tar reader and writer: ustar, GNU long name/link (`L`/`K`),
--- and pax extended headers (`x` per-entry, `g` global). Entries are
--- walked forward only, one at a time; an entry not read with `open`
--- is skipped automatically when the next one is asked for -- by
--- seeking, when the underlying Reader can `skip`. Neither side
--- buffers a whole archive: a body is read or written in chunks, so an
--- archive far larger than memory streams through in bounded space.
--- Compression, when there is any, wraps the underlying
--- [`Stream.Reader`]/[`Stream.Writer`] before it reaches this module --
--- see [`cosmic.archive`].
---
--- What a header says of the entries after it is bounded, since a few
--- kilobytes of a compressed archive can hold a great deal of it. Refused
--- are more than 1 MiB of long-name and pax headers before one entry, and a
--- pax global header that names a `path` or `linkpath`, which would be
--- every entry's.

local type Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")

--- The raw hash table, [`cosmic.hash`]'s too, for `byte_sum`: a header's checksum
--- is no hash and the C sum keeps the bytes off the Lua loop.

local sums = require("internal.cosmic.hash")
local text_raw = require("internal.cosmic.text")

local record Tar
  --- A tar's entry: a [`Stream.ArchiveEntry`] that also says who owns it
  --- and which typeflag its header carries.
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
    --- The owner's numeric user id.
    uid: integer
    --- The owner's numeric group id.
    gid: integer
    --- The header's typeflag byte, for telling apart what `kind`
    --- lumps together as "other".
    typeflag: string
    --- This entry's body, as a Stream.Reader bounded to its size. Valid only
    --- until the next [`Reader.next`] call; reading it afterwards
    --- fails, and so does opening it twice.
    open: function(Entry): (Stream.Reader) | (nil, Failure)
  end

  interface Reader is Stream.ArchiveReader
    --- The next entry, or `false` once the archive's two zero blocks
    --- are reached (or the stream simply ends there), or nil and a
    --- Failure. A failure is sticky: every later call returns it again.
    next: function(Reader): (Entry | false) | (nil, Failure) -- declared: interface_disagrees
    --- Closes the Stream.Reader this one reads from.
    close: function(Reader): (true) | (nil, Failure)
  end

  record WriterOptions
    --- Forces every entry's mtime to 0, so the same sequence of calls
    --- tars to the same bytes. (uid/gid are always written as 0 and
    --- uname/gname as empty, deterministic or not.)
    deterministic?: boolean
  end

  --- Once any call fails, the underlying Stream.Writer is aborted and every
  --- later call, `close` included, returns that failure: a half-written
  --- archive is never committed. A call after `close` fails too.
  interface Writer is Stream.ArchiveWriter
    --- Adds a regular file at `path` with `data` as its body. Refuses a
    --- path ending in `/`, which tar reads as a directory. A
    --- [`Stream.Reader`] body needs `opts.size`, since a tar header
    --- states a size before its body, and is read to that many bytes,
    --- which it then requires; a string body must match `opts.size`
    --- when that is given. A `size` that is no integer, or is negative,
    --- raises. The reader is not closed. Returns `true`, or nil
    --- and a Failure.
    add_file: function(self: Writer, path: string, data: Codec.Bytes | Stream.Reader, opts?: Stream.EntryOptions): (true) | (nil, Failure)
    --- Adds a directory entry at `path`, to which a trailing `/` is
    --- added if missing. Returns `true`, or nil and a Failure.
    add_dir: function(self: Writer, path: string, opts?: Stream.EntryOptions): (true) | (nil, Failure)
    --- Adds a symbolic link at `path` pointing at `target`. Returns
    --- `true`, or nil and a Failure.
    add_symlink: function(self: Writer, path: string, target: string, opts?: Stream.EntryOptions): (true) | (nil, Failure)
    --- Writes the archive's end blocks and closes the underlying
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
-- needs the reader that made it: it is a closure of that reader, shared
-- by all its entries through their metatable, so that an entry stays the
-- one table of the fields its public record declares.

local BLOCK <const> = 512

--- What a function of this module returns when it refuses what it
--- read or was asked: nil and a Failure of `why` under the module's
--- name. A failure it met (a read's, a write's) is passed on as it is.
local refuse <const> = Failure.refuser("tar")

--- The most of an entry's body read at once, as [`cosmic.stream`] reads.
local chunk_size <const> = 1 << 16
--- 8^11, what 11 octal digits hold.
local OCTAL_11_LIMIT <const> = 1 << 33
--- The most bytes the `L`, `K`, `x` and `g` bodies before one entry may
--- hold together. Real ones are a path or a handful of records; a header
--- claiming more is refused rather than read into memory.
local SPECIAL_BODY_LIMIT <const> = 1 << 20

------------------------------------------------------------------
-- shared header field encoding/decoding
------------------------------------------------------------------

--- A numeric header field: usual NUL/space-padded octal text, or a
--- GNU base-256 field (its first byte's high bit set) for a value too
--- large for octal text to hold, or negative (a pre-1970 mtime, say).
--- The field, taken as a whole, is a two's-complement integer: the
--- first byte's second-highest bit is its sign, sign-extended before
--- the rest of the bytes are folded in, so a negative value decodes
--- to a small negative number rather than a huge positive one.
--- For a base-256 value an integer cannot hold (a 12-byte field holds 95
--- bits) it returns nil, for the header to be refused, as GNU tar does,
--- rather than read as whatever its low 64 bits say.
local function numeric(field: string): integer?
  if #field > 0 and (String.byte_at(field, 1) & 0x80) ~= 0 then
    local lead = String.byte_at(field, 1)
    local negative = (lead & 0x40) ~= 0
    local value: integer = if negative then -1 else 0 end
    value = (value << 7) | (lead & 0x7f)
    for i = 2, #field do
      -- Past this range, shifting in another byte drops bits the
      -- value needs, its sign among them.
      if value < -(1 << 55) or value >= (1 << 55) then return nil end
      value = (value << 8) | String.byte_at(field, i)
    end
    return value
  end
  local digits = field:match("^%s*([0-7]*)")
  if digits == nil or digits == "" then return 0 end
  return math.tointeger(tonumber(digits, 8)) or 0
end

--- `numeric` of the `len`-byte field at `off` in `block`. The usual
--- field -- octal digits, perhaps space-padded, ending in a NUL or a
--- space -- goes straight to `tonumber`; anything else (a base-256
--- field, digits right up to the field's end, NUL padding before the
--- terminator) takes `numeric`'s slower, general path, and returns
--- nil as it does.
local function numeric_at(block: string, off: integer, len: integer): integer?
  local stop = off + len - 2
  local last = block:byte(stop + 1)
  if last == 0 or last == 32 then
    -- The checksum field ends in a NUL and then a space.
    if block:byte(stop) == 0 then stop = stop - 1 end
    local n = math.tointeger(tonumber(block:sub(off, stop), 8))
    if n ~= nil and n >= 0 then return n end
  end
  return numeric(block:sub(off, off + len - 1))
end

--- The refusal of a header whose `what` field `numeric` returned nil for.
local function out_of_range(what: string): Failure
  return Failure.new("tar: header " .. what .. " field is a base-256 value past the integer range")
end

--- The NUL-terminated text of the `len`-byte field at `off`, which may
--- also fill the field with no NUL at all.
local function text_at(block: string, off: integer, len: integer): string
  local stop = off + len - 1
  local nul = block:find("\0", off, true)
  if nul ~= nil and nul <= stop then stop = nul - 1 end
  return block:sub(off, stop)
end

--- The header checksum: every byte summed, the checksum field itself
--- (bytes 149 to 156) counted as eight spaces.
local function header_sum(block: string): integer
  return sums.byte_sum(block, 1, 148) + sums.byte_sum(block, 157, BLOCK) + 256
end

------------------------------------------------------------------
-- reading
------------------------------------------------------------------

--- One 512-byte block; false at a clean end of stream before any of it
--- arrived; or nil and a Failure: `raw`'s own, or this module's for a
--- short read that never reaches a full block.
local function read_block_or_eof(raw: Stream.Reader): (string | false) | (nil, Failure)
  local block, trouble = Stream.read_up_to(raw, BLOCK)
  if block == nil then return nil, trouble end
  if block == "" then return false end
  if #block < BLOCK then return refuse("truncated header block") end
  return block
end

local function is_zero_block(block: string): boolean
  return block:find("[^\0]") == nil
end

local function padding_of(size: integer): integer
  return (BLOCK - (size % BLOCK)) % BLOCK
end

--- Reads `size` raw bytes and the padding after them, up to the next
--- block boundary, for an `L`/`K`/`x`/`g` special entry's own body, where
--- the ones since the last entry held `before` bytes.
local function read_special_body(raw: Stream.Reader, size: integer, before: integer): (string) | (nil, Failure)
  if size < 0 or size > SPECIAL_BODY_LIMIT - before then
    return refuse("a long-name or pax header body of " .. String.counted(size, "byte") ..
        (if before > 0 then ", after " .. String.counted(before, "byte") .. " for the same entry," else "" end) ..
        " is over the " .. tostring(SPECIAL_BODY_LIMIT) .. "-byte limit")
  end
  local data, trouble = Stream.read_exact(raw, size)
  if data == nil then return nil, trouble end
  local skipped, strouble = Stream.skip(raw, padding_of(size))
  if not skipped then return nil, strouble end
  return data
end

--- The refusal of `text`, which `what` names, when it holds a NUL
--- byte: every system call would take it as the end of the string and
--- never see the rest. "" when it holds none.
local function nul_refusal(text: string, what: string): string
  if text:find("\0", 1, true) == nil then return "" end
  return "tar: NUL byte " .. what
end

--- A GNU `L`/`K` body: a name with trailing NULs, which are dropped.
local function long_field(data: string): (string) | (nil, Failure)
  local name = data:match("^.*[^\0]") or ""
  local refusal = nul_refusal(name, "inside a GNU long name")
  if refusal ~= "" then return nil, Failure.new(refusal) end
  return name
end

--- The most bytes of a number in a pax record: a time to the nanosecond is
--- some 20.
local NUMBER_LIMIT <const> = 128

--- What the `key=value` records of a pax extended header's body say of the
--- keys [`apply_pax`] reads, the last record of a key standing. Every
--- `GNU.sparse.*` key is one valueless `GNU.sparse.` marker, so global
--- (`g`) headers, which last for the reader's lifetime, retain a handful of
--- values however many distinct keys an archive sends. Each entry after a
--- global header reads its values again, so nothing long may stay: a number
--- of more than [`NUMBER_LIMIT`] bytes is refused, and so, in a header that
--- is `for_all` entries, is a `path` or `linkpath`, which would give every
--- entry one name. A `path` or `linkpath` that holds a NUL byte is
--- refused too, and so is a header with a malformed record. A record with
--- an empty value takes back what an earlier header says of its key.
local function parse_pax(body: string, for_all: boolean): ({string:string}) | (nil, Failure)
  local out = text_raw.pax_fields(body)
  if out == nil then return refuse("malformed pax record") end
  for _, key in ipairs({ "path", "linkpath" }) do
    local value = out[key]
    if value ~= nil then
      if for_all and value ~= "" then
        return refuse("a pax global header gives every entry one " .. key)
      end
      local refusal = nul_refusal(value, "inside a pax " .. key)
      if refusal ~= "" then return nil, Failure.new(refusal) end
    end
  end
  for _, key in ipairs({ "size", "mtime", "uid", "gid" }) do
    local value = out[key]
    if value ~= nil and #value > NUMBER_LIMIT then
      return refuse("a pax " .. key .. " of " .. String.counted(#value, "byte") .. " is over the " ..
          tostring(NUMBER_LIMIT) .. "-byte limit")
    end
  end
  return out
end

--- What a regular header says that a pax record can say otherwise.
local record Fields
  mut name: string
  mut linkname: string
  mut size: integer
  mut mtime: integer
  mut uid: integer
  mut gid: integer
  --- Whether the entry is a GNU sparse file.
  mut sparse: boolean
end

--- Puts the records `fields` over what `f` says, but for those with a key that `later` holds too.
local function apply_pax(fields: {string:string}, f: Fields, later?: {string:string}): (true) | (nil, Failure)
  for key, value in pairs(fields) do
    if later ~= nil and later[key] ~= nil then
      -- The later header's record of the key stands, an empty one too.
    elseif value == "" and key ~= "GNU.sparse." then
      -- What the header says stands. `GNU.sparse.` stands for every key that starts so, and has no value.
    elseif key == "path" then
      f.name = value
    elseif key == "linkpath" then
      f.linkname = value
    elseif key == "size" then
      local n = if value:find("^%d+$") then math.tointeger(tonumber(value)) else nil end
      if n == nil then return nil, Failure.new("tar: bad pax size '" .. value .. "'") end
      f.size = n
    elseif key == "mtime" then
      local seconds = if value:find("^%-?[%d.]+$") then tonumber(value) else nil end
      if seconds ~= nil and seconds >= -(2 ^ 63) and seconds < 2 ^ 63 then
        f.mtime = math.floor(seconds)
      end
    elseif key == "uid" then
      f.uid = if value:find("^%-?%d+$") then math.tointeger(tonumber(value)) else nil end or f.uid
    elseif key == "gid" then
      f.gid = if value:find("^%-?%d+$") then math.tointeger(tonumber(value)) else nil end or f.gid
    elseif key:sub(1, 11) == "GNU.sparse." then
      f.sparse = true
    end
  end
  return true
end

local function kind_of(typeflag: string, name: string): Stream.EntryKind
  if typeflag == "0" or typeflag == "\0" or typeflag == "7" then
    -- Tars older than POSIX have no typeflag for a directory: its name ends in a slash.
    return if name:sub(-1) == "/" then "dir" else "file" end
  end
  if typeflag == "5" then return "dir" end
  if typeflag == "2" then return "symlink" end
  if typeflag == "1" then return "hardlink" end
  return "other"
end

--- How much a reader asks of its underlying Reader at a time.
local READ_AHEAD <const> = 1 << 16

--- A Reader over another that asks it for `READ_AHEAD` bytes at a
--- time, so that walking an archive of small entries costs one read
--- of the underlying Reader per 64 KiB rather than a read per header,
--- a read per body and a seek per padding. A read at least that big
--- with nothing held goes straight through, and a skip past what is
--- held goes to the underlying Reader's own skip.
local class BufferedReader is Stream.Reader
  raw: Stream.Reader
  mut buf: string
  mut at: integer

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local buf, at = self.buf, self.at
    local avail = #buf - at + 1
    if avail <= 0 then
      if max_bytes ~= nil and max_bytes >= READ_AHEAD then return self.raw:read(max_bytes) end
      local chunk, trouble = self.raw:read(READ_AHEAD)
      if chunk == nil then return nil, trouble end
      if chunk == false then return false end
      buf, at, avail = chunk, 1, #chunk
      self.buf = buf
    end
    local n = max_bytes or avail
    if n > avail then n = avail end
    self.at = at + n
    if at == 1 and n == #buf then return buf end
    return buf:sub(at, at + n - 1)
  end

  function skip(self, n: integer): (true) | (nil, Failure) -- declared: interface_disagrees
    local avail = #self.buf - self.at + 1
    if n <= avail then
      self.at = self.at + n
      return true
    end
    self.buf, self.at = "", 1
    return Stream.skip(self.raw, n - avail)
  end

  function close(self): (true) | (nil, Failure)
    self.buf, self.at = "", 1
    return self.raw:close()
  end
end

local function buffered(raw: Stream.Reader): BufferedReader
  local b: BufferedReader = { raw = raw, buf = "", at = 1 }
  return b
end

--- An entry's body: a Reader bounded to the entry's size.
local class BodyReader is Stream.Reader
  state: EntryReader
  generation: integer
  mut left: integer
  --- The failure every read returns after the first, its kind kept.
  mut failed?: Failure
  mut closed: boolean

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    if self.closed then return nil, Failure.new("tar: the entry body is closed") end
    local state = self.state
    if self.generation ~= state.generation then
      return nil, Failure.new("tar: entry is no longer current")
    end
    local left = self.left
    if left <= 0 then return false end
    local want = max_bytes or chunk_size
    if want > left then want = left end
    local chunk, rtrouble = state.src:read(want)
    if chunk == nil then
      self.failed = rtrouble
      return nil, rtrouble
    end
    if chunk == false then
      local truncated = Failure.new("tar: truncated archive")
      self.failed = truncated
      return nil, truncated
    end
    self.left = left - #chunk
    state.pending_skip = state.pending_skip - #chunk
    return chunk
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end
end

--- An entry an [`EntryReader`] read: only the reader's current entry can
--- be opened, and only once.
local class ReadEntry is Tar.Entry
  --- The reader that read it.
  reader: EntryReader

  function open(self): (Stream.Reader) | (nil, Failure)
    local r = self.reader
    if self ~= r.current then return refuse("entry is no longer current") end
    -- A second `open` on the same entry would share `left` and
    -- `pending_skip` with the first and read wherever that one
    -- left off, silently -- refuse it.
    if r.opened then return refuse("entry already opened once") end
    r.opened = true
    local body: BodyReader = {
      state = r, generation = r.generation, left = r.size, failed = nil, closed = false, skip = nil,
    }
    return body
  end
end

--- The numeric fields of a header from its byte 101 on -- mode, uid, gid,
--- size and mtime -- each as its text and the byte that ends it.
local NUMBERS <const> = "c7Bc7Bc7Bc11Bc11B"

--- The number of the field `text` and its last byte `last`. As
--- [`numeric_at`], for a field already cut from the block.
local function numeric_cut(text: string, last: integer): integer?
  if last == 0 or last == 32 then
    local n = math.tointeger(tonumber(text, 8))
    if n ~= nil and n >= 0 then return n end
  end
  return numeric(text .. string.char(last))
end

--- The entry of the regular header `block`, whose checksum has been
--- checked. `long_name` and `long_link` are those of the `L` and `K`
--- headers before it, and the pax records of every `g` header so far and
--- of an `x` header before it (`pax_local`) are applied over what the
--- block says, the entry's own last. Nil and a Failure when a field is
--- refused.
local function parse_header(self: EntryReader, block: string, typeflag: string, long_name: string?,
                            long_link: string?, pax_local: {string:string}?): (ReadEntry) | (nil, Failure)
  local name = long_name
  if name == nil then
    name = text_at(block, 1, 100)
    -- A ustar prefix is only there when byte 346 is not NUL. A GNU header, whose magic is `ustar` and a space, holds times
    -- and a sparse map there.
    if block:byte(346) ~= 0 and block:sub(258, 263) == "ustar\0" then
      name = text_at(block, 346, 155) .. "/" .. name
    end
  end
  local linkname = long_link or (if block:byte(158) ~= 0 then text_at(block, 158, 100) else "" end)
  local mode_text, mode_last, uid_text, uid_last, gid_text, gid_last, size_text, size_last, mtime_text, mtime_last =
    string.unpack(NUMBERS, block, 101)
  local size = numeric_cut(size_text, size_last)
  if size == nil then return nil, out_of_range("size") end
  local mtime = numeric_cut(mtime_text, mtime_last)
  if mtime == nil then return nil, out_of_range("mtime") end
  -- An 8-byte field's 63 bits always fit, but its type says nil.
  local uid = numeric_cut(uid_text, uid_last)
  if uid == nil then return nil, out_of_range("uid") end
  local gid = numeric_cut(gid_text, gid_last)
  if gid == nil then return nil, out_of_range("gid") end
  local mode = numeric_cut(mode_text, mode_last)
  if mode == nil then return nil, out_of_range("mode") end
  local sparse = typeflag == "S"
  local pax_global = self.pax_global
  if pax_local ~= nil or next(pax_global) ~= nil then
    local f: Fields = {
      name = name, linkname = linkname, size = size, mtime = mtime, uid = uid, gid = gid, sparse = sparse,
    }
    local ok, trouble = apply_pax(pax_global, f, pax_local)
    if not ok then return nil, trouble end
    if pax_local ~= nil then
      local local_ok, local_trouble = apply_pax(pax_local, f)
      if not local_ok then return nil, local_trouble end
    end
    name, linkname, size, mtime, uid, gid, sparse = f.name, f.linkname, f.size, f.mtime, f.uid, f.gid, f.sparse
  end
  if size < 0 then return refuse("negative entry size") end
  -- No body follows the header of a link, a device, a directory or a FIFO, whatever size it states. POSIX lets a hard
  -- link in a pax archive carry the file's data (`pax -o linkdata`); that is not read here, nor by GNU tar, Go or Python.
  if typeflag:find("^[1-6]") then size = 0 end
  -- Its padding added, a size this near the integer limit would overflow
  -- in `next`; a block below the limit is a bound no padding crosses.
  if size > math.maxinteger - BLOCK then
    return refuse("entry size " .. tostring(size) .. " is too large")
  end
  local kind: Stream.EntryKind = if sparse then "other" else kind_of(typeflag, name) end
  -- Readers disagree about whether such an entry is a file, and whether the bytes are its body or the next headers.
  if kind == "dir" and size > 0 then return refuse("a directory with a body: " .. name) end
  local entry: ReadEntry = {
    path = name,
    kind = kind,
    mode = mode & 0xFFF,
    size = size,
    mtime = mtime,
    linkpath = linkname,
    uid = uid,
    gid = gid,
    typeflag = typeflag,
    reader = self,
  }
  return entry
end

--- Keeps `why` as the reader's failure, which every later `next`
--- returns, and returns it.
local function fail(self: EntryReader, why: Failure): nil, Failure
  self.failed = why
  return nil, why
end

--- What `next` returns at the end of the archive: false, or a refusal where a long-name or pax header came last and the
--- header of the entry it is about is `missing`.
local function at_end(self: EntryReader, missing: boolean): (false) | (nil, Failure)
  if missing then
    return fail(self, Failure.new("tar: the archive ends between an entry's headers"))
  end
  self.ended = true
  return false
end

--- What [`Tar.reader`] returns. Its entries' bodies share its state:
--- a body reads through `src`, and counts down `pending_skip`, only
--- while `generation` is still the one it was opened in.
local class EntryReader is Tar.Reader
  --- What the reader was given, which `close` closes, and what the
  --- headers and bodies are read through.
  raw: Stream.Reader
  src: BufferedReader
  pax_global: mut {string:string}
  mut ended: boolean
  mut closed: boolean
  mut failed?: Failure
  mut pending_skip: integer
  mut generation: integer
  --- The entry `next` last returned, and whether it has been opened.
  mut current?: Tar.Entry
  mut opened: boolean
  --- The current entry's body size, as its header gave it.
  mut size: integer

  function next(self): (Tar.Entry | false) | (nil, Failure) -- declared: interface_disagrees
    local failed = self.failed
    if failed then return nil, failed end
    if self.closed then return refuse("the reader is closed") end
    if self.ended then return false end
    local src = self.src
    self.generation = self.generation + 1
    self.current = nil
    local skipped, dtrouble = Stream.skip(src, self.pending_skip)
    self.pending_skip = 0
    -- The skip's own reason says whether the archive ended early or a
    -- read failed; this says what was being done.
    if not skipped then
      return fail(self, Failure.within(dtrouble, "tar: cannot skip to the next entry"))
    end

    local long_name: string?
    local long_link: string?
    local pax_local: {string:string}?
    -- What the special bodies before this entry hold, in bytes.
    local special_bytes = 0

    while true do
      local block, trouble = read_block_or_eof(src)
      if block == nil then return fail(self, trouble) end
      if block == false then
        return at_end(self, long_name ~= nil or long_link ~= nil or pax_local ~= nil)
      end
      local chksum = numeric_at(block, 149, 8)
      if chksum == 0 and is_zero_block(block) then
        local second, strouble = read_block_or_eof(src)
        if second == nil then return fail(self, strouble) end
        return at_end(self, long_name ~= nil or long_link ~= nil or pax_local ~= nil)
      end
      if header_sum(block) ~= chksum then
        return fail(self, Failure.new("tar: bad header checksum"))
      end
      local typeflag = block:sub(157, 157)
      if typeflag == "L" or typeflag == "K" or typeflag == "x" or typeflag == "g" then
        local special_size = numeric_at(block, 125, 12)
        if special_size == nil then return fail(self, out_of_range("size")) end
        local data, rtrouble = read_special_body(src, special_size, special_bytes)
        if data == nil then return fail(self, rtrouble) end
        special_bytes = special_bytes + special_size
        if typeflag == "L" or typeflag == "K" then
          local value, ltrouble = long_field(data)
          if value == nil then return fail(self, ltrouble) end
          if typeflag == "L" then long_name = value else long_link = value end
        else
          local records, ptrouble = parse_pax(data, typeflag == "g")
          if records == nil then return fail(self, ptrouble) end
          if typeflag == "x" then
            pax_local = records
          else
            for key, value in pairs(records) do
              self.pax_global[key] = value
            end
          end
        end
      else
        local entry, ftrouble = parse_header(self, block, typeflag, long_name, long_link, pax_local)
        if entry == nil then return fail(self, ftrouble) end
        -- A GNU sparse header with more map than it holds says so in byte 483, and each block of map after it in byte 505.
        local more = typeflag == "S" and block:byte(483) ~= 0
        while more do
          local map, mtrouble = Stream.read_exact(src, BLOCK)
          if map == nil then return fail(self, mtrouble) end
          more = map:byte(505) ~= 0
        end
        local size = entry.size
        self.pending_skip = size + padding_of(size)
        self.current = entry
        self.opened = false
        self.size = size
        return entry
      end
    end
  end

  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    self.generation = self.generation + 1
    self.current = nil
    return self.raw:close()
  end
end

--- A streaming reader over `raw`'s tar bytes. Closing it closes `raw`.
function Tar.reader(raw: Stream.Reader): Tar.Reader
  local r: EntryReader = {
    raw = raw, src = buffered(raw), pax_global = {}, ended = false, closed = false,
    failed = nil, pending_skip = 0, generation = 0, current = nil, opened = false, size = 0,
  }
  return r
end

------------------------------------------------------------------
-- writing
------------------------------------------------------------------

local function txt(s: string, width: integer): string
  if #s >= width then return s:sub(1, width) end
  return s .. string.rep("\0", width - #s)
end

--- `n` as zero-padded octal text filling a `width`-byte field, NUL
--- terminated. The caller keeps `n` within range (0 to 8^(width-1)-1);
--- anything else would be silently wrapped.
local function oct(n: integer, width: integer): string
  return string.format("%0" .. tostring(width - 1) .. "o", n) .. "\0"
end

--- The zero bytes that carry `size` bytes of data to a block boundary.
local function pad_bytes(size: integer): string
  return string.rep("\0", padding_of(size))
end

--- A path split for the ustar name/prefix fields: the rightmost `/`
--- that leaves both halves within their field widths. Empty prefix
--- and the whole path in `name` when the path already fits. `fits` is
--- false when no split works and the path needs a pax header instead.
local function split_ustar(path: string): string, string, boolean
  if #path <= 100 then return "", path, true end
  local best: integer?
  for i = 1, #path do
    if path:byte(i) == 47 then -- '/'
      local prefix_len = i - 1
      local name_len = #path - i
      -- An empty prefix reads back as no prefix at all, so a split at
      -- a leading `/` would lose it.
      if prefix_len > 0 and prefix_len <= 155 and name_len > 0 and name_len <= 100 then
        best = i
      end
    end
  end
  if best == nil then return "", "", false end
  return path:sub(1, best - 1), path:sub(best + 1), true
end

--- A ustar header block. Every entry is owned by uid and gid 0 with no
--- user or group name, as [`Tar.WriterOptions`] documents.
local function build_header(name: string, prefix: string, typeflag: string, size: integer,
                            mode: integer, mtime: integer, linkname: string): string
  local block = txt(name, 100) .. oct(mode, 8) .. oct(0, 8) .. oct(0, 8) ..
    oct(size, 12) .. oct(mtime, 12) .. string.rep(" ", 8) .. typeflag ..
    txt(linkname, 100) .. "ustar\0" .. "00" .. txt("", 32) .. txt("", 32) ..
    oct(0, 8) .. oct(0, 8) .. txt(prefix, 155) .. string.rep("\0", 12)
  local checksum = string.format("%06o", header_sum(block)) .. "\0 "
  return block:sub(1, 148) .. checksum .. block:sub(157)
end

--- One pax record: its own decimal length, a space, `key=value`, and
--- a newline -- with the length counting itself, computed by the usual
--- fixed-point search.
local function pax_record(key: string, value: string): string
  local body = " " .. key .. "=" .. value .. "\n"
  local len = #body + 1
  while true do
    local candidate = #tostring(len) + #body
    if candidate == len then return tostring(len) .. body end
    len = candidate
  end
end

local function pax_header(real_name: string, records: string): string
  local base = real_name:match("([^/]+)/?$") or real_name
  local pax_name = "PaxHeaders/" .. base
  if #pax_name > 100 then pax_name = pax_name:sub(1, 100) end
  return build_header(pax_name, "", "x", #records, 0, 0, "") ..
    records .. pad_bytes(#records)
end

--- What a body is copied to: the writer's sink, which keeps a write's
--- failure.
local class BodyWriter is Stream.Writer
  sink: Stream.Sticky

  function write(self, data: string): (true) | (nil, Failure)
    return self.sink:put(data)
  end

  function close(self): (true) | (nil, Failure)
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return true
  end
end

local function put_entry(self: EntryWriter, path: string, typeflag: string, size: integer,
                         mode: integer, mtime: integer, linkname: string): (true) | (nil, Failure)
  local sink = self.sink
  local ok, trouble = sink:usable()
  if not ok then return nil, trouble end
  local refusal = nul_refusal(path, "in a path")
  if refusal == "" then refusal = nul_refusal(linkname, "in a link target") end
  if refusal ~= "" then return nil, Failure.new(refusal) end
  if self.deterministic then mtime = 0 end
  local prefix, name, fits = split_ustar(path)
  local link_fits = #linkname <= 100
  local size_fits = size < OCTAL_11_LIMIT
  local mtime_fits = mtime >= 0 and mtime < OCTAL_11_LIMIT
  if not (fits and link_fits and size_fits and mtime_fits) then
    local records: mut {string} = {}
    if not fits then records[#records + 1] = pax_record("path", path) end
    if not link_fits then records[#records + 1] = pax_record("linkpath", linkname) end
    if not size_fits then records[#records + 1] = pax_record("size", tostring(size)) end
    if not mtime_fits then records[#records + 1] = pax_record("mtime", tostring(mtime)) end
    local put, put_trouble = sink:put(pax_header(path, table.concat(records)))
    if not put then return nil, put_trouble end
    if not fits then prefix, name = "", path:sub(-100) end
  end
  local header_size = if size_fits then size else 0 end
  local header_mtime = if mtime_fits then mtime elseif mtime < 0 then 0 else OCTAL_11_LIMIT - 1 end
  local header = build_header(name, prefix, typeflag, header_size, mode & 0xFFF,
    header_mtime, linkname:sub(1, 100))
  return sink:put(header)
end

--- What [`Tar.writer`] returns.
local class EntryWriter is Tar.Writer
  sink: Stream.Sticky
  deterministic: boolean

  function add_file(self, path: string, data: string | Stream.Reader,
                    opts?: Stream.EntryOptions): (true) | (nil, Failure)
    opts = opts or {}
    local given = opts.size
    if given ~= nil and given < 0 then
      error("tar: opts.size must be at least 0", 2)
    end
    if path:sub(-1) == "/" then
      return nil, Failure.new("tar: a file's path ends in /: " .. path)
    end
    local size: integer
    if given ~= nil then
      size = given
    elseif data is string then
      size = #data
    else
      return nil, Failure.new("tar: add_file needs opts.size for a Reader body")
    end
    local mode = opts.mode or 0x1a4
    local mtime = opts.mtime or 0
    local ok, trouble = put_entry(self, path, "0", size, mode, mtime, "")
    if not ok then return nil, trouble end
    local sink = self.sink
    if data is string then
      if #data ~= size then
        return sink:fail("tar: add_file: body is " .. String.counted(#data, "byte") .. ", not " .. String.counted(size, "byte"))
      end
      local put, put_trouble = sink:put(data)
      if not put then return nil, put_trouble end
    else
      local body_sink: BodyWriter = { sink = sink }
      local copied, copy_trouble = Stream.copy_n(data, body_sink, size)
      if not copied then
        -- A failed write is the sink's already, said as the Writer said it.
        local usable, failure = sink:usable()
        if not usable then return nil, failure end
        return sink:fail(Failure.within(copy_trouble, "tar: add_file"))
      end
    end
    return sink:put(pad_bytes(size))
  end

  function add_dir(self, path: string, opts?: Stream.EntryOptions): (true) | (nil, Failure)
    opts = opts or {}
    local mode = opts.mode or 0x1ed
    local mtime = opts.mtime or 0
    local dirpath = if path:sub(-1) == "/" then path else path .. "/" end
    return put_entry(self, dirpath, "5", 0, mode, mtime, "")
  end

  function add_symlink(self, path: string, target: string, opts?: Stream.EntryOptions): (true) | (nil, Failure)
    opts = opts or {}
    local mode = opts.mode or 0x1ff
    local mtime = opts.mtime or 0
    return put_entry(self, path, "2", 0, mode, mtime, target)
  end

  function close(self): (true) | (nil, Failure)
    return self.sink:close(string.rep("\0", 2 * BLOCK))
  end

  function abort(self): (true) | (nil, Failure)
    return self.sink:abort()
  end
end

--- A streaming writer over `w`.
function Tar.writer(w: Stream.Writer, opts?: Tar.WriterOptions): Tar.Writer
  opts = opts or {}
  local tw: EntryWriter = {
    sink = Stream.sticky(w, "tar"), deterministic = opts.deterministic == true,
  }
  return tw
end

return Tar
