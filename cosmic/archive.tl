--- One entry point over whatever archive format a file turns out to
--- be: detected from its first bytes, walked through a single entry
--- shape shared by tar (plain or compressed) and zip, and extracted to
--- a destination directory with the usual path-escape refusals a
--- caller expects from something unpacking bytes it did not write;
--- and written, the format chosen by the file's name, through the one
--- writer shape tar and zip share.

local Array = require("cosmic.array")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Compress = require("cosmic.compress")
local Failure = require("cosmic.failure")
local Stream = require("cosmic.stream")
local Tar = require("cosmic.tar")
local Zip = require("cosmic.zip")
local RelativeName = require("internal.cosmic.relative_name")
local String = require("cosmic.string")

--- What a function of this module returns when it refuses what it
--- read or was asked: nil and a Failure of `why` under the module's
--- name. A failure it met (an open's, a read's, a write's) is passed on
--- as it is.
local refuse <const> = Failure.refuser("archive")

local record Archive
  --- One entry of an archive, whichever format it came from: the
  --- [`Stream.ArchiveEntry`] that tar's and zip's entries are. Teal's
  --- interface conformance is nominal, so the interface is declared in
  --- [`cosmic.stream`], which [`cosmic.tar`] and [`cosmic.zip`] can
  --- require, and not here, where both are required.
  type Entry = Stream.ArchiveEntry

  --- What walks an archive's entries: the [`Stream.ArchiveReader`] that
  --- tar's and zip's readers are, declared in [`cosmic.stream`] for the
  --- reason [`Entry`] is.
  type Reader = Stream.ArchiveReader

  --- What writes an archive: the [`Stream.ArchiveWriter`] that tar's
  --- and zip's writers are, and what [`Archive.create`] returns,
  --- declared in [`cosmic.stream`] for the reason [`Entry`] is.
  type Writer = Stream.ArchiveWriter

  --- What [`Archive.create`] writes: a tar compressed with gzip or
  --- zstd, a plain tar, or a zip.
  enum Format
    "tar.gz"
    "tar.zst"
    "tar.xz"
    "tar.bz2"
    "tar"
    "zip"
  end

  record CreateOptions
    --- Writes every entry's time as the format's own zero, so the same
    --- calls make the same bytes, as [`Tar.WriterOptions`] and
    --- [`Zip.WriterOptions`] say.
    deterministic: boolean
  end

  --- What `extract` does with a symlink entry: "skip" leaves it out,
  --- "create" makes it (see ExtractOptions.links).
  enum Links
    "skip"
    "create"
  end

  record ExtractOptions
    --- A path prefix to drop from every path, whole components only,
    --- with or without a trailing `/`. An entry the prefix does not
    --- match is skipped.
    strip_prefix?: string
    --- A number of leading path components to drop from every path
    --- (tar's --strip-components), after `strip_prefix` when both are
    --- given. An entry that runs out of components is skipped; a
    --- negative count raises.
    strip_components?: integer
    --- Asked with a path already stripped; false skips the entry. Not
    --- asked about a symlink that `links` leaves out.
    filter?: function(string): boolean
    --- "skip" (the default) or "create". Created symlinks are made
    --- last, after every other entry, and nothing is ever written
    --- through one, so no symlink -- this archive's or one already in
    --- `dest` -- can redirect a write outside `dest`. A link's target
    --- may pass only through directories already extracted, never
    --- through another link or a name that does not exist yet.
    links?: Links
    --- Fails once more than this many entries would be written.
    --- Unlimited by default; a negative limit raises.
    max_entries?: integer
    --- Fails once the files written would hold more than this many bytes
    --- in all, counted as they are written and not from the sizes the
    --- archive records, so a body that expands far past its header's
    --- claim stops at the cap. 8 GiB by default; `math.maxinteger`
    --- lifts it. A negative or fractional limit raises.
    mut max_bytes?: integer
    --- Fails once one file would hold more than this many bytes, counted
    --- as `max_bytes` is. 1 GiB by default; `math.maxinteger` lifts it.
    --- A negative or fractional limit raises.
    mut max_entry_bytes?: integer
    --- The directory the entries will be put in, for entries unpacked
    --- apart from it: a staging directory that is later moved into this
    --- one. A symlink's target may also pass through its real
    --- directories, and an entry is refused as an extraction into it
    --- would refuse the entry: one whose path runs through a symlink
    --- or a file it holds, a file or link where it holds a directory,
    --- or a file where it holds a device, a FIFO, a socket or a link to
    --- one.
    --- Only looked at; nothing is written there.
    resolve_in?: string
  end
end

------------------------------------------------------------------
-- format detection
------------------------------------------------------------------

local GZIP_MAGIC <const> = "\31\139"
local XZ_MAGIC <const> = "\253" .. "7zXZ\0"
local BZIP2_MAGIC <const> = "BZh"
local ZSTD_MAGIC <const> = "\40\181\47\253"
local ZIP_MAGIC <const> = "PK\3\4"
local EMPTY_ZIP_MAGIC <const> = "PK\5\6"

local function detect(head: string): string
  if head:sub(1, 4) == ZIP_MAGIC or head:sub(1, 4) == EMPTY_ZIP_MAGIC then return "zip" end
  if head:sub(1, 2) == GZIP_MAGIC then return "gzip" end
  if head:sub(1, 6) == XZ_MAGIC then return "xz" end
  if head:sub(1, 3) == BZIP2_MAGIC then return "bzip2" end
  -- A zstd frame, or a skippable frame (0x184D2A50 to 0x184D2A5F,
  -- little-endian), which a parallel zstd writes ahead of its frames.
  local first = head:byte(1) or 0
  if head:sub(1, 4) == ZSTD_MAGIC or ((first & 0xf0) == 0x50 and head:sub(2, 4) == "\42\77\24") then
    return "zstd"
  end
  if #head >= 262 and head:sub(258, 262) == "ustar" then return "tar" end
  return "unknown"
end

------------------------------------------------------------------
-- readers
------------------------------------------------------------------

-- A reader here is made as cosmic/stream.tl's "How an object of this module
-- is made" says: a record of its own, with its methods on that record and
-- its state in fields.

--- How much of a compressed tar may be other than its entries' bodies, in
--- bytes unpacked: any amount up to `HEADERS_ALLOWED`, and past it
--- `HEADERS_AMPLIFICATION` for each byte of the file read so far. An entry's
--- header, long names and pax records all take time to read and memory to
--- list, and pack to almost nothing, and no limit on what is written counts
--- them. The headers of an ordinary tree pack well too, some 500 to 1 when
--- only the names differ, so the first is what 80,000 empty files with pax
--- times come to. The second is passed only by a larger tree whose files
--- pack to under 8 bytes each.
local HEADERS_ALLOWED <const> = 128 << 20
local HEADERS_AMPLIFICATION <const> = 200

--- A compressed file as it is, with the bytes read of it counted.
local class PackedReader is Stream.Reader
  source: Stream.Reader
  mut count: integer

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local chunk, trouble = self.source:read(max_bytes)
    if chunk == nil then return nil, trouble end
    if chunk ~= false then self.count = self.count + #chunk end
    return chunk
  end

  function close(self): (true) | (nil, Failure)
    return self.source:close()
  end
end

--- The tar a compressed file unpacks to, its headers held to
--- `HEADERS_ALLOWED`.
local class UnpackedReader is Stream.Reader
  source: Stream.Reader
  packed: PackedReader
  mut count: integer
  --- What the bodies of the entries met so far take in the tar.
  mut bodies: integer
  --- The refusal, which every read after it returns too.
  mut failed?: Failure

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local failed = self.failed
    if failed ~= nil then return nil, failed end
    local chunk, trouble = self.source:read(max_bytes)
    if chunk == nil then return nil, trouble end
    if chunk == false then return false end
    self.count = self.count + #chunk
    local headers = self.count - self.bodies
    if headers > HEADERS_ALLOWED and headers // HEADERS_AMPLIFICATION > self.packed.count then
      local why = Failure.new("archive: the headers of the tar's entries unpack to more than " ..
          tostring(HEADERS_ALLOWED >> 20) .. " MiB and " .. tostring(HEADERS_AMPLIFICATION) ..
          " times the bytes read of the archive")
      self.failed = why
      return nil, why
    end
    return chunk
  end

  function close(self): (true) | (nil, Failure)
    return self.source:close()
  end
end

--- What [`unpacking`] returns.
local class UnpackingReader is Stream.ArchiveReader
  tr: Tar.Reader
  unpacked: UnpackedReader
  mut finished: boolean

  function next(self): (Stream.ArchiveEntry | false) | (nil, Failure)
    local e, trouble = self.tr:next()
    if e == nil then return nil, trouble end
    local unpacked = self.unpacked
    if e ~= false then
      -- A body is filled up to whole blocks of 512 bytes.
      unpacked.bodies = unpacked.bodies + (((e.size + 511) // 512) * 512)
      return e
    end
    if not self.finished then
      while true do
        -- What follows the tar's end is no header, and is not kept.
        local chunk, dtrouble = unpacked.source:read()
        if chunk == nil then return nil, dtrouble end
        if chunk == false then
          break
        end
      end
      self.finished = true
    end
    return false
  end

  function close(self): (true) | (nil, Failure)
    return self.tr:close()
  end
end

--- The entries of the tar that `source` unpacks to through `codec`. Once
--- the tar end is reached, whatever follows it is read through to the
--- decompressor's own end, so its errors (a truncated stream, a bad
--- checksum) surface instead of vanishing with the unread tail.
local function unpacking(source: Stream.Reader, codec: Compress.Stream): Archive.Reader
  local packed: PackedReader = { source = source, count = 0, skip = nil }
  local unpacked: UnpackedReader = {
    source = Stream.transform(packed, codec), packed = packed, count = 0, bodies = 0, failed = nil, skip = nil,
  }
  local r: UnpackingReader = { tr = Tar.reader(unpacked), unpacked = unpacked, finished = false }
  return r
end

--- The tar `source` holds, of format `kind` ("tar", "gzip", "xz",
--- "bzip2" or "zstd"): the reader [`Archive.open`] returns for a path or a stream.
--- `label` names the input in a complaint.
local function open_tar(kind: string, source: Stream.Reader, label: string):
    (Archive.Reader) | (nil, Failure)
  if kind == "tar" then return Tar.reader(source) end
  local format: Compress.Format = "bz2"
  if kind == "gzip" then
    format = "gzip"
  elseif kind == "xz" then
    format = "xz"
  elseif kind == "zstd" then
    format = "zstd"
  end
  local codec, ctrouble = Compress.decoder(format)
  if codec == nil then
    local _, _ = source:close()
    return nil, Failure.within(ctrouble, "archive: " .. label)
  end
  return unpacking(source, codec)
end

-- Archive.open of a path.
local function open_path(path: string): (Archive.Reader) | (nil, Failure)
  local opened, trouble = Fs.open_read(path)
  if opened == nil then return nil, trouble end
  local head: string?
  local htrouble: Failure?
  do
    local file <close> = opened
    local read, rtrouble = file:read(262)
    -- An empty file is no archive, as `detect` says of "".
    head, htrouble = if read == false then "" else read end, rtrouble
  end
  if head == nil then return nil, htrouble! end
  local kind = detect(head)
  if kind == "zip" then return Zip.open(path) end
  if kind == "unknown" then
    return refuse(path .. ": not a recognized archive format")
  end
  local raw, otrouble = Stream.open(path)
  if raw == nil then return nil, otrouble end
  return open_tar(kind, raw, path)
end

-- Archive.open of a stream.
local function open_stream(source: Stream.Reader): (Archive.Reader) | (nil, Failure)
  local head, trouble = Stream.read_up_to(source, 262)
  if head == nil then
    local _, _ = source:close()
    return nil, trouble
  end
  local kind = detect(head)
  if kind == "zip" then
    local _, _ = source:close()
    return refuse("a zip cannot be read from a stream; write it to a file and open that")
  end
  if kind == "unknown" then
    local _, _ = source:close()
    return refuse("not a recognized archive format")
  end
  return open_tar(kind, Stream.prepend(head, source), "stream")
end

--- A reader over the entries of an archive: at a path, or arriving as
--- a stream (a pipe, a socket). Its format is detected from its first
--- bytes, and the reader is uniform whether it turns out to be a zip, a
--- plain ustar tar, or a tar compressed with gzip, xz, bzip2 or zstd.
--- A stream is read as `source` yields it, so memory stays bounded
--- however long it is, and the bytes read to detect the format are not
--- lost. A zip is refused from a stream, since reading one means
--- seeking in it: write the stream to a file and open that. Closing the
--- reader closes the stream, which is closed here as well when this
--- fails. A compressed tar whose entries' headers alone unpack to more
--- than 128 MiB and 200 times the bytes read of it is refused, since a small
--- file could ask for any amount of time and memory that way. A failure to
--- open or read the source is returned as it is:
--- a missing path's has the errno `ENOENT` and the path, a stream's
--- timeout the kind "timeout".
function Archive.open(source: string | Stream.Reader): (Archive.Reader) | (nil, Failure)
  if source is string then return open_path(source) end
  return open_stream(source)
end

--- An entry of [`Archive.list`]. The reader is closed before the list is
--- returned, so it cannot be opened: it says so, rather than read a closed
--- reader.
local class Listed is Stream.ArchiveEntry
  path: string
  kind: Stream.EntryKind
  mode: integer
  size: integer
  mtime: integer
  linkpath: string

  function open(self): (Stream.Reader) | (nil, Failure)
    return nil, Failure.new("archive: an entry from Archive.list cannot be opened; walk Archive.open instead")
  end
end

-- Archive.list of a reader.
local function list_reader(reader: Archive.Reader): ({Archive.Entry}) | (nil, Failure)
  local out: mut {Archive.Entry} = {}
  while true do
    local entry, etrouble = reader:next()
    if entry == nil then
      local _, _ = reader:close()
      return nil, etrouble
    end
    if entry == false then
      local _, _ = reader:close()
      return out
    end
    local listed: Listed = {
      path = entry.path, kind = entry.kind, mode = entry.mode, size = entry.size, mtime = entry.mtime,
      linkpath = entry.linkpath,
    }
    out[#out + 1] = listed
  end
end

--- Every entry of an archive, at a path or from a reader
--- ([`Archive.open`]), read to the end and then closed (on every path),
--- as [`Archive.extract`] reads one. The entries' `open` fails, since
--- the reader is closed before this returns; walk the reader to read
--- bodies.
function Archive.list(source: string | Archive.Reader): ({Archive.Entry}) | (nil, Failure)
  if source is string then
    local reader, trouble = open_path(source)
    if reader == nil then return nil, trouble end
    return list_reader(reader)
  end
  return list_reader(source)
end

------------------------------------------------------------------
-- writers
------------------------------------------------------------------

--- The format [`Archive.create`] would write at `path`, from the
--- suffix the name ends in, whatever its case: `.tar.gz` or `.tgz`,
--- `.tar.zst` or `.tzst`, `.tar.xz` or `.txz`, `.tar.bz2`, `.tbz2` or
--- `.tbz`, `.tar`, `.zip`. Any other name is nil and a
--- Failure, naming the suffixes it knows. Nothing is read or created, so a caller can refuse a
--- name before doing work for it.
function Archive.format_of(path: string): (Archive.Format) | (nil, Failure)
  local lower = path:lower()
  if lower:match("%.zip$") then return "zip" end
  if lower:match("%.tar%.gz$") or lower:match("%.tgz$") then return "tar.gz" end
  if lower:match("%.tar%.zst$") or lower:match("%.tzst$") then return "tar.zst" end
  if lower:match("%.tar$") then return "tar" end
  if lower:match("%.tar%.xz$") or lower:match("%.txz$") then return "tar.xz" end
  if lower:match("%.tar%.bz2$") or lower:match("%.tbz2?$") then return "tar.bz2" end
  return refuse(path .. ": cannot tell the format from the name; end it in .tar.gz, .tgz, .tar.zst, .tzst, .tar.xz, .txz, .tar.bz2, .tbz2, .tar or .zip")
end

--- The compression of each compressed tar format [`Archive.create`] writes.
local compression_of: {Archive.Format:Compress.Format} = {
  ["tar.gz"] = "gzip", ["tar.zst"] = "zstd", ["tar.xz"] = "xz", ["tar.bz2"] = "bz2",
}

--- A writer of a new archive at `path`, of the format its name ends
--- in, whatever its case: `.tar.gz` or `.tgz` (a tar compressed with
--- gzip), `.tar.zst` or `.tzst` (with zstd), `.tar.xz` or `.txz` (with xz),
--- `.tar.bz2`, `.tbz2` or `.tbz` (with bzip2), each at its default level, `.tar` or
--- `.zip`. The inverse of [`Archive.open`], which
--- reads any of them back. The bytes go to a temporary neighbor, as
--- [`Stream.create`] writes, so `path` holds nothing until `close`
--- succeeds, and then the whole archive; a failed call or `abort`
--- leaves `path` as it was. An archive written over a file takes that
--- file's permissions, less the umask ([`Fs.output_mode`]). For any other name it returns nil and a
--- Failure, naming the suffixes it knows, and creates nothing; where
--- `path` cannot be created, the Failure [`Stream.create`] returned,
--- its errno and path kept.
---
---     local w = assert(Archive.create("release.tar.gz"))
---     assert(w:add_file("README", "read me first"))
---     assert(w:close())
function Archive.create(path: string, opts?: Archive.CreateOptions): (Archive.Writer) | (nil, Failure)
  local format, why = Archive.format_of(path)
  if format == nil then return nil, why end
  local deterministic = (opts ~= nil and opts.deterministic) or false
  local codec: Compress.Stream?
  local compressed = compression_of[format]
  if compressed ~= nil then
    local made, ctrouble = Compress.encoder(compressed)
    if made == nil then return nil, Failure.within(ctrouble, "archive: " .. path) end
    codec = made
  end
  local file, trouble = Stream.create(path, Fs.output_mode(path))
  if file == nil then return nil, trouble end
  if format == "zip" then return Zip.writer(file, { deterministic = deterministic }) end
  local sink: Stream.Writer = file
  if codec ~= nil then sink = Stream.transform_writer(file, codec) end
  return Tar.writer(sink, { deterministic = deterministic })
end

------------------------------------------------------------------
-- extraction
------------------------------------------------------------------

--- False for a path [`RelativeName.trouble`] refuses: absolute, a
--- `\`-separated or drive/UNC path, one holding a NUL byte, or one with
--- a `..` component -- the archive path itself, before `strip_prefix` or
--- `strip_components` is applied, since each only removes leading
--- components and cannot make an escaping path safe.
local function safe_relative(path: string): boolean
  return RelativeName.trouble(path) == nil
end

--- `path` split into its components, without empty or `.` ones.
local function components(path: string): {string}
  local out: mut {string} = {}
  for segment in path:gmatch("[^/]+") do
    if segment ~= "." then out[#out + 1] = segment end
  end
  return out
end

local function apply_strip(path: string, prefix: string?, count: integer?): string?
  local rest = path
  if prefix ~= nil then
    prefix = prefix:gsub("/+$", "")
    if prefix ~= "" then
      if rest:sub(1, #prefix) ~= prefix then return nil end
      rest = rest:sub(#prefix + 1)
      if rest ~= "" and rest:sub(1, 1) ~= "/" then return nil end
      rest = rest:gsub("^/+", "")
    end
  end
  for _ = 1, count or 0 do
    local slash = rest:find("/", 1, true)
    if slash == nil then return nil end
    rest = rest:sub(slash + 1)
  end
  return rest
end

--- Whether a symlink in `rel_dir` with `target` stays inside the
--- extraction root, tracked as a lexical depth rather than by
--- resolving real paths, since the destination need not exist yet.
--- `extract` separately refuses a target that walks through another
--- symlink, which would make this lexical walk meaningless.
local function stays_inside(rel_dir: string, target: string): boolean
  if target == "" or target:sub(1, 1) == "/" then return false end
  if RelativeName.foreign(target) then return false end
  local depth = #components(rel_dir)
  for seg in (target .. "/"):gmatch("([^/]*)/") do
    if seg == "" or seg == "." then
      -- no change
    elseif seg == ".." then
      depth = depth - 1
      if depth < 0 then return false end
    else
      depth = depth + 1
    end
  end
  return true
end

--- Permission bits only, and never setuid, setgid or sticky -- those
--- all live above 0o777, so masking to it drops them along with any
--- file-type bits.
local function safe_mode(mode: integer): integer
  return mode & 0x1FF
end

--- What `extract` caps a file's bytes, and all of them, at when
--- [`ExtractOptions`] names no limit: past any tree a person unpacks on
--- purpose, well short of what a few kilobytes of deflate can ask for.
local DEFAULT_MAX_ENTRY_BYTES <const> = 1 << 30
local DEFAULT_MAX_BYTES <const> = 8 << 30

--- The limit `value` names for the option `name`, or `default` when
--- there is none; raises, blaming level 4 (the caller of `extract`,
--- which calls [`extract_from`], which calls this), for
--- one that is no whole number of at least 0.
local function byte_limit(name: string, value: number?, default: integer): integer
  if value == nil then return default end
  local whole = math.tointeger(value)
  if whole == nil then
    error("archive: " .. name .. " is not a whole number of bytes", 4)
  elseif whole < 0 then
    error("archive: " .. name .. " is negative", 4)
  end
  return whole
end

local CHUNK <const> = 1 << 16

local function join(parts: {string}, n: integer): string
  return table.concat(parts, "/", 1, n)
end

local record PendingLink
  rel: string
  parts: {string}
  target: string
  mtime: integer
end

--- What [`Archive.extract`] does:
--- `from` is a path to open or a Reader to walk to its end.
local function extract_from(from: string | Archive.Reader, dest: string,
                            given: Archive.ExtractOptions?): ({string}) | (nil, Failure)
  local opts: Archive.ExtractOptions = given or {}
  local max_entries = opts.max_entries
  if max_entries ~= nil and max_entries < 0 then
    error("archive: max_entries is negative", 3)
  end
  local entry_limit = byte_limit("max_entry_bytes", opts.max_entry_bytes, DEFAULT_MAX_ENTRY_BYTES)
  local total_limit = byte_limit("max_bytes", opts.max_bytes, DEFAULT_MAX_BYTES)
  local strip = opts.strip_components
  if strip ~= nil and math.tointeger(strip) == nil then
    error("archive: strip_components is not a whole number of components", 3)
  elseif strip ~= nil and strip < 0 then
    error("archive: strip_components is negative", 3)
  end
  -- A float that is a whole number (2.0) counts as one.
  local count = if strip ~= nil then math.tointeger(strip) else nil end
  local links_mode = opts.links or "skip"
  local entries_left = opts.max_entries
  local reader: Archive.Reader
  if from is string then
    local opened, trouble = open_path(from)
    if opened == nil then return nil, trouble end
    reader = opened
  else
    reader = from
  end
  local dest_made, dest_trouble = Fs.mkdirs(dest)
  if not dest_made then
    local _, _ = reader:close()
    return nil, dest_trouble
  end

  local written: mut {string} = {}
  -- The bytes of the files written so far, against `total_limit`.
  local tally: integer = 0
  -- Directories under `dest` known to be real directories (not
  -- symlinks), by dest-relative path: checked with lstat, or made here.
  local real_dirs: mut {string:boolean} = {}
  -- Symlinks still to be made, by dest-relative path; a later entry
  -- at the same path replaces an earlier one.
  local pending: mut {string:PendingLink} = {}
  local pending_order: mut {PendingLink} = {}
  -- How many paths `pending` holds.
  local pending_count = 0
  local record DirTime
    path: string
    mtime: integer
  end
  local dir_times: mut {DirTime} = {}

  local function bail(why: Failure): nil, Failure
    local _, _ = reader:close()
    return nil, why
  end

  --- `bail` with a refusal of this module's, of `why`.
  local function refuse_with(why: string): nil, Failure
    return bail(Failure.new("archive: " .. why))
  end

  --- Makes sure the first `n` components of `parts` name real
  --- directories under `dest`, creating missing ones, and refusing
  --- a symlink (made or to be made) anywhere along the way.
  local function ensure_dirs(parts: {string}, n: integer, entry_path: string): (true) | (nil, Failure)
    for i = 1, n do
      local rel = join(parts, i)
      if pending[rel] ~= nil then
        return nil, Failure.new("archive: refusing to write through a symlink: " .. entry_path)
      end
      if real_dirs[rel] ~= true then
        local full = dest .. "/" .. rel
        local found, _, errno = sys.lstat(full)
        if found == nil then
          if errno ~= sys.ENOENT then return nil, Failure.system(errno, full) end
          local resolve_in = opts.resolve_in
          if resolve_in ~= nil then
            -- What an extraction into `resolve_in` would meet here.
            local held_path = resolve_in .. "/" .. rel
            local held, _ = sys.lstat(held_path)
            if held ~= nil and held.kind == "link" then
              return nil, Failure.new("archive: refusing to write through a symlink: " .. entry_path)
            elseif held ~= nil and held.kind ~= "dir" then
              return nil, Failure.new("archive: " .. held_path .. " is not a directory")
            end
          end
          local made, _, merr = sys.mkdir(full, 0x1ed)
          if not made and merr ~= sys.EEXIST then return nil, Failure.system(merr, full) end
          local again, _, again_errno = sys.lstat(full)
          if again == nil then return nil, Failure.system(again_errno, full) end
          found = again
        end
        local st: sys.Stat = found
        if st.kind ~= "dir" then
          if st.kind == "link" then
            return nil, Failure.new("archive: refusing to write through a symlink: " .. entry_path)
          end
          return nil, Failure.new("archive: " .. full .. " is not a directory")
        end
        real_dirs[rel] = true
      end
    end
    return true
  end

  --- The path in `opts.resolve_in` that a file or a link staged at `rel` will be put at, where what is held there
  --- is what it meets: nil without `resolve_in`, or where the stage holds `rel` already.
  local function held_at(rel: string): string?
    local resolve_in = opts.resolve_in
    if resolve_in == nil then return nil end
    local staged, _ = sys.lstat(dest .. "/" .. rel)
    if staged ~= nil then return nil end
    return resolve_in .. "/" .. rel
  end

  --- The path in `opts.resolve_in` of a directory it holds at `rel`, which a file or a link there would meet
  --- where nothing staged is: nil where there is none.
  local function held_directory(rel: string): string?
    local held_path = held_at(rel)
    if held_path == nil then return nil end
    local held, _ = sys.lstat(held_path)
    if held ~= nil and held.kind == "dir" then return held_path end
    return nil
  end

  local function extract_file(dest_path: string, entry: Archive.Entry, rel: string): (true) | (nil, Failure)
    -- A recorded size past a limit is refused before a byte is read, but
    -- a header's claim is the archive's to make: the bytes counted as
    -- they are read are what hold when a body outgrows it.
    local function over_entry(): (true) | (nil, Failure)
      return nil, Failure.new("archive: " .. entry.path .. " is larger than max_entry_bytes (" ..
          String.counted(entry_limit, "byte") .. ")")
    end
    local function over_total(): (true) | (nil, Failure)
      return nil, Failure.new("archive: extracting " .. entry.path .. " would write more than max_bytes (" ..
          String.counted(total_limit, "byte") .. ")")
    end
    if entry.size > entry_limit then return over_entry() end
    if entry.size > total_limit - tally then return over_total() end
    local body, otrouble = entry:open()
    if body == nil then return nil, otrouble end
    local mode = safe_mode(entry.mode)
    if mode == 0 then mode = 0x1a4 end
    -- Where `resolve_in` holds a device, a FIFO or a socket, the file is refused as Stream.create refuses it there.
    local held_path = held_at(rel)
    if held_path ~= nil then
      local special = Fs.create_refusal(held_path)
      if special ~= nil then return nil, special end
    end
    local w, ctrouble = Stream.create(dest_path, mode)
    if w == nil then return nil, ctrouble end
    local size = 0
    while true do
      -- One byte past the room is read, to tell a body that ends at a
      -- limit from one that goes on. `left + 1` cannot overflow: `left`
      -- is under `CHUNK` there.
      local want = CHUNK
      local left = math.min(entry_limit - size, total_limit - tally - size)
      if left < want then want = left + 1 end
      local chunk, rtrouble = body:read(want)
      if chunk == false then break end
      if chunk == nil then
        local _, _ = w:abort()
        return nil, rtrouble
      end
      size = size + #chunk
      if size > entry_limit or tally + size > total_limit then
        local _, _ = w:abort()
        if size > entry_limit then return over_entry() end
        return over_total()
      end
      local ok, wtrouble = w:write(chunk)
      if not ok then
        local _, _ = w:abort()
        return nil, wtrouble
      end
    end
    -- Where `resolve_in` holds a directory, the file is refused as its rename there would be, once its body is read.
    local held_dir = held_directory(rel)
    if held_dir ~= nil then
      local _, _ = w:abort()
      return nil, Failure.system(sys.EISDIR, held_dir)
    end
    local _, _ = w:set_mtime(entry.mtime)
    local ok, wtrouble = w:close()
    if not ok then return nil, wtrouble end
    tally = tally + size
    return true
  end

  --- Whether `target`, read from the directory `parts[1..n]`, walks
  --- through anything but a real directory already in `dest` before
  --- its last component: a symlink this archive makes or `dest`
  --- already holds, or a name that is missing. The lexical
  --- [`stays_inside`] check is only sound when it does not. A missing
  --- name counts because it may be another link's name under a
  --- different spelling: on a case-insensitive filesystem `x -> b/..`
  --- then `B -> .` makes `x` dest's parent, though no `b` exists.
  local function target_crosses_link(parts: {string}, n: integer, target: string): boolean
    local at: mut {string} = {}
    for i = 1, n do
      at[i] = assert(parts[i])
    end
    local segs = components(target)
    for k, seg in ipairs(segs) do
      if k >= #segs then break end
      if seg == ".." then
        at[#at] = nil
      else
        at[#at + 1] = seg
        local rel = table.concat(at, "/")
        if pending[rel] ~= nil then return true end
        local st, _ = sys.lstat(dest .. "/" .. rel)
        local resolve_in = opts.resolve_in
        if (st == nil or st.kind ~= "dir") and resolve_in ~= nil and not pending[rel] then
          -- Staged apart: a directory the real destination holds counts,
          -- unless something staged took its place.
          local there, _ = sys.lstat(resolve_in .. "/" .. rel)
          if st == nil and there ~= nil and there.kind == "dir" then st = there end
        end
        if st == nil or st.kind ~= "dir" then return true end
      end
    end
    return false
  end

  local function make_link(link: PendingLink): (true) | (nil, Failure)
    local parts = link.parts
    -- Its own parents, like any other entry's, must be real
    -- directories -- `pending` still holds every link, made or not.
    local ok, why = ensure_dirs(parts, #parts - 1, link.rel)
    if not ok then return nil, why end
    if target_crosses_link(parts, #parts - 1, link.target) then
      return nil, Failure.new("archive: refusing a symlink whose target runs through another symlink " ..
          "or a missing directory: " ..
          link.rel)
    end
    local full = dest .. "/" .. link.rel
    local held_dir = held_directory(link.rel)
    if held_dir ~= nil then
      return nil, Failure.new("archive: " .. held_dir .. " is a directory")
    end
    local st, _ = sys.lstat(full)
    if st ~= nil then
      if st.kind == "dir" then
        return nil, Failure.new("archive: " .. full .. " is a directory")
      end
      local _, _ = sys.unlink(full)
    end
    local linked, link_why = Fs.symlink(link.target, full)
    if not linked then return nil, link_why end
    local _, _ = Fs.set_mtime(full, link.mtime)
    return true
  end

  while true do
    local entry, etrouble = reader:next()
    if entry == nil then return bail(etrouble) end
    if entry == false then break end
    if not safe_relative(entry.path) then
      return refuse_with("refusing an unsafe entry path: " .. entry.path)
    end
    -- A symlink that will not be made is passed over before its path is
    -- worked on: no limit counts it.
    local kind = entry.kind
    local passed_over = kind == "symlink" and links_mode ~= "create"
    local stripped = if passed_over then nil else apply_strip(entry.path, opts.strip_prefix, count) end
    -- A path with no empty or `.` components is its own
    -- destination-relative path, and is split into components only
    -- when its parent is not already known to be a real directory.
    local rel: string
    local parent: string?
    local parts: {string}?
    if stripped ~= nil and ("/" .. stripped .. "/"):find("/%.?/") == nil then
      rel = stripped
      parent = stripped:match("^(.*)/")
    else
      parts = if stripped ~= nil then components(stripped) else {} end
      rel = join(parts, #parts)
      if #parts > 1 then parent = join(parts, #parts - 1) end
    end
    if rel ~= "" and stripped ~= nil and (opts.filter == nil or opts.filter(stripped)) then
      if kind ~= "dir" and kind ~= "file" and kind ~= "symlink" then
        return refuse_with("cannot extract " .. entry.path .. ": unsupported entry kind '" ..
            kind .. "'")
      end
      if entries_left ~= nil then
        if entries_left <= 0 then
          return refuse_with("more than " .. String.counted(assert(opts.max_entries), "entry", "entries") ..
              " to extract")
        end
        entries_left = entries_left - 1
      end
      local dest_path = dest .. "/" .. rel
      if kind == "symlink" then
        local split = parts or components(rel)
        parts = split
        if not stays_inside(join(split, #split - 1), entry.linkpath) then
          return refuse_with("refusing a symlink escaping the destination: " .. entry.path)
        end
        local link: PendingLink = {
          rel = rel, parts = parts, target = entry.linkpath, mtime = entry.mtime,
        }
        if pending[rel] == nil then pending_count = pending_count + 1 end
        pending[rel] = link
        pending_order[#pending_order + 1] = link
      else
        -- A later entry at a symlink's path replaces it.
        if pending_count > 0 and pending[rel] ~= nil then
          pending[rel] = nil
          pending_count = pending_count - 1
        end
        -- With no symlink pending anywhere, a directory already
        -- checked (and so every directory above it) needs no
        -- second look.
        if kind == "dir" then
          if pending_count > 0 or real_dirs[rel] ~= true then
            local split = parts or components(rel)
            parts = split
            local ok, dtrouble = ensure_dirs(split, #split, entry.path)
            if not ok then return bail(dtrouble) end
          end
          dir_times[#dir_times + 1] = { path = dest_path, mtime = entry.mtime }
        else
          if parent ~= nil and (pending_count > 0 or real_dirs[parent] ~= true) then
            local split = parts or components(rel)
            parts = split
            local ok, dtrouble = ensure_dirs(split, #split - 1, entry.path)
            if not ok then return bail(dtrouble) end
          end
          local fok, ftrouble = extract_file(dest_path, entry, rel)
          if not fok then return bail(ftrouble) end
        end
        written[#written + 1] = rel
      end
    end
  end

  for _, link in ipairs(pending_order) do
    if pending[link.rel] == link then
      local ok, ltrouble = make_link(link)
      if not ok then return bail(ltrouble) end
      written[#written + 1] = link.rel
    end
  end
  -- Deepest last-listed first, so setting a directory's time is not
  -- undone by then touching something inside it.
  for i = #dir_times, 1, -1 do
    -- `i` runs from `#dir_times` down to 1.
    local d = Array.at(dir_times, i)
    local _, _ = Fs.set_mtime(d.path, d.mtime)
  end
  local _, _ = reader:close()
  return written
end

--- Unpacks an archive into `dest`, as `tar -x` or `unzip` would: the
--- archive at a path, or the entries a reader yields ([`Archive.open`]
--- of a stream, say), read once, to the end, as they arrive, so a stream
--- is unpacked in one pass and bounded memory. Refuses an absolute entry
--- path, one with a `..` component or a NUL byte, any entry whose path
--- runs through a symlink, an entry it cannot extract (a hard link, a
--- device, a FIFO, a sparse file) and -- when `links` is "create" -- a
--- symlink whose target would land outside `dest`. Each file, directory
--- and symlink gets its archived modification time. Returns the
--- destination-relative paths actually written. A failure partway
--- leaves whatever was already written (unpack into a scratch directory
--- and move it into place to have all or nothing); a file that fails
--- its own checks (a CRC32, a size) or passes `max_entry_bytes` or
--- `max_bytes` is never put in place, and none of it is written past
--- the limit. A failure of the archive's source, or of a file or
--- directory written, is returned as it is, its kind, errno and path
--- kept. A reader is closed on every path but a raised argument error,
--- which leaves it open.
function Archive.extract(source: string | Archive.Reader, dest: string, opts?: Archive.ExtractOptions):
    ({string}) | (nil, Failure)
  -- [`extract_from`]'s argument errors, raised at level 3, blame this
  -- function's caller.
  local written, why = extract_from(source, dest, opts)
  if written == nil then return nil, why end
  return written
end

return Archive
