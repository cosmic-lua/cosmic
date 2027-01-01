--- Pull and push byte streams. `tar`, `zip`, and `archive` build on this abstraction to walk an archive or compressed
--- body in bounded memory, one chunk at a time, whether the bytes come from a string, a descriptor, or a
--- decompressor.
---
--- A Reader's `read` returns a non-empty chunk of at most `max_bytes` bytes, `false` at end of file, or nil and a
--- [`Failure`]. When `max_bytes` is omitted, `read` returns a chunk of whatever size suits that Reader (the rest of a
--- string, or 64 KiB of a file). Failures are sticky: every later `read` returns the same failure rather than a
--- spurious end of file.
---
--- A Writer's `write` takes one chunk at a time. `close` commits what was written, and `abort` discards it where
--- applicable (a [`Stream.create`] file is never renamed into place). Calling `write` after `close` or `abort` fails.
---
--- `write`, `close`, `abort`, `skip`, and `sync` return `true`, or nil and a [`Failure`]. Every constructor provides
--- `close` (and every Writer provides `abort`), even when it is a no-op. Both are safe to call more than once, so a
--- caller never needs to check which kind of stream it holds. [`Stream.lines`] reads a Reader a line at a time.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local type Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Poll = require("cosmic.poll")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

local record Stream
  interface Reader
    --- Returns the next chunk of at most `max_bytes` bytes, `false` at the end, or nil and a [`Failure`]. See the
    --- module's description. A `max_bytes` below 1 raises in every Reader of this module instead of being read as the
    --- end of the stream.
    read: function(Reader, max_bytes?: integer): (Codec.Bytes | false) | (nil, Failure)
    --- Releases what the Reader holds. Safe to call more than once.
    close: function(Reader): (true) | (nil, Failure)

    --- Skips `n` bytes, failing if that would pass the end of the file. Present only on a Reader that can move
    --- forward without reading (such as one over a regular file). A caller checks for it and falls back to reading
    --- and discarding.
    skip?: function(Reader, n: integer): (true) | (nil, Failure)
  end

  --- What takes bytes a chunk at a time, and then keeps them (`close`)
  --- or discards them (`abort`); see the module's description.
  type Writer = Fs.Writer

  --- What [`Stream.create`] returns: a Writer that can also `sync`.
  type FileWriter = Fs.Staged

  --- Which direction of a [`Duplex`] its `shutdown` ends.
  enum Shutdown
    "read"
    "write"
    "both"
  end

  --- A connection read and written both ways, such as a [`Net.Conn`] or a connection from a [`cosmic.netstack`]
  --- stack. A module that only carries bytes between connections takes a Duplex without requiring the network.
  interface Duplex is Reader, Writer
    --- Sets how long each later read and write waits, in nanoseconds. Pass nil for no limit.
    set_timeout: function(Duplex, timeout_ns: integer?)
    --- Ends one direction of the connection, or both. Returns true, or nil and a failure.
    shutdown: function(Duplex, how: Shutdown): (true) | (nil, Failure)
  end

  --- Options for how [`Stream.from_fd`] and [`Stream.to_fd`] wait for a descriptor that has nothing to read or no
  --- room to write. A non-blocking descriptor waits through [`Poll.wait`], so other tasks in [`Poll.run`] run
  --- meanwhile. `timeout_ns` and `wait` need `nonblocking`. Asking for either on a blocking descriptor raises,
  --- because a blocking descriptor cannot be waited on in pieces.
  record FdOptions
    --- Whether the descriptor is in non-blocking mode (the caller set `O_NONBLOCK`), so a wait for it can be bounded.
    nonblocking?: boolean
    --- The total time in nanoseconds that one `read` or `write` may wait from when it is called, or nil for no limit.
    --- If time runs out, the call fails with a [`Failure`] of kind "timeout" and the stream stays usable. A timed-out
    --- read took nothing, and a timed-out write reports how much it wrote through `written` on [`Stream.FdWriter`]. A
    --- value outside what [`Poll.checked_ns`] allows raises.
    timeout_ns?: integer
    --- Waits in place of [`Poll.wait`], for a caller that waits on more than this descriptor (such as a supervisor
    --- servicing other pipes meanwhile). Called with the descriptor, the events wanted ([`sys.POLLIN`] or
    --- [`sys.POLLOUT`]), and the time left in nanoseconds (or nil for no limit). Returns true once the descriptor may
    --- be ready; the read or write tries again and waits again if it was not. Otherwise returns nil and a
    --- [`Failure`], which is returned as is. A failure of kind "timeout" or "cancelled" that no system call gave
    --- ([`Failure.timeout`], [`Failure.cancelled`], or [`Failure.of_words`] of a wait's words) ends the call and
    --- leaves the stream usable. Any other failure ends the stream for good.
    wait?: function(integer, integer, integer?): (true) | (nil, Failure)
  end

  --- What [`Stream.to_fd`] returns: a Writer that counts what the
  --- descriptor took.
  interface FdWriter is Writer
    --- Returns the total number of bytes the descriptor has taken from this Writer, including bytes from a write that
    --- later failed. After a write fails with kind "timeout", the difference from before the call is how much went,
    --- and `data:sub(went + 1)` is what is left to write.
    written: function(FdWriter): integer
  end

  --- An in-memory Writer that also hands back everything written to it.
  interface Collector is Writer
    --- Returns everything written so far.
    result: function(Collector): Codec.Bytes
  end

  --- A Writer that digests everything written to it.
  interface Hashing is Writer
    --- Returns the raw digest of everything written so far, or nil and a failure if the hasher could not finish. The
    --- Writer takes no more writes afterward, and later calls return the same result.
    digest: function(Hashing): (Codec.Bytes) | (nil, Failure)
  end

  --- What [`Stream.transform_writer`] takes beyond its two arguments.
  record TransformWriterOptions
    --- Number of writes whose output is held back, or 0 or nil for none. With `hold = n`, the output of a `write`
    --- reaches the underlying Writer only after `n` later writes are transformed without failing, or at `close`. On
    --- `close`, all held output is written with the codec's final output; if the codec fails, none of the held output
    --- is written. A stream of at most `n` writes that the codec rejects writes nothing at all. A longer stream may
    --- have written the output of every write except its last `n`.
    ---
    --- The limit counts caller writes, not bytes. A caller that wants a byte window held back must chunk its writes
    --- to that size (as `cosmic codec` does with [`Stream.read_up_to`]), because a short write uses one slot just
    --- like a long one. A write's output is held whole, whatever size it expands to and even if it is empty.
    ---
    --- Empty writes behave differently when `hold` is set: `write("")` is skipped without calling the codec, whereas
    --- without `hold` it still calls `update("")`. A negative `hold` raises.
    hold?: integer
  end

  --- The lines of a Reader, one at a time: see [`Stream.lines`].
  interface Lines
    --- Returns the next line without its "\n" or "\r\n", `false` after the last line, or nil and a [`Failure`] if
    --- the Reader fails or a line exceeds the limit. Later reads return the same failure. If the Reader fails with
    --- kind "timeout" or "cancelled", `next` returns nil and that failure and leaves the lines usable. Any partial
    --- line read so far is kept for the next read.
    next: function(Lines): (string | false) | (nil, Failure)
    --- Returns an iterator for a `for` loop over the remaining lines. The loop ends at the last line, a failure, a
    --- timeout, or a cancellation. Call `failure` afterward to check why it ended.
    each: function(Lines): function(): string?
    --- Returns why the lines ended early, or nil if they have not. After an `each` loop, nil means every line was
    --- read. After a read that timed out or was cancelled, this returns that failure until a later read returns a
    --- line or the end.
    failure: function(Lines): Failure?
    --- Returns the rest of the stream as a Reader, for protocols that switch from lines to bytes (a head, then a
    --- body). It yields the bytes already read ahead past the last line, then whatever the underlying Reader has
    --- after them. Closing the returned Reader closes the underlying Reader, as [`Stream.prepend`] does. Calling
    --- `rest` ends the lines. A later `next`, `each` or `rest` raises, because reading another line would take bytes
    --- the Reader already gave. After a failure, every read returns that failure. After the end, every read returns
    --- the end.
    rest: function(Lines): Reader
  end

  --- A format writer's hold on the Writer it writes to: see
  --- [`Stream.sticky`].
  interface Sticky
    --- Writes `data` to the Writer, failing as `fail` does when it
    --- cannot.
    put: function(Sticky, data: Codec.Bytes): (true) | (nil, Failure)
    --- Records `trouble` as the failure and aborts the Writer on the first call. A string becomes a [`Failure`], or
    --- "<name>: write failed" when it is "". Always returns nil and the recorded failure.
    fail: function(Sticky, trouble: string | Failure): (true) | (nil, Failure)
    --- Returns true while more may be written. Otherwise returns nil and the recorded failure, or "<name>: the writer
    --- is closed" once `close` or `abort` has run.
    usable: function(Sticky): (true) | (nil, Failure)
    --- Puts `trailer` and closes the Writer once. Returns nil and the recorded failure if one exists, or true if the
    --- Writer is already closed.
    close: function(Sticky, trailer: Codec.Bytes): (true) | (nil, Failure)
    --- Aborts the Writer unless it is closed or failed already.
    abort: function(Sticky): (true) | (nil, Failure)
  end

  --- One incremental transform, a chunk at a time: what
  --- [`Stream.transform`], [`Stream.transform_writer`] and
  --- [`Stream.run`] drive. [`cosmic.compress`]'s inflaters, deflaters
  --- and decoders are Transforms, and so are `cosmic codec`'s coders.
  --- Every call returns its output, or nil and a [`Failure`].
  ---
  --- `update(chunk, max_bytes?)` feeds `chunk` and returns the output
  --- that is ready, possibly "". A Transform that holds output back
  --- returns at most `max_bytes` bytes, when given; one that never
  --- holds output back returns it all. On bad input it returns nil
  --- and why, and the Transform is finished.
  ---
  --- [`finish()`] says no more input follows and returns what is left,
  --- or nil and why when the input ended where it could not (a
  --- compressed stream cut short). A driver calls it once, after the
  --- last `update`.
  ---
  --- [`pending()`] says whether some output is held back, which
  --- `update("")` then gives out. A decoder holds output back to bound
  --- what one call returns however far its input expands; a Transform
  --- that never does returns false. A driver drains it, calling
  --- `update("")` while [`pending()`] returns true, before it feeds more
  --- input or calls `finish`.
  interface Transform
    --- Feeds a chunk and returns the output that is ready, possibly "". Returns at most `max_bytes` bytes when the
    --- Transform holds output back.
    update: function(Transform, chunk: Codec.Bytes, max_bytes?: integer): (Codec.Bytes) | (nil, Failure)
    --- Ends the input and returns what is left.
    finish: function(Transform): (Codec.Bytes) | (nil, Failure)
    --- Returns whether `update("")` has more output to give.
    pending: function(Transform): boolean
  end

  --- What an archive entry is. A zip entry is a "file", a "dir", a
  --- "symlink", or "other" for a symlink whose target cannot be read.
  enum EntryKind
    "file"
    "dir"
    "symlink"
    --- A tar entry that names another entry of the archive as `linkpath`.
    "hardlink"
    --- Anything else: a device, a FIFO, a GNU sparse file (typeflag
    --- `S`, or pax `GNU.sparse.*` records), or a typeflag this module
    --- does not know. Its body, if any, is still skipped correctly.
    "other"
  end

  --- One entry of a tar or a zip, as [`cosmic.archive`] walks both. The
  --- interface lives here, not there, because Teal's interface
  --- conformance is nominal: [`cosmic.tar`] and [`cosmic.zip`] each
  --- declare their entry `is` it, and [`cosmic.archive`] requires them
  --- both.
  interface ArchiveEntry
    --- The entry's path as the archive stores it.
    path: string
    --- What the entry is.
    kind: EntryKind
    --- The permission bits (the low 12); 0 for a zip entry whose tool
    --- recorded none.
    mode: integer
    --- The body's size in bytes, uncompressed. A zip symlink's body is its
    --- target, so its size is the target's length; a tar symlink's is 0.
    size: integer
    --- The modification time, in Unix epoch seconds.
    mtime: integer
    --- A symlink's or hardlink's target; "" otherwise.
    linkpath: string
    --- Returns a reader for the entry's body. Read it before asking for the next entry. A tar body cannot be read
    --- after that, and no body can be read once the reader is closed. An entry from [`Archive.list`] cannot be
    --- opened.
    open: function(ArchiveEntry): (Reader) | (nil, Failure)
  end

  --- The entries of a tar or a zip, one at a time: what
  --- [`cosmic.tar`]'s and [`cosmic.zip`]'s readers are, and what
  --- [`Archive.open`] returns.
  interface ArchiveReader
    --- Returns the next entry, `false` at the end, or nil and a Failure. For a compressed tar, reaching the end also
    --- runs the decompressor to the end of its stream, so a truncated or corrupt stream fails here instead of passing
    --- as a complete archive.
    next: function(ArchiveReader): (ArchiveEntry | false) | (nil, Failure)
    --- Closes the file or stream the archive is read from.
    close: function(ArchiveReader): (true) | (nil, Failure)
  end

  --- How an archive stores an entry's bytes where it has the choice:
  --- "deflate" compresses them (zip's method 8), "zstd" compresses them
  --- as Zstandard (method 93), "store" keeps them as they are (method 0).
  enum EntryMethod
    "deflate"
    "store"
    "zstd"
  end

  --- Options for an entry in [`ArchiveWriter`]. Every field is optional. A format uses the fields it supports and
  --- ignores the rest: a tar has no `method`, and a zip ignores the size of a string body. [`Zip.EntryOptions`] is
  --- this type, so a zip writer is an [`ArchiveWriter`] and accepts the same options.
  record EntryOptions
    --- The permission bits (the low 12 are written). Defaults to 0644
    --- for a file, 0755 for a directory and 0777 for a symlink.
    mode?: integer
    --- Modification time in Unix epoch seconds. Defaults to the archive's zero: 0 for a tar and 1980-01-01 for a zip.
    --- When the writer is `deterministic`, it ignores this field and uses that zero. A zip stores a time from 1970 to
    --- 2038 to the second in UTC in an extra field. For other times, or for readers that ignore the extra field, a
    --- zip also stores a DOS date and time in UTC. DOS times step by two seconds, and a time outside 1980 through
    --- 2107 clamps to the nearer end.
    mtime?: integer
    --- The body's size for a [`Stream.Reader`] body. Required by a tar, because its header states the size before the
    --- body. Optional for a zip, and ignored for a string body (whose length is its size). A zip entry known to reach
    --- 2 GiB must set `size`, because its local header must announce zip64 before reading the body. When `size` is
    --- set, the body must be that exact length or the write fails. A non-integer or negative `size` raises, whatever
    --- the body.
    size?: integer
    --- "deflate" (the default), "store" or "zstd". Only a zip's
    --- [`add_file`] reads it: a directory and a symlink are stored, and
    --- a tar has no method.
    method?: EntryMethod
  end

  --- The common writer interface implemented by [`cosmic.tar`] and [`cosmic.zip`], so code that packs a tree works
  --- with both. Once any call fails, the underlying [`Stream.Writer`] is aborted and every later call, including
  --- `close`, returns that failure, so a half-written archive is never committed. A call after `close` fails too.
  interface ArchiveWriter
    --- Adds a regular file at `path` with `data` as its body. A
    --- [`Stream.Reader`] body is read to `opts.size` bytes (to its end, when
    --- the format allows no size), and is not closed. Returns `true`,
    --- or nil and a Failure.
    add_file: function(ArchiveWriter, path: string, data: Codec.Bytes | Reader, opts?: EntryOptions): (true) | (nil, Failure)
    --- Adds a directory entry at `path`, to which a trailing `/` is
    --- added if missing. Returns `true`, or nil and a Failure.
    add_dir: function(ArchiveWriter, path: string, opts?: EntryOptions): (true) | (nil, Failure)
    --- Adds a symbolic link at `path` pointing at `target`. Returns
    --- `true`, or nil and a Failure.
    add_symlink: function(ArchiveWriter, path: string, target: string, opts?: EntryOptions): (true) | (nil, Failure)
    --- Writes the archive's end and closes the underlying [`Stream.Writer`],
    --- committing it. Returns `true`, or nil and a Failure.
    close: function(ArchiveWriter): (true) | (nil, Failure)
    --- Abandons the archive: aborts the underlying [`Stream.Writer`].
    abort: function(ArchiveWriter): (true) | (nil, Failure)
  end
end

local chunk_size = 1 << 16

local closed_reader <const> = "stream: the reader is closed"

local closed_writer <const> = "stream: the writer is closed"

-- How an object of this module is made. A Reader or Writer is a record
-- of its own, named for what it makes (`<Kind>Reader`, `<Kind>Writer`)
-- and implementing the public interface it is returned as, with its
-- metatable the snake-case name and `_mt` (`from_string_reader_mt`). Its
-- methods are defined once, on the record's own table, which an instance
-- reaches through `__index`; its state is in fields, so an object costs
-- one table, not a closure for each method. Teal limits how that is
-- written, for good:
--
-- * A record's `is` clause (not the `is` operator) takes only interfaces,
--   so a public type that a record here implements is an interface
--   (FdWriter, Collector, Hashing, Lines and Sticky), whatever fields it
--   documents.
-- * An interface method declared with an unnamed receiver
--   (`read: function(Reader, ...)`, as here) takes the interface itself,
--   and `function Rec:m` is checked against it as it stands, which a
--   method taking Rec is not. So a record redeclares each method it
--   defines as a field whose `self` is itself, and that redeclaration is
--   in turn checked against the interface's, which a `{string:any}` method
--   table would not be. Declared `read: function(self: Reader, ...)`, an
--   interface method takes whatever implements it and needs no
--   redeclaration.
-- * Each constructor builds its table into a local of the record's type
--   (`local r: Rec = setmetatable({ ... }, rec_mt)`), which is what checks
--   the literal's field names; a return type alone would not.
-- * Nothing catches a state field a constructor forgot, and a field read
--   while nil misses through `__index` on every access: a flag read on
--   every call (`closed`, `ended`) starts `false`, not nil.
-- * Only the interface's methods, and the documented extras (`written`,
--   `skip`, `each`, `digest`, `sync`), are declared on the record; a
--   helper is a `local function name(self: Rec, ...)` after it, so it is
--   no method an instance could be asked for.
-- * A method some instances lack is a field of those instances only
--   (`skip` on a Reader of a regular file), never of the shared table.

--- Raises, at the caller of a Reader's `read`, on a `max_bytes` below 1,
--- which would otherwise read as the end of the stream.
local function wanted(max_bytes?: integer)
  if max_bytes ~= nil and max_bytes < 1 then
    error("stream: read's max_bytes must be at least 1, got " .. tostring(max_bytes), 3)
  end
end

local class FromStringReader is Stream.Reader
  data: string
  --- The most bytes a read returns.
  most: integer
  mut at: integer
  mut closed: boolean

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    wanted(max_bytes)
    if self.closed then return nil, Failure.of_words(closed_reader) end
    local data, at = self.data, self.at
    if at > #data then return false end
    local want = max_bytes or (#data - at + 1)
    if want > self.most then want = self.most end
    -- Clamped before it is added, so a huge `max_bytes` cannot wrap `stop`.
    if want > #data - at + 1 then want = #data - at + 1 end
    local stop = at + want - 1
    self.at = stop + 1
    return data:sub(at, stop)
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end

  function skip(self, n: integer): (true) | (nil, Failure)
    if self.closed then return nil, Failure.of_words(closed_reader) end
    if n < 0 then return nil, Failure.of_words("stream: skip of a negative count") end
    -- Compared this way round, so a huge `n` cannot wrap `at + n`.
    if n > #self.data + 1 - self.at then
      self.at = #self.data + 1
      return nil, Failure.of_words("stream: skip past the end of the data")
    end
    self.at = self.at + n
    return true
  end
end

--- Returns a Reader over bytes already in memory. With `chunk`, no read returns more than `chunk` bytes, whatever its
--- `max_bytes`. This lets a test feed a [`Stream.Reader`] consumer a few bytes at a time, like a socket or pipe.
---
---     local r = Stream.from_string("abcdef", 4)
---     assert(r:read() == "abcd" and r:read() == "ef" and r:read() == false)
---
--- `chunk` is the most bytes a read returns, at least 1; none for no limit.
function Stream.from_string(s: Codec.Bytes, chunk?: integer): Stream.Reader
  if chunk ~= nil and chunk < 1 then
    error("stream: from_string's chunk is " .. tostring(chunk) .. ", not at least 1", 2)
  end
  local r: FromStringReader = { data = s, most = chunk or math.maxinteger, at = 1, closed = false }
  return r
end

--- Validates `opts` for [`Stream.from_fd`] and [`Stream.to_fd`], raising at `level` above the caller of this
--- function's caller.
local function fd_options(opts: Stream.FdOptions?, level: integer): Stream.FdOptions
  if opts == nil then return {} end
  Poll.checked_ns(opts.timeout_ns, "stream", "timeout_ns", level + 1)
  if (opts.timeout_ns ~= nil or opts.wait ~= nil) and opts.nonblocking ~= true then
    error("stream: timeout_ns and wait need nonblocking = true: a blocking descriptor " ..
        "cannot be waited on in pieces", level + 1)
  end
  -- A copy, so a field set after this check cannot go past it.
  return { nonblocking = opts.nonblocking, timeout_ns = opts.timeout_ns, wait = opts.wait }
end

--- Waits for `fd` to have `events` until `deadline` (nil for no limit),
--- through the caller's `wait` or [`Poll.wait`].
local function wait_for(fd: integer, events: integer, opts: Stream.FdOptions,
                        deadline: integer?): (true) | (nil, Failure)
  local left = Clock.left(deadline)
  local wait = opts.wait
  if wait ~= nil then return wait(fd, events, left) end
  return Poll.wait(fd, events, left)
end

--- Whether a failed wait leaves its stream as it was: a deadline, a
--- cancelled task or a caught signal took nothing, so the call may be
--- made again.
local function resumable(why: Failure): boolean
  return why.errno == 0 and (why.kind == "timeout" or why.kind == "cancelled")
end

-- Closes the descriptor the Reader owns, once.
local function release(self: FdReader): (true) | (nil, Failure)
  if self.released or not self.owned then return true end
  self.released = true
  return Fs.from_fd(self.fd):close()
end

local class FdReader is Stream.Reader
  fd: integer
  -- Whether the Reader closes the descriptor once, at end of file or at `close`, whichever comes first.
  owned: boolean
  mut released: boolean
  opts: Stream.FdOptions
  -- `ended` is a clean end of file (reads keep returning it); `closed`
  -- is an explicit close (reads fail); `failed` is a sticky error.
  mut ended: boolean
  mut closed: boolean
  mut failed?: Failure
  -- The file's size, which `skip` checks the new position against; set
  -- with `skip`, only on a regular file.
  mut size?: integer
  skip?: function(FdReader, n: integer): (true) | (nil, Failure)

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    wanted(max_bytes)
    local failed = self.failed
    if failed then return nil, failed end
    if self.closed then return nil, Failure.of_words(closed_reader) end
    if self.ended then return false end
    local fd, opts = self.fd, self.opts
    local timeout = opts.timeout_ns
    local deadline = Clock.deadline(timeout)
    while true do
      local data, trouble, errno = sys.read(fd, max_bytes or chunk_size)
      if data ~= nil then
        if #data > 0 then return data end
        self.ended = true
        local _, _ = release(self)
        return false
      end
      if errno ~= sys.EAGAIN and errno ~= sys.EINTR then
        local why = if trouble ~= "" then trouble else "stream: read failed" end
        local failure = Failure.broken(errno, why)
        self.failed = failure
        return nil, failure
      end
      local ready, why = wait_for(fd, sys.POLLIN, opts, deadline)
      if ready == nil then
        if resumable(why) then return nil, why end
        self.failed = why
        return nil, why
      end
    end
  end

  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    return release(self)
  end
end

-- Only a regular file can seek, so `skip` is set as a field on its Reader rather than as a shared method. A pipe or
-- socket reads and discards instead, which a caller tests for.
local function file_skip(self: FdReader, n: integer): (true) | (nil, Failure)
  local failed = self.failed
  if failed then return nil, failed end
  if self.closed then return nil, Failure.of_words(closed_reader) end
  if n == 0 then return true end
  if self.ended then
    local why = "stream: skip past the end of the file"
    local failure = Failure.of_words(why)
    self.failed = failure
    return nil, failure
  end
  local at, trouble, errno = sys.lseek(self.fd, n, sys.SEEK_CUR)
  if at == nil then
    local failure = Failure.broken(errno, trouble)
    self.failed = failure
    return nil, failure
  end
  -- lseek can move past the end of the file, so the cached size checks whether the skip went past the end. Re-stat
  -- only when that check fails, in case the file grew.
  local size = assert(self.size)
  if at > size then
    local now, _ = sys.fstat(self.fd)
    if now ~= nil then
      size = now.size
      self.size = size
    end
    if at > size then
      local why = "stream: skip past the end of the file"
      local failure = Failure.of_words(why)
      self.failed = failure
      return nil, failure
    end
  end
  return true
end

local function make_fd_reader(fd: integer, owned: boolean, opts: Stream.FdOptions): Stream.Reader
  local st, _ = sys.fstat(fd)
  local size = if st ~= nil and st.kind == "file" then st.size else nil end
  local r: FdReader = { fd = fd, owned = owned, released = false, opts = opts,
    ended = false, closed = false, failed = nil, size = size,
    skip = if size ~= nil then file_skip else nil end }
  return r
end

--- Returns a Reader over an already-open descriptor. The descriptor is not closed at end of file or by `close`; use
--- [`Stream.open`] for a Reader that owns the file it reads. Over a regular file, the Reader can `skip`.
---
--- On a descriptor in non-blocking mode, a read that finds no data waits for it, as [`Stream.FdOptions`] describes.
--- Only with `opts.nonblocking` set may `opts.timeout_ns` bound that wait. If the wait times out, the read fails with
--- a [`Failure`] of kind "timeout" and may be called again. A deadline or a cancelled task is the only failure that
--- is not sticky.
---
---     local r = Stream.from_fd(fd, { nonblocking = true, timeout_ns = Clock.ms(50) })
---     local chunk, why = r:read()
---     if chunk == nil and why.kind == "timeout" then print("nothing for 50 ms") end
function Stream.from_fd(fd: integer, opts?: Stream.FdOptions): Stream.Reader
  return make_fd_reader(fd, false, fd_options(opts, 2))
end

--- Returns a Reader over the file at `path`, closing it at end of file or at `close`, whichever comes first. Over a
--- regular file, the Reader can `skip`. If the file cannot be opened, returns [`Fs.open_read`]'s Failure with its
--- errno and path kept.
function Stream.open(path: string): (Stream.Reader) | (nil, Failure)
  local file, trouble = Fs.open_read(path)
  if file == nil then return nil, trouble end
  -- The Reader owns the descriptor from here, and closes it.
  return make_fd_reader(file:release(), true, {})
end

-- Runs one step of the codec and returns its next batch of output (possibly ""), or nil and a Failure from the codec
-- or the source. A decoder returns a bounded batch per call and reports `pending` while it still holds unexpanded
-- input. Draining that with `update("")` before reading more input keeps memory bounded however far the input
-- expands. `finish` runs once at end of source when nothing is pending, so it returns only the codec's small tail.
local function step(self: TransformReader): (string) | (nil, Failure)
  local codec = self.codec
  if codec:pending() then return codec:update("") end
  if self.at_eof then
    self.finished = true
    return codec:finish()
  end
  local chunk, trouble = self.source:read(chunk_size)
  if chunk == nil then return nil, trouble end
  if chunk == false then
    self.at_eof = true
    return ""
  end
  return codec:update(chunk)
end

local class TransformReader is Stream.Reader
  source: Stream.Reader
  codec: Stream.Transform
  -- `batch` holds the codec's last batch of output, and `at` is the offset of the next unread byte. Keeping an offset
  -- avoids shrinking `batch` on every read. A codec can return megabytes at once, and a caller reading small pieces
  -- (such as a tar header at a time) would otherwise copy the remaining batch on every read.
  mut batch: string
  mut at: integer
  mut at_eof: boolean
  mut finished: boolean
  mut failed?: Failure
  mut closed: boolean

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    wanted(max_bytes)
    local failed = self.failed
    if failed then return nil, failed end
    if self.closed then return nil, Failure.of_words(closed_reader) end
    while self.at > #self.batch and not self.finished do
      local out, trouble = step(self)
      if out == nil then
        -- A source that timed out or was cancelled gave the codec
        -- nothing, so a later read picks up where this one stopped.
        if trouble.kind == "timeout" or trouble.kind == "cancelled" then return nil, trouble end
        local why = if tostring(trouble) ~= "" then trouble else Failure.new("stream: codec failed") end
        self.failed = why
        self.batch, self.at = "", 1
        return nil, why
      end
      self.batch, self.at = out, 1
    end
    local batch, at = self.batch, self.at
    if at > #batch then return false end
    local want = max_bytes or chunk_size
    local avail = #batch - at + 1
    if want >= avail then
      local piece = if at == 1 then batch else batch:sub(at) end
      self.batch, self.at = "", 1
      return piece
    end
    self.at = at + want
    return batch:sub(at, at + want - 1)
  end

  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    self.batch, self.at = "", 1
    return self.source:close()
  end
end

--- Returns a Reader that pipes `reader` through `codec` ([`Stream.Transform`]). Each chunk from `reader` goes through
--- `codec:update`, and `codec:finish` runs once at `reader`'s end of file for whatever `codec` is still holding. A
--- codec error, or a `reader` Failure other than "timeout" or "cancelled", ends the Reader stickily. The Reader
--- returns any `reader` Failure unchanged. Closing the Reader closes `reader`.
function Stream.transform(reader: Stream.Reader, codec: Stream.Transform): Stream.Reader
  local r: TransformReader = { source = reader, codec = codec, batch = "", at = 1,
    at_eof = false, finished = false, failed = nil, closed = false, skip = nil }
  return r
end

local class LimitReader is Stream.Reader
  source: Stream.Reader
  mut left: integer
  mut closed: boolean

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    wanted(max_bytes)
    if self.closed then return nil, Failure.of_words(closed_reader) end
    if self.left <= 0 then return false end
    local want = max_bytes or chunk_size
    if want > self.left then want = self.left end
    local chunk, trouble = self.source:read(want)
    if chunk == nil then return nil, trouble end
    if chunk == false then return false end
    self.left = self.left - #chunk
    return chunk
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end
end

--- Returns a Reader that yields at most `n` bytes from `reader` and then ends, no matter how much `reader` still has.
--- Closing the Reader does not close `reader`, because more data usually remains in `reader`.
function Stream.limit(reader: Stream.Reader, n: integer): Stream.Reader
  local r: LimitReader = { source = reader, left = n, closed = false, skip = nil }
  return r
end

local class PrependReader is Stream.Reader
  prefix: string
  source: Stream.Reader
  mut at: integer
  mut closed: boolean

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    wanted(max_bytes)
    if self.closed then return nil, Failure.of_words(closed_reader) end
    local prefix, at = self.prefix, self.at
    if at <= #prefix then
      -- Held to what is left first: a huge `max_bytes` would overflow where it is added to.
      local want = math.min(max_bytes or math.maxinteger, #prefix - at + 1)
      local chunk = prefix:sub(at, at + want - 1)
      self.at = at + #chunk
      return chunk
    end
    return self.source:read(max_bytes)
  end

  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    return self.source:close()
  end
end

--- Returns a Reader that yields `prefix` first and then the rest of `reader`. Use this to put back bytes already read
--- from `reader`, so a caller can inspect the start of a stream (for example, to detect its format) without losing
--- them. Closing the Reader closes `reader`. The Reader does not support `skip`.
function Stream.prepend(prefix: Codec.Bytes, reader: Stream.Reader): Stream.Reader
  local r: PrependReader = { prefix = prefix, source = reader, at = 1,
    closed = false, skip = nil }
  return r
end

--- Reads up to `n` bytes, or what is left if the stream ends first. An empty string "" means a clean end of the
--- stream, and fewer than `n` bytes mean a truncated stream. If `reader` fails, this returns nil and `reader`'s own
--- Failure with its kind kept, dropping any bytes already read. A "timeout" from a non-blocking [`Stream.from_fd`]
--- stays a "timeout", and a later read does not resume this one.
---
---     local head = assert(Stream.read_up_to(reader, 4))
---     if #head < 4 then print("shorter than a header") end
function Stream.read_up_to(reader: Stream.Reader, n: integer): (Codec.Bytes) | (nil, Failure)
  if n <= 0 then return "" end
  local first, trouble = reader:read(n)
  if first == nil then return nil, trouble end
  if first == false then
    return ""
  end
  if #first >= n then return first end
  local parts: mut {string} = { first }
  local got = #first
  while got < n do
    local chunk, rtrouble = reader:read(n - got)
    if chunk == nil then return nil, rtrouble end
    if chunk == false then
      break
    end
    parts[#parts + 1] = chunk
    got = got + #chunk
  end
  return table.concat(parts)
end

--- Reads and returns exactly `n` bytes. Returns nil and a Failure if the stream ends first or `reader` fails; on a
--- `reader` failure, it returns the Reader's own Failure, as [`Stream.read_up_to`] does.
function Stream.read_exact(reader: Stream.Reader, n: integer): (Codec.Bytes) | (nil, Failure)
  local data, trouble = Stream.read_up_to(reader, n)
  if data == nil then return nil, trouble end
  if #data < n then
    return nil, Failure.new("stream: truncated: wanted " .. String.counted(n, "byte") ..
        ", got " .. tostring(#data))
  end
  return data
end

--- Moves `reader` forward `n` bytes: with its `skip` when it has one,
--- by reading and discarding otherwise. Returns `true`, or nil and
--- a Failure when the stream ends first or fails.
function Stream.skip(reader: Stream.Reader, n: integer): (true) | (nil, Failure)
  if n <= 0 then return true end
  if reader.skip ~= nil then return reader:skip(n) end
  local left = n
  while left > 0 do
    local want = left
    if want > chunk_size then want = chunk_size end
    local chunk, trouble = reader:read(want)
    if chunk == nil then return nil, trouble end
    if chunk == false then
      return nil, Failure.new("stream: truncated: skipping " .. String.counted(n, "byte"))
    end
    left = left - #chunk
  end
  return true
end

--- Reads `reader` to its end of file and returns all bytes as one string. If `reader` fails, returns nil and the
--- Reader's own Failure with its kind kept. Use this for bounded, whole-file reads; a streaming caller calls
--- [`Reader.read`] in a loop or uses `copy` to a Writer.
function Stream.read_all(reader: Stream.Reader): (Codec.Bytes) | (nil, Failure)
  local parts: mut {string} = {}
  while true do
    local chunk, trouble = reader:read()
    if chunk == nil then return nil, trouble end
    if chunk == false then
      -- A stream given in one piece is that piece, not a copy.
      return if #parts == 1 then parts[1]! else table.concat(parts) end
    end
    parts[#parts + 1] = chunk
  end
end

--- Reads `reader` to its end if at most `n` (0 or more) bytes remain, and reports whether the stream went past `n`.
--- Returns all bytes and `false` if the stream ends within `n` bytes, or the first `n` bytes and `true` if it is
--- longer. It reads at most one byte past `n` to tell the two apart, and drops that byte along with the rest of a
--- longer stream. If `reader` fails, returns nil and the Reader's own Failure, as [`Stream.read_up_to`] does. Does
--- not close `reader`.
---
---     local body, over = assert(Stream.read_at_most(reader, 1024))
---     if over then print("longer than 1024 bytes") end
function Stream.read_at_most(reader: Stream.Reader, n: integer): (Codec.Bytes, boolean) | (nil, Failure)
  -- No string is longer than `math.maxinteger`, and one more would raise.
  local most = if n < math.maxinteger then n + 1 else n end
  local data, trouble = Stream.read_all(Stream.limit(reader, most))
  if data == nil then return nil, trouble end
  if #data > n then return data:sub(1, n), true end
  return data, false
end

local class StickyWriter is Stream.Sticky
  writer: Stream.Writer
  name: string
  mut closed: boolean
  mut failed?: Failure

  function fail(self, trouble: string | Failure): (true) | (nil, Failure)
    local failed = self.failed
    if failed == nil then
      if trouble is string then
        failed = Failure.new(if trouble ~= "" then trouble else self.name .. ": write failed" end)
      elseif tostring(trouble) == "" then
        failed = Failure.new(self.name .. ": write failed")
      else
        failed = trouble
      end
      self.failed = failed
      local _, _ = self.writer:abort()
    end
    return nil, failed
  end

  function put(self, data: string): (true) | (nil, Failure)
    local ok, trouble = self.writer:write(data)
    if not ok then return self:fail(trouble) end
    return true
  end

  function usable(self): (true) | (nil, Failure)
    local failed = self.failed
    if failed then return nil, failed end
    if self.closed then return nil, Failure.new(self.name .. ": the writer is closed") end
    return true
  end

  function close(self, trailer: string): (true) | (nil, Failure)
    local failed = self.failed
    if failed then return nil, failed end
    if self.closed then return true end
    self.closed = true
    local ok, trouble = self:put(trailer)
    if not ok then return nil, trouble end
    local closed, why = self.writer:close()
    if not closed then
      self.failed = why
      return nil, why
    end
    return true
  end

  function abort(self): (true) | (nil, Failure)
    if self.closed or self.failed ~= nil then return true end
    self.closed = true
    return self.writer:abort()
  end
end

--- Returns a sticky Writer wrapper over `w`, as used by [`cosmic.tar`] and [`cosmic.zip`]. The first failing write
--- aborts `w`, and every later write (including `close`) returns that same failure. `name` prefixes any failure
--- messages the wrapper creates itself.
function Stream.sticky(w: Stream.Writer, name: string): Stream.Sticky
  local s: StickyWriter = { writer = w, name = name, closed = false, failed = nil }
  return s
end

local default_line_limit <const> = 1 << 20

local rested <const> = "stream: these lines ended at `rest`; read the Reader it gave"

-- Returned by `rest` when the source Reader has nothing left to read. Every read returns `why` (or end of file if
-- `why` is nil), and `close` closes the source Reader.
local class SpentReader is Stream.Reader
  source: Stream.Reader
  why?: Failure
  mut closed: boolean

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    wanted(max_bytes)
    if self.closed then return nil, Failure.of_words(closed_reader) end
    local why = self.why
    if why ~= nil then return nil, why end
    return false
  end

  function close(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed = true
    return self.source:close()
  end
end

--- The byte "\r", which a line that ends in "\r\n" does not keep.
local CR <const> = 13

local function too_long(self: LineReader): Failure
  return Failure.new("stream: a line is longer than " .. String.counted(self.limit, "byte"))
end

-- Ends the lines with `failure`, which every later read returns too.
local function fail(self: LineReader, failure: Failure): Failure
  self.failed = failure
  self.chunk, self.at, self.parts, self.held = "", 1, {}, 0
  return failure
end

local class LineReader is Stream.Lines
  source: Stream.Reader
  limit: integer
  -- `chunk` is the last chunk read, consumed from offset `at`. `parts` holds pieces of a line whose "\n" has not
  -- arrived yet (`held` bytes total); joining them once "\n" arrives keeps multi-chunk lines linear.
  mut chunk: string
  mut at: integer
  -- Whether `chunk` has a "\r". Without this, a check of each line's last byte makes `each` a fifth slower.
  mut returns: boolean
  mut parts: mut {string}
  mut held: integer
  mut ended: boolean
  -- What every read returns once it is set: the Reader's own failure, its kind kept.
  mut failed?: Failure
  -- A timeout or cancel failure from the last read, which may be retried. Nil after a read that did not pause.
  mut paused?: Failure
  -- Set once `rest` has given the stream away.
  mut rested: boolean

  function next(self): (string | false) | (nil, Failure)
    if self.rested then error(rested, 2) end
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    self.paused = nil
    local limit = self.limit
    while true do
      local chunk, at = self.chunk, self.at
      local newline = chunk:find("\n", at, true)
      if newline ~= nil then
        if self.held + newline - at > limit then return nil, fail(self, too_long(self)) end
        local line = chunk:sub(at, newline - 1)
        self.at = newline + 1
        if self.held > 0 then
          self.parts[#self.parts + 1] = line
          line = table.concat(self.parts)
          self.parts, self.held = {}, 0
        end
        -- Checked on the joined line, because a chunk may end between the "\r" and the "\n".
        if line:byte(-1) == CR then line = line:sub(1, -2) end
        return line
      end
      if at <= #chunk then
        self.held = self.held + #chunk - at + 1
        if self.held > limit then return nil, fail(self, too_long(self)) end
        table.insert(self.parts, if at == 1 then chunk else chunk:sub(at) end)
      end
      self.chunk, self.at = "", 1
      if self.ended then
        if self.held == 0 then return false end
        local line = table.concat(self.parts)
        self.parts, self.held = {}, 0
        return line
      end
      -- A Reader's read returns a non-empty chunk, `false` or nil, so each round moves.
      local read, trouble = self.source:read(chunk_size)
      if read == nil then
        -- A deadline or a cancelled task took nothing: what is held stays, for the next read.
        -- A wait that ran out or was cancelled resumes; a caught signal
        -- ("interrupted", also of kind "cancelled") does not.
        if trouble.message == Poll.TIMEOUT or trouble.message == Poll.CANCELLED then
          self.paused = trouble
          return nil, trouble
        end
        return nil, fail(self, trouble)
      elseif read == false then
        self.ended = true
      else
        self.chunk = read
        self.returns = read:find("\r", 1, true) ~= nil
      end
    end
  end

  function each(self): function(): string?
    if self.rested then error(rested, 2) end
    return function(): string?
      -- Fast path: when the current chunk contains "\n" and nothing is held from earlier chunks, slice the line here
      -- without calling `next`. Most lines hit this path, and avoiding the call saves a third of the time per line.
      if self.held == 0 and self.failed == nil and not self.rested then
        local chunk, at = self.chunk, self.at
        local newline = chunk:find("\n", at, true)
        if newline ~= nil and newline - at <= self.limit then
          self.at = newline + 1
          self.paused = nil
          local last = newline - 1
          if self.returns and last >= at and chunk:byte(last) == CR then last = last - 1 end
          return chunk:sub(at, last)
        end
      end
      local line, _ = self:next()
      if line == false then return nil end
      return line
    end
  end

  function failure(self): Failure?
    return self.failed or self.paused
  end

  function rest(self): Stream.Reader
    if self.rested then error(rested, 2) end
    self.rested = true
    -- `parts` is empty after a read that returned, but holds the start of
    -- a line when the Reader raised in the middle of one.
    local ahead = table.concat(self.parts) .. self.chunk:sub(self.at)
    self.chunk, self.at, self.parts, self.held = "", 1, {}, 0
    if self.failed ~= nil or self.ended then
      local spent: SpentReader = { source = self.source, why = self.failed,
        closed = false, skip = nil }
      return Stream.prepend(ahead, spent)
    end
    return Stream.prepend(ahead, self.source)
  end
end

--- Returns the lines of `reader`, read a chunk at a time. Each line ends at "\n" or "\r\n", which the line
--- does not include, so the blank line that ends an HTTP head is "". Any other "\r" stays on its line. A non-empty
--- trailing piece after the last "\n" is also a line, so "a\nb\n" and "a\nb" both yield two lines. Unlike
--- [`String.lines`], which splits a text so that it can be joined again, text ending in "\n" has no empty last line,
--- and "" has no lines. A line longer than `max_bytes` bytes (1 MiB by default, counting a "\r" before its "\n")
--- fails rather than growing without bound. A `max_bytes` under 1 raises. Does not close `reader`.
---
--- The line reader reads `reader` ahead a chunk at a time and holds bytes past the last line returned, so `reader`
--- has already moved past them. A protocol that switches from lines to bytes (such as headers followed by a body of
--- known length) reads the bytes from [`Lines.rest`], never from `reader`. Bytes already read ahead would not appear
--- on `reader`, and a read on `reader` would wait forever.
---
---     local reader = assert(Stream.open("log.txt"))
---     local lines = Stream.lines(reader)
---     for line in lines:each() do print(line) end
---     assert(lines:failure() == nil, lines:failure())
---     assert(reader:close())
function Stream.lines(reader: Stream.Reader, max_bytes?: integer): Stream.Lines
  local limit = max_bytes or default_line_limit
  if limit < 1 then
    error("stream: max_bytes must be at least 1", 2)
  end
  local lines: LineReader = { source = reader, limit = limit,
    chunk = "", at = 1, returns = false, parts = {}, held = 0, ended = false, failed = nil, paused = nil,
    rested = false }
  return lines
end

--- Copies `reader` to `writer` until `reader`'s end of file and returns the number of bytes copied. Closes neither
--- side, so on failure the caller decides whether to `abort` or `close` `writer`. To cap a copy, copy
--- `Stream.limit(reader, max_bytes + 1)` and compare the count with `max_bytes`; a count above `max_bytes` means the
--- source had more data.
function Stream.copy(reader: Stream.Reader, writer: Stream.Writer): (integer) | (nil, Failure)
  local total = 0
  while true do
    local chunk, trouble = reader:read(chunk_size)
    if chunk == nil then return nil, trouble end
    if chunk == false then return total end
    total = total + #chunk
    local ok, wtrouble = writer:write(chunk)
    if not ok then return nil, wtrouble end
  end
end

--- How long a splice reads and drops what a side still sends once the other side takes nothing, and how long closing
--- each connection may take.
local LINGER_NS <const> = Clock.seconds(5)

--- One direction of a [`Stream.splice`].
local record Way
  --- The task that carries it, which the other direction may cancel.
  mut task?: Poll.Task
  --- Whether its source has sent everything.
  mut ended: boolean
  --- Whether its target refused a write, so that what it reads is dropped.
  mut drops: boolean
end

--- What the two directions of one [`Stream.splice`] share.
local record Spliced
  --- The monotonic time when either direction last moved a byte.
  mut moved_at: integer
  --- How long neither direction may move a byte, or nil for no limit.
  idle_ns?: integer
  --- The first read or write that failed.
  mut failed?: Failure
end

--- Ends what `side` is sent, then reads and drops what it sends until it ends or [`LINGER_NS`] passes. A connection that
--- closes with unread bytes is reset, and then `side` loses the end of what it was sent.
local function drain(side: Stream.Duplex)
  side:set_timeout(LINGER_NS)
  local _, _ = side:shutdown("write")
  local deadline = Clock.monotonic_ns() + LINGER_NS
  while true do
    local left = deadline - Clock.monotonic_ns()
    if left <= 0 then return end
    side:set_timeout(left)
    local data, _ = side:read(chunk_size)
    if data == nil or data == false then return end
  end
end

--- Carries `way`, the bytes from `from` to `to`, until `from` ends, then ends what `to` is sent. `other` is the
--- opposite direction. A side may answer and stop reading, so a refused write leaves `other` running. A broken read is
--- the end of `from` both ways, but `to` still gets what it was sent. A timeout aborts both connections.
local function carry(from: Stream.Duplex, to: Stream.Duplex, both: Spliced, way: Way, other: Way)
  local idle_ns = both.idle_ns
  local function cancel_other()
    local task = other.task
    if task ~= nil then task:cancel() end
  end
  local function timed_out(failure: Failure)
    both.failed = both.failed or failure
    cancel_other()
    local _, _ = from:abort()
    local _, _ = to:abort()
  end
  while true do
    from:set_timeout(if idle_ns ~= nil then math.max(both.moved_at + idle_ns - Clock.monotonic_ns(), 0) else nil end)
    local data, failure = from:read(chunk_size)
    if data == false then break end
    if data == nil then
      -- The other direction or the splice's own end cancelled this one.
      if failure.kind == "cancelled" then return end
      if failure.kind ~= "timeout" then
        both.failed = both.failed or failure
        cancel_other()
        drain(to)
        return
      end
      if idle_ns == nil or Clock.monotonic_ns() - both.moved_at >= idle_ns then
        return timed_out(failure)
      end
    elseif not way.drops then
      both.moved_at = Clock.monotonic_ns()
      to:set_timeout(idle_ns)
      local wrote, refused = to:write(data)
      if wrote ~= nil then
        both.moved_at = Clock.monotonic_ns()
      elseif refused.kind == "cancelled" then
        return
      elseif refused.kind == "timeout" then
        return timed_out(refused)
      else
        both.failed = both.failed or refused
        if other.ended then
          drain(from)
          return
        end
        way.drops = true
      end
    end
  end
  way.ended = true
  if other.drops then
    cancel_other()
    drain(to)
  else
    local _, _ = to:shutdown("write")
  end
end

--- Carries bytes both ways between `a` and `b` until both directions end, then closes both. This is the whole work of
--- a proxy or a port forwarder once it has the two connections:
---
---     Net.with_loopback(function(near: Net.Conn)
---       local far = assert(Net.dial("example.com", 80))
---       local _, _ = Stream.splice(near, far)
---     end, function(port: integer)
---       print(assert(Http.get("http://127.0.0.1:" .. tostring(port), { timeout_ns = Clock.seconds(10) })).status)
---     end)
---
--- When one side ends what it sends, `splice` ends what the other side is sent (`shutdown("write")`) and still carries
--- the answer. A side that never ends then holds the splice, and so does a connection that cannot be half closed (one
--- of a mounted `/net`), unless `idle_ns` is given. With it, the splice ends once neither direction has moved a byte
--- for `idle_ns` nanoseconds, or once a write has waited that long. With nil, there is no limit. Once one side breaks,
--- the other side is read for at most five seconds more. `splice` replaces the timeouts of both connections.
---
--- Returns true if both directions ended, or nil and the first [`Failure`]: a read or write that failed, kind "timeout"
--- after `idle_ns`, or kind "cancelled" if the calling task is cancelled. A side that breaks may still have answered,
--- and the other side then has that answer. No connection or task is left however `splice` ends, also if the calling
--- task is killed, so nothing of it holds up [`Poll.run`]. Both connections are aborted after a timeout, a cancel or a
--- kill, and closed otherwise. Raises in a coroutine that a task made, where [`Poll.spawn`] raises.
function Stream.splice(a: Stream.Duplex, b: Stream.Duplex, idle_ns?: integer): (true) | (nil, Failure)
  Poll.checked_ns(idle_ns, "stream", "idle_ns", 2)
  local both: Spliced = { moved_at = Clock.monotonic_ns(), idle_ns = idle_ns, failed = nil }
  Poll.within(function()
    local closed = false
    -- Aborted and not closed, because closing may wait to send what is queued, and a killed task cannot wait.
    local _ <close> = Defer.new(function()
      if not closed then local _, _ = a:abort() end
    end)
    local _ <close> = Defer.new(function()
      if not closed then local _, _ = b:abort() end
    end)
    local there: Way = { task = nil, ended = false, drops = false }
    local back: Way = { task = nil, ended = false, drops = false }
    local going = Poll.spawn(function() carry(a, b, both, there, back) end)
    local _ <close> = Defer.new(function() going:cancel() end)
    local coming = Poll.spawn(function() carry(b, a, both, back, there) end)
    local _ <close> = Defer.new(function() coming:cancel() end)
    there.task, back.task = going, coming
    for _, task in ipairs({ going, coming }) do
      local joined, cancelled = task:join()
      if not joined then
        both.failed = both.failed or cancelled
        return
      end
    end
    a:set_timeout(LINGER_NS)
    b:set_timeout(LINGER_NS)
    local _, _ = a:close()
    local _, _ = b:close()
    closed = true
  end)
  local failed = both.failed
  if failed ~= nil then return nil, failed end
  return true
end

--- Copies exactly `n` bytes from `reader` to `writer`, without reading past `n` bytes. Use this for a body whose size
--- a header states when more data follows in `reader`. Returns `true`, or nil and a Failure if `reader` ends before
--- `n` bytes, `reader` fails, or `writer` fails. Closes neither side.
---
---     local ok, why = Stream.copy_n(reader, writer, size)
---     if not ok then writer:abort() end
function Stream.copy_n(reader: Stream.Reader, writer: Stream.Writer, n: integer): (true) | (nil, Failure)
  local left = n
  while left > 0 do
    local want = left
    if want > chunk_size then want = chunk_size end
    local chunk, trouble = reader:read(want)
    if chunk == nil then return nil, trouble end
    if chunk == false then
      return nil, Failure.new("stream: truncated before its stated size: wanted " ..
          String.counted(n, "byte") .. ", got " .. tostring(n - left))
    end
    local ok, wtrouble = writer:write(chunk)
    if not ok then return nil, wtrouble end
    left = left - #chunk
  end
  return true
end

local class ToFdWriter is Stream.FdWriter
  fd: integer
  options: Stream.FdOptions
  mut closed: boolean
  mut failed?: Failure
  mut went: integer

  function write(self, data: string): (true) | (nil, Failure)
    if self.closed then return nil, Failure.of_words(closed_writer) end
    local failed = self.failed
    if failed then return nil, failed end
    local fd, options = self.fd, self.options
    local timeout = options.timeout_ns
    local deadline = Clock.deadline(timeout)
    local at = 0
    while at < #data do
      -- Handed in pieces of the string as it stands, never copied, so a
      -- non-blocking descriptor's deadline is checked between pieces.
      local put, trouble, errno = sys.write(fd, data, at + 1, chunk_size)
      if put ~= nil then
        if put == 0 then
          local why = "stream: write made no progress"
          local failure = Failure.of_words(why)
          self.failed = failure
          return nil, failure
        end
        at = at + put
        self.went = self.went + put
      elseif errno == sys.EAGAIN or errno == sys.EINTR then
        local ready, why = wait_for(fd, sys.POLLOUT, options, deadline)
        if ready == nil then
          if resumable(why) then return nil, why end
          self.failed = why
          return nil, why
        end
      else
        local failure = Failure.broken(errno, trouble)
        self.failed = failure
        return nil, failure
      end
    end
    return true
  end

  function written(self): integer
    return self.went
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end

  -- Nothing is written beyond `write`, so there is nothing for an abort to take back.
  function abort(self): (true) | (nil, Failure)
    return self:close()
  end
end

--- A Writer over an already-open descriptor. The descriptor is not
--- closed by this Writer's `close`; `abort` cannot take back what
--- already reached it. A `write` goes out whole: it writes until every
--- byte has gone, or fails. A failure is sticky, every later write
--- returning it, but for a deadline or a cancelled task, which leave
--- the Writer as it was. A write a signal interrupts is tried again.
---
--- A write that finds no room on a descriptor in non-blocking mode waits
--- for it, as [`Stream.FdOptions`] says, and where `opts.nonblocking` says
--- that it is in that mode, `opts.timeout_ns` bounds the whole call: it fails with a
--- Failure of kind "timeout" having written part of `data`, which `written`
--- counts, so the caller can write the rest, or give up knowing how
--- much of it went.
---
---     local w = Stream.to_fd(fd, { nonblocking = true, timeout_ns = Clock.seconds(5) })
---     local ok, why = w:write(body)
---     if not ok and why.kind == "timeout" then print(tostring(w:written()) .. " bytes went") end
function Stream.to_fd(fd: integer, opts?: Stream.FdOptions): Stream.FdWriter
  local w: ToFdWriter = { fd = fd, options = fd_options(opts, 2),
    closed = false, failed = nil, went = 0 }
  return w
end

--- Returns a Writer for a file at `path`. Bytes go to a temporary file in the same directory, renamed onto `path`
--- only when `close` succeeds, so a reader of `path` never sees a partial write. A write or close failure, or
--- `abort`, leaves `path` untouched and removes the temporary file. Any failure names `path`, never the temporary
--- file. Calls [`Fs.create`] (which describes the file options) and returns its Failure with its errno kept.
function Stream.create(path: string, mode?: integer): (Stream.FileWriter) | (nil, Failure)
  return Fs.create(path, mode)
end

local class CollectWriter is Stream.Collector
  mut parts: mut {string}
  mut closed: boolean

  function write(self, data: string): (true) | (nil, Failure)
    if self.closed then return nil, Failure.of_words(closed_writer) end
    self.parts[#self.parts + 1] = data
    return true
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end

  function abort(self): (true) | (nil, Failure)
    if not self.closed then self.parts = {} end
    self.closed = true
    return true
  end

  function result(self): string
    local whole = table.concat(self.parts)
    self.parts = { whole }
    return whole
  end
end

--- Returns a Writer that keeps all written bytes in memory. Use this when building a small body to pass elsewhere
--- (such as a request body) rather than writing to a file. `abort` drops the buffered bytes unless `close` was called
--- first.
function Stream.collect(): Stream.Collector
  local c: CollectWriter = { parts = {}, closed = false }
  return c
end

local class HashingWriter is Stream.Hashing
  hasher: Hash.Hasher
  mut closed: boolean
  mut result?: string
  mut failure?: Failure

  function write(self, data: string): (true) | (nil, Failure)
    if self.closed or self.result ~= nil then return nil, Failure.of_words(closed_writer) end
    self.hasher:update(data)
    return true
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end

  function digest(self): (string) | (nil, Failure)
    if self.result == nil and self.failure == nil then
      self.closed = true
      local digest, digest_trouble = self.hasher:digest()
      if digest == nil then
        self.failure = digest_trouble
        return nil, digest_trouble
      end
      self.result = digest
    end
    local result = self.result
    if result ~= nil then return result end
    return nil, self.failure or Failure.of_words(closed_writer)
  end

  function abort(self): (true) | (nil, Failure)
    return self:close()
  end
end

--- The hasher [`Stream.hashing`] digests through: the plain one, or the
--- HMAC under `key`.
local function hasher_for(algorithm: Hash.Algorithm, key?: string): (Hash.Hasher) | (nil, Failure)
  if key == nil then return Hash.hasher(algorithm) end
  return Hash.hmac_hasher(algorithm, key)
end

--- Returns a Writer that digests everything written to it under `algorithm`. Pair it with `tee` beside the
--- destination Writer to check a body against a published digest as it streams. When `key` is given, `digest` returns
--- the HMAC under `key` ([`Hash.hmac_hasher`]) instead of the plain digest. Returns nil and a Failure if the digest
--- cannot start, and raises on an unknown algorithm.
function Stream.hashing(algorithm: Hash.Algorithm, key?: Codec.Bytes): (Stream.Hashing) | (nil, Failure)
  local hasher, why = hasher_for(algorithm, key)
  if hasher == nil then return nil, why end
  local h: HashingWriter = { hasher = hasher, closed = false, result = nil, failure = nil }
  return h
end

local class TeeWriter is Stream.Writer
  first: Stream.Writer
  second: Stream.Writer

  function write(self, data: string): (true) | (nil, Failure)
    local ok, trouble = self.first:write(data)
    if not ok then return nil, trouble end
    return self.second:write(data)
  end

  function close(self): (true) | (nil, Failure)
    local ok, trouble = self.first:close()
    local ok2, trouble2 = self.second:close()
    if not ok then return nil, trouble end
    if not ok2 then return nil, trouble2 end
    return true
  end

  function abort(self): (true) | (nil, Failure)
    local _, _ = self.first:abort()
    local _, _ = self.second:abort()
    return true
  end
end

--- Returns a Writer that passes every chunk to `a` and then to `b`. `close` and `abort` also go to both.
function Stream.tee(a: Stream.Writer, b: Stream.Writer): Stream.Writer
  local w: TeeWriter = { first = a, second = b }
  return w
end

-- Writes `out` on, unless it is empty.
local function emit(self: TransformWriter, out: string): (true) | (nil, Failure)
  if #out == 0 then return true end
  return self.writer:write(out)
end

-- Feeds `data` to the codec and writes its output on, then keeps
-- draining while the codec says it is still holding output.
local function feed(self: TransformWriter, data: string): (true) | (nil, Failure)
  local codec, hold = self.codec, self.hold
  local parts: mut {string} = {}
  while true do
    local out, trouble = codec:update(data)
    if out == nil then return nil, trouble end
    if hold == 0 then
      local ok, why = emit(self, out)
      if not ok then return nil, why end
    else
      parts[#parts + 1] = out
    end
    if not codec:pending() then break end
    data = ""
  end
  if hold == 0 then return true end
  local held = self.held
  table.insert(held, table.concat(parts))
  -- This write went through: the oldest held write is now safe to release.
  if #held > hold then
    -- `hold` is at least 1 here, so a held write is there to release.
    local oldest = Array.at(held, 1)
    table.remove(held, 1)
    return emit(self, oldest)
  end
  return true
end

local class TransformWriter is Stream.Writer
  writer: Stream.Writer
  codec: Stream.Transform
  hold: integer
  mut closed: boolean
  mut failed?: Failure
  -- With `hold`, one entry per write: its output, in order.
  mut held: mut {string}

  function write(self, data: string): (true) | (nil, Failure)
    if self.closed then return nil, Failure.of_words(closed_writer) end
    local failed = self.failed
    if failed then return nil, failed end
    if self.hold > 0 and #data == 0 then return true end
    local ok, trouble = feed(self, data)
    if not ok then
      self.failed, self.held = trouble, {}
      return nil, trouble
    end
    return true
  end

  function abort(self): (true) | (nil, Failure)
    if self.closed then return true end
    self.closed, self.held = true, {}
    return self.writer:abort()
  end

  function close(self): (true) | (nil, Failure)
    if self.closed then
      local failed = self.failed
      if failed then return nil, failed end
      return true
    end
    self.closed = true
    if not self.failed then
      local out, trouble = self.codec:finish()
      if out == nil then
        self.failed = trouble
      else
        self.held[#self.held + 1] = out
        local ok, why = emit(self, table.concat(self.held))
        if not ok then self.failed = why end
      end
    end
    self.held = {}
    local failed = self.failed
    if failed then
      local _, _ = self.writer:abort()
      return nil, failed
    end
    local ok, why = self.writer:close()
    if not ok then
      self.failed = why
      return nil, why
    end
    return true
  end
end

--- Returns a Writer that pipes each written chunk through a [`Stream.Transform`] before passing it to `writer`.
--- `close` flushes the codec's last bytes with `codec:finish` and closes `writer`, or aborts `writer` if the codec or
--- a write fails. `abort` aborts `writer` without finishing the codec.
---
--- After each write and before `finish`, the writer drains a decoder's held output (`update("")` while
--- [`pending()`]). This keeps each write to `writer` bounded however far the input expands. That bound holds only
--- without `hold`. With `hold`, each write's drained output is held and written whole, and `close` writes everything
--- held together with the codec's last output in one write.
---
--- `opts.hold = n` holds back the output of the last `n` writes, so a refusal before `n` more writes go through
--- leaves `writer` untouched (see [`Stream.TransformWriterOptions`]). A codec that fails (an invalid character at one
--- write, or a truncated stream at `close`) then takes back what it would have let out:
---
---     local w = Stream.transform_writer(out, decoder, { hold = 1 })
---     assert(w:write(first_chunk))   -- nothing reaches `out` yet
---     assert(w:close())              -- the decoded bytes, or `out` aborted
function Stream.transform_writer(writer: Stream.Writer, codec: Stream.Transform,
                                 opts?: Stream.TransformWriterOptions): Stream.Writer
  local hold = if opts ~= nil then opts.hold or 0 else 0 end
  if hold < 0 then
    error("stream: hold must be at least 0", 2)
  end
  local w: TransformWriter = { writer = writer, codec = codec, hold = hold,
    closed = false, failed = nil, held = {} }
  return w
end

--- Drives `t` over all of `data` and returns everything it produces: `t:update(data)`, `update("")` while `t` holds
--- output back, then `t:finish()`. If `max_bytes` is given and the output exceeds it, the call fails and names the
--- bound, so a small input that expands greatly cannot fill memory. A `max_bytes` below 0 raises. This call finishes
--- `t` on success or leaves it unfinished on failure. Do not reuse `t`. Any failure from `t` is returned as it is.
---
---     local gz = assert(Compress.encoder("gzip"))
---     local packed = assert(Stream.run(gz, text))
function Stream.run(t: Stream.Transform, data: Codec.Bytes, max_bytes?: integer): (Codec.Bytes) | (nil, Failure)
  if max_bytes ~= nil and max_bytes < 0 then
    error("stream: max_bytes must be at least 0", 2)
  end
  local parts: mut {string} = {}
  local kept: integer = 0
  --- Keeps `out`, or returns why not when it takes the total past the bound.
  local function keep(out: string): string?
    kept = kept + #out
    parts[#parts + 1] = out
    if max_bytes ~= nil and kept > max_bytes then
      return "output is larger than " .. String.counted(max_bytes, "byte")
    end
    return nil
  end
  local input = data
  while true do
    local out, trouble = t:update(input)
    if out == nil then return nil, trouble end
    local over = keep(out)
    if over ~= nil then return nil, Failure.new("stream: " .. over) end
    if not t:pending() then break end
    input = ""
  end
  local last, finish_trouble = t:finish()
  if last == nil then return nil, finish_trouble end
  local last_over = keep(last)
  if last_over ~= nil then return nil, Failure.new("stream: " .. last_over) end
  return table.concat(parts)
end

return Stream
