--- The one writer for the versioned portable artifact layout.
---
--- `prefix` consumes build.zig's generated target records and the exact raw cores. If given an [`artifact.Packing`],
--- it stores each core that has a decoder stub compressed, with each stub beside its core. It generates both the
--- shell case arms and the binary manifest from that one sequence.
---
--- `program` appends one SQLite database, the digest of every byte so far and the fixed trailer.
---
--- [`host_program`] lays out the other format: the running core alone at the start of the file, then its manifest,
--- database, digest and trailer, so the kernel executes it directly with no launcher.
---
--- None of these functions writes a path. Callers publish the returned bytes through the repository's existing atomic
--- file writer.

local core_image = require("internal.build.core_image")
local hashing = require("internal.build.digest")
local key_parts = require("internal.build.key_parts")
local launcher_template = require("internal.build.launcher")
local layout = require("internal.cosmic.artifact_layout")
local wasm_program = require("internal.build.wasm_program")
local type raw_store = require("internal.cosmic.store")

-- Uses internal.build.digest and internal.build.key_parts instead of cosmic.hash or cosmic.codec. A verdict key that
-- holds a program's identity (internal.build.declared_key) depends on no library module outside the harness
-- (internal.build.test_key's `harness`).
local sha256, hex = hashing.sha256, key_parts.hex

local extra: any = select(2, ...) -- checked: any_use
local trusted_store: raw_store? = nil
if type(extra) == "table" then
  trusted_store = extra as raw_store -- checked: cast_refused
end

local record artifact
  --- How a writer stores the release cores: compressed, each with the
  --- decoder stub that restores it ([`artifact.prefix`]).
  record Packing
    --- Decoder stub bytes keyed by target name. A target with a stub is stored as a zstd frame of its core
    --- ([`compress`]) beside the stub. A target without a stub is stored raw, unless no launcher starts it
    --- ([`artifact.launched`]), in which case it is stored as the zstd frame alone.
    stubs: {string:string}
    --- Compresses a core into a zstd frame that the stub decodes. The frame records the core's size, its checksum and
    --- a window within the stub's ([`cosmic.compress.encode`]). The caller passes this function so that this module,
    --- which a verdict key depends on, needs no library module.
    compress: function(string): string?, string
  end

  --- The system name ([`artifact.systems`]) for the wasm core.
  wasm_system: string

  --- An artifact cut at its database (`split`).
  record Split
    --- Every byte ahead of the database: the launcher and cores, or
    --- the host core, and the manifest behind them.
    head: string
    --- The SQLite database the artifact carries.
    database: string
    --- True if the artifact is a host program ([`host_program`]), false if it is a portable program (`program`).
    host: boolean
  end

  --- What a host program holds ([`artifact.host_parts`]).
  record HostParts
    core: raw_store.Core
    --- The portable prefix the host program keeps, without its host core's stored range, or nil if the host program
    --- keeps no prefix.
    kept: string?
    database: string
  end

  --- What [`artifact.portable_of`] wrote.
  record Portable
    --- The portable program.
    bytes: string
    --- True if the output matches, byte for byte, the portable program the host program was made from. False if cores
    --- were chosen or if this cosmic's zstd framed the host core differently from what the kept manifest's digest
    --- says. Even when false, the program is the same: every core it carries decodes to the same digest.
    identical: boolean
  end

  --- One part of a program, as [`artifact.parts`] names it.
  record Part
    --- `launcher`, or a system's name ([`artifact.systems`]).
    name: string
    --- The part's state:
    ---
    --- - `runs`: the core a host program starts, or a portable program's launcher.
    --- - `carried`: a portable program's core.
    --- - `kept`: kept by a host program to add the launcher back.
    --- - `placeholder`: no core (a host-only boot's stand-in).
    state: string
    --- The stored size in bytes.
    size: integer
  end

  --- The database an artifact carries and where it lies ([`database_in`]).
  record Carried
    --- The SQLite database the artifact carries.
    database: string
    --- The number of bytes in the artifact ahead of the database.
    offset: integer
    --- True if the artifact is a host program ([`host_program`]), false if it is a portable program (`program`).
    host: boolean
  end
end

--- Reads the validated reusable prefix from the retained portable descriptor.
--- This capability is injected only when this module is loaded from Cosmic's
--- own trusted Store; the public cosmic.store wrapper does not carry it.
function artifact.trusted_prefix(): string?, string
  if trusted_store == nil then
    return nil, "no retained portable artifact capability"
  end
  return trusted_store.trusted_prefix()
end

--- Returns the running core's exact bytes and the identity named by its manifest, verified against that digest, from
--- the same trusted capability.
function artifact.trusted_core(): raw_store.Core?, string
  if trusted_store == nil then
    return nil, "no retained portable artifact capability"
  end
  return trusted_store.trusted_core()
end

--- Returns metadata for the file the running program was started from, read from the descriptor retained at startup
--- rather than reopening the path (which could now refer to a file renamed over it). The result includes the file's
--- identity and times. If `bytes` is true, it also includes the file's bytes. If `digest` is true, it also includes
--- the file's hex SHA-256 (`sha256`), hashed from the descriptor in pieces.
---
--- Returns nil and an error message if no portable descriptor is retained (a split start or a native start). A caller
--- handles that by reading the path it has.
function artifact.trusted_file(bytes: boolean, digest?: boolean): raw_store.ArtifactFile?, string
  if trusted_store == nil then
    return nil, "no retained portable artifact capability"
  end
  return trusted_store.trusted_file(bytes, digest == true)
end

--- Calls `read` and returns its result. Use this when `read` opens this program's own file only to identify it by a
--- digest, or to copy it for processes that report what they read from the copy themselves.
---
--- Opening this program's own file is normally recorded as reading every module, but a test that runs this program is
--- told that `read` read no module. Because of this, nothing else that `read` finds may decide what this process does
--- or outputs.
function artifact.copied(read: function(): boolean): boolean
  return artifact.read_as({}, read)
end

--- Calls `read` and returns its result. Use this when `read`'s queries of this program's own database read only the
--- items listed in `names`: a module's rows by its name, or a row of meta ("meta KEY").
---
--- A test that runs this program is told that it read only those items. Otherwise, a query of `meta`, of what modules
--- require, or of a module's contents is reported as a read of the whole.
function artifact.read_as(names: {string}, read: function(): boolean): boolean
  local held = trusted_store
  -- A core without observed_as (internal/ci/cosmic-driver.pin) reports every open of the file as a read of every
  -- module.
  if held == nil or rawget(held, "observed_as") == nil then return read() end
  return held.observed_as(names, read)
end

-- Prefix of every placeholder core, which [`artifact.host_only`] checks for: a shebang and a comment no C core
-- contains.
local placeholder_head = "#!/bin/sh\n# cosmic-host-only-placeholder-v1\n"

--- Returns placeholder bytes for `target` when a host-only boot did not build its core. The placeholder is a shell
--- script that prints the reason and exits 1, so running the tool on a host of that target explains why instead of
--- failing in another way. It is stored as a normal manifest entry so the artifact keeps the portable layout the core
--- accepts (a core for every required target). [`artifact.host_only`] detects placeholders to distinguish such a tool
--- from a portable program for that target.
---
--- `why` overrides the default host-only boot message (for example, for `cosmic pack --without`). It must not contain
--- a single quote.
function artifact.placeholder(target: string, why?: string): string
  local reason = why or ("this tool was booted only for the host it was built on; " ..
    "run bin/zig build boot -Dboot-cores=all in its checkout")
  return placeholder_head .. "echo 'cosmic: no core for " .. target .. ": " .. reason .. "' >&2\n" ..
    "exit 1\n"
end

--- Returns the reason a placeholder's core is missing: the text its script prints after "no core for <target>: ", or
--- nil if `bytes` is not a placeholder.
local function placeholder_reason(bytes: string): string?
  if bytes:sub(1, #placeholder_head) ~= placeholder_head then return nil end
  return bytes:match("echo 'cosmic: no core for [^:]+: (.-)' >&2")
end

--- Returns the placeholder reason message written by `cosmic pack` for `target`.
local function packed_without(target: string): string
  return "packed without this target (cosmic pack --without " .. target .. ")"
end

--- Returns the zstd compression level used for release cores. This is the highest level the encoder accepts, because
--- a core is compressed once and read for the entire life of the artifact. Its window matches the stub's
--- ([`cosmic.compress.encode`]).
function artifact.zstd_level(): integer
  return 19
end

-- Fixed layout constants, which [`Store.host_program`] also uses.
local version = layout.version
local shell_length = layout.shell_length
local core_alignment = layout.core_alignment
local manifest_length = layout.manifest_length
local manifest_header_length = layout.manifest_header_length
local entry_length = layout.entry_length
local digest_length = layout.digest_length
local trailer_length = layout.trailer_length
-- Three compressed cores, their three stubs, the compressed core for wasm
-- and a raw checked core are eight entries. core/portable.h holds the same bound.
local max_entries = 8
local manifest_magic = layout.manifest_magic
local trailer_magic = layout.trailer_magic
local host_trailer_magic = layout.host_trailer_magic
local sqlite_header = layout.sqlite_header

artifact.wasm_system = "wasi-wasm32"

--- The target id of the core for wasm (internal/build/wasm.zig).
local wasm_target <const> = 32

-- An entry's kind: a core, or the stub that decodes a compressed core of
-- its target and configuration. Its codec: how its bytes are stored.
local kind_core = layout.kind_core
local kind_stub = layout.kind_stub
local kind_kept = layout.kind_kept
local codec_raw = layout.codec_raw
local codec_zstd = layout.codec_zstd

--- Returns the error message when a file has artifact format version `found` instead of this release's version.
local function version_refusal(found: integer): string
  return "artifact format version " .. tostring(found) ..
    "; this release reads version " .. tostring(version)
end

--- One range of the file an entry names: the bytes stored, and the core
--- they decode to (the same bytes for a raw entry).
local record Piece
  target_id: integer
  configuration_id: integer
  kind: integer
  mut codec: integer
  mut offset: integer
  mut stored: string
  mut stored_digest: string
  length: integer
  digest: string
end

local record Target
  target_id: integer
  configuration_id: integer
  configuration: string
  target: string
  uname_os: string
  uname_arch: string
  core: Piece
  stub: Piece?
end

local function positive_u32(text: string): integer?
  local value = math.tointeger(tonumber(text))
  if value == nil or value <= 0 or value > 0xffffffff then
    return nil
  end
  return value
end

local align = layout.align

--- Returns true if a launcher starts the core for target `id` and decodes it with a stub. This is true for every core
--- except wasm, which is only used to write programs ([`artifact.host_program`]).
function artifact.launched(id: integer): boolean
  return id ~= wasm_target
end

local function parse(records: string, cores: {string:string},
                     packing?: artifact.Packing): {Target}?, string
  local targets: mut {Target} = {}
  local identities: mut {string:boolean} = {}
  local pieces = 0
  for line in records:gmatch("[^\n]+") do
    local id_text, configuration_id_text, configuration, target, uname_os, uname_arch =
      line:match("^(%d+)\t(%d+)\t([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]+)$")
    if id_text == nil or configuration_id_text == nil or
        configuration == nil or target == nil or uname_os == nil or uname_arch == nil then
      return nil, "invalid generated target record"
    end
    local target_id = positive_u32(id_text)
    local configuration_id = positive_u32(configuration_id_text)
    if target_id == nil or configuration_id == nil then
      return nil, "generated target id is outside the u32 range"
    end
    local identity = tostring(target_id) .. ":" .. tostring(configuration_id)
    if identities[identity] == true then
      return nil, "duplicate generated target/configuration record"
    end
    local image = cores[target]
    if image == nil or #image == 0 then
      return nil, "no raw core for " .. target
    end
    identities[identity] = true
    local digest = sha256(image)
    local core: Piece = {
      target_id = target_id,
      configuration_id = configuration_id,
      kind = kind_core,
      codec = codec_raw,
      offset = 0,
      stored = image,
      stored_digest = digest,
      length = #image,
      digest = digest,
    }
    local stub: Piece? = nil
    local stub_bytes: string? = nil
    if packing ~= nil then stub_bytes = packing.stubs[target] end
    if stub_bytes ~= nil and #stub_bytes == 0 then
      return nil, "empty decoder stub for " .. target
    end
    if packing ~= nil and (stub_bytes ~= nil or not artifact.launched(target_id)) then
      local frame, trouble = packing.compress(image)
      if frame == nil or #frame == 0 then
        return nil, "cannot compress the core for " .. target .. ": " .. trouble
      end
      core.codec = codec_zstd
      core.stored = frame
      core.stored_digest = sha256(frame)
    end
    if stub_bytes ~= nil then
      stub = {
        target_id = target_id,
        configuration_id = configuration_id,
        kind = kind_stub,
        codec = codec_raw,
        offset = 0,
        stored = stub_bytes,
        stored_digest = sha256(stub_bytes),
        length = #stub_bytes,
        digest = sha256(stub_bytes),
      }
      pieces = pieces + 1
    end
    pieces = pieces + 1
    targets[#targets + 1] = {
      target_id = target_id,
      configuration_id = configuration_id,
      configuration = configuration,
      target = target,
      uname_os = uname_os,
      uname_arch = uname_arch,
      core = core,
      stub = stub,
    }
  end
  if #targets == 0 or pieces > max_entries then
    return nil, "generated target count is outside the format's bound"
  end
  return targets, ""
end

--- Gives every range its offset, a stub ahead of its core and each on
--- the core alignment, and returns the manifest's offset.
local function place(targets: {Target}): integer
  local at = shell_length
  for _, target in ipairs(targets) do
    local stub = target.stub
    if stub ~= nil then
      stub.offset = at
      at = align(at + #stub.stored, core_alignment)
    end
    target.core.offset = at
    at = align(at + #target.core.stored, core_alignment)
  end
  return at
end

--- Returns the fields of a launcher arm that describe a core's location and identity, formatted as a single string
--- ending in a space. Both the launcher writer and [`keyed_head`] use this function so the two arms cannot differ.
--- For a raw core, the stub fields are still set to empty strings so they cannot be read from the environment.
local function arm_fields(offset: integer, stored_length: integer, length: integer,
                          digest: string, stub_offset?: integer,
                          stub_length?: integer, stub_digest?: string): string
  return string.format("cosmic_offset=%d; cosmic_block=%d; cosmic_stored=%d; " ..
      "cosmic_length=%d; cosmic_sha256=%s; cosmic_stub_block=%s; " ..
      "cosmic_stub_length=%s; cosmic_stub_sha256=%s ",
    offset, offset // core_alignment, stored_length, length, hex(digest),
    if stub_offset ~= nil then tostring(stub_offset // core_alignment) else "" end,
    if stub_length ~= nil then tostring(stub_length) else "" end,
    if stub_digest ~= nil then hex(stub_digest) else "" end)
end

local function launcher(targets: {Target}, test_hooks: boolean,
                        selected_configuration?: integer): string?, string
  local arms: mut {string} = {}
  local systems: mut {string:boolean} = {}
  for _, target in ipairs(targets) do
    if selected_configuration == nil or
        target.configuration_id == selected_configuration then
      local system = target.uname_os .. ":" .. target.uname_arch
      if systems[system] == true then
        return nil, "duplicate generated uname record for launcher configuration"
      end
      systems[system] = true
      local core, stub = target.core, target.stub
      arms[#arms + 1] = string.format(
        "  '%s %s') cosmic_os=%s; cosmic_target_id=%d; " ..
          "cosmic_configuration_id=%d; %s;;",
        target.uname_os, target.uname_arch, target.uname_os, target.target_id,
        target.configuration_id,
        if stub ~= nil then
          arm_fields(core.offset, #core.stored, core.length, core.digest,
            stub.offset, #stub.stored, stub.stored_digest)
          else
          arm_fields(core.offset, #core.stored, core.length, core.digest)
          end)
    end
  end
  if #arms == 0 then
    return nil, "launcher configuration has no generated target record"
  end
  local script = launcher_template.render(table.concat(arms, "\n"), test_hooks)
  if #script + 2 > shell_length then
    return nil, "generated shell header exceeds its fixed capacity"
  end
  return script .. "#" .. string.rep(" ", shell_length - #script - 2) .. "\n", ""
end

local function entry_bytes(piece: Piece): string
  return layout.entry(piece.target_id, piece.configuration_id, piece.kind, piece.codec,
    piece.offset, piece.stored, piece.stored_digest, piece.length, piece.digest)
end

--- Builds and returns the prefix for `targets` after placing each target ([`place`]): the launcher, every stored
--- range on the core alignment, and the manifest that lists them.
local function assemble(targets: {Target}, test_hooks: boolean,
                        selected_configuration?: integer): string?, string
  local manifest_offset = place(targets)
  local prefix_length = manifest_offset + manifest_length
  local shell, shell_trouble = launcher(targets, test_hooks, selected_configuration)
  if shell == nil then
    return nil, shell_trouble
  end

  local pieces: mut {Piece} = {}
  for _, target in ipairs(targets) do
    if target.stub ~= nil then pieces[#pieces + 1] = target.stub end
    pieces[#pieces + 1] = target.core
  end
  local parts: mut {string} = { shell }
  local at = shell_length
  for _, piece in ipairs(pieces) do
    if at < piece.offset then
      parts[#parts + 1] = string.rep("\0", piece.offset - at)
    end
    parts[#parts + 1] = piece.stored
    at = piece.offset + #piece.stored
  end
  if at < manifest_offset then
    parts[#parts + 1] = string.rep("\0", manifest_offset - at)
  end

  local manifest: mut {string} = {
    manifest_magic,
    string.pack(">I4I4I8I4I4", version, manifest_length, prefix_length,
      #pieces, entry_length),
  }
  for _, piece in ipairs(pieces) do
    manifest[#manifest + 1] = entry_bytes(piece)
  end
  local manifest_bytes = table.concat(manifest)
  assert(#manifest_bytes == manifest_header_length + #pieces * entry_length)
  parts[#parts + 1] = manifest_bytes ..
    string.rep("\0", manifest_length - #manifest_bytes)
  local prefix = table.concat(parts)
  assert(#prefix == prefix_length)
  return prefix, ""
end

local function compose(records: string, cores: {string:string},
                       selected_configuration?: integer, packing?: artifact.Packing,
                       test_hooks?: boolean): string?, string
  local targets, trouble = parse(records, cores, packing)
  if targets == nil then
    return nil, trouble
  end
  return assemble(targets, test_hooks == true, selected_configuration)
end

--- Builds reusable prefix bytes from build.zig's generated TSV and exact raw core bytes, keyed by the target-name
--- column. If `packing` is given, each target with a decoder stub is stored as a zstd frame beside that stub, and the
--- rest are stored raw. The launcher arm for a compressed core names its stub.
function artifact.prefix(records: string, cores: {string:string},
                         selected_configuration?: integer,
                         packing?: artifact.Packing): string?, string
  return compose(records, cores, selected_configuration, packing, false)
end

--- Fixture-only constructor with deterministic FIFO synchronization points.
--- The ordinary `prefix` output contains no hook code or hook field names.
function artifact.test_prefix(records: string, cores: {string:string},
                              packing?: artifact.Packing): string?, string
  return compose(records, cores, nil, packing, true)
end

--- Appends a database, the digest and the trailer to prefix bytes made by `prefix`.
function artifact.program(prefix: string, database: string): string?, string
  if #database < #sqlite_header or database:sub(1, #sqlite_header) ~= sqlite_header then
    return nil, "portable program database has no SQLite header"
  end
  -- A program of the core for wasm that runs from a file is its database alone (core/wasm/entry.c).
  if prefix == "" then return database, "" end
  if #prefix < shell_length + manifest_length then
    return nil, "portable prefix is truncated"
  end
  local manifest_offset = #prefix - manifest_length
  local manifest_at = manifest_offset + 1
  if prefix:sub(manifest_at, manifest_at + 7) ~= manifest_magic then
    return nil, "portable prefix has no manifest"
  end
  local manifest_version, encoded_length, encoded_prefix =
    string.unpack(">I4I4I8", prefix, manifest_at + 8)
  if manifest_version ~= version then
    return nil, version_refusal(manifest_version)
  end
  if encoded_length ~= manifest_length or encoded_prefix ~= #prefix then
    return nil, "portable prefix manifest fields differ"
  end
  return layout.closed(trailer_magic, prefix .. database, #prefix, sha256), ""
end

--- Builds and returns a host program: `core` at offset 0, zero-filled to the core alignment, a manifest naming it as
--- the single raw core entry, then `database`, the digest and a trailer with the host magic. It runs only where
--- `core` runs. For the wasm core, this returns a wasm module with `database` in its memory
--- ([`wasm_program.program`]) and no trailer.
function artifact.host_program(core: raw_store.Core, database: string): string?, string
  if not artifact.launched(core.target_id) then
    return wasm_program.program(core.bytes, database)
  end
  return layout.host_program(core, database, sha256)
end

--- Returns the database carried by a portable or host artifact of `size` bytes, or nil and an error message. `read`
--- returns `length` bytes of the artifact starting at `offset` (0 for the first byte). This function calls `read`
--- only for the trailer, the head of the manifest and the database, never for the launcher or a core.
---
--- Checks the trailer's fields against each other and against the file: the version and lengths must match this
--- writer, a manifest must lie at the stated offset, and the database must start right after that manifest, run to
--- the digest before the trailer and begin with SQLite's header. Refuses an artifact of another version by name, such
--- as version 2. Does not check the digest, because that reads every byte ([`artifact.intact`]). Also refuses a
--- `read` that returns fewer bytes than requested.
function artifact.database_in(size: integer, read: function(offset: integer, length: integer): string?): artifact.Carried?, string
  if size < digest_length + trailer_length then
    return nil, "too short for an artifact trailer"
  end
  local trailer = read(size - trailer_length, trailer_length)
  if trailer == nil or #trailer ~= trailer_length then
    return nil, "the artifact's trailer could not be read"
  end
  local magic = trailer:sub(1, 8)
  if magic ~= trailer_magic and magic ~= host_trailer_magic then
    return nil, "no artifact trailer"
  end
  local trailer_version, length, manifest_offset, manifest_size, database_offset, database_length =
    string.unpack(">I4I4I8I8I8I8", trailer, 9)
  if trailer_version ~= version then
    return nil, version_refusal(trailer_version)
  end
  if length ~= trailer_length then
    return nil, "the artifact trailer's length differs"
  end
  -- An unsigned 64-bit field past math.maxinteger reads as negative.
  if manifest_size ~= manifest_length or manifest_offset < 0 or manifest_offset > size or
      database_offset ~= manifest_offset + manifest_length or
      database_length < #sqlite_header or
      database_length ~= size - trailer_length - digest_length - database_offset then
    return nil, "the artifact trailer's ranges do not fit the file"
  end
  -- The manifest head: magic, version, length and the database start offset.
  local manifest_head = read(manifest_offset, 24)
  if manifest_head == nil or #manifest_head ~= 24 or manifest_head:sub(1, 8) ~= manifest_magic then
    return nil, "the artifact has no manifest where its trailer says"
  end
  local _, _, encoded_prefix = string.unpack(">I4I4I8", manifest_head, 9)
  if encoded_prefix ~= database_offset then
    return nil, "the artifact's manifest and trailer disagree on where its database starts"
  end
  local database = read(database_offset, database_length)
  if database == nil or #database ~= database_length then
    return nil, "the artifact's database could not be read"
  end
  if database:sub(1, #sqlite_header) ~= sqlite_header then
    return nil, "the artifact's database has no SQLite header"
  end
  return { database = database, offset = database_offset, host = magic == host_trailer_magic }, ""
end

--- Returns the database carried by `bytes` and everything before it ([`artifact.database_in`]), so `rejoin` can put a
--- new database in its place. Returns nil and an error message on failure.
function artifact.split(bytes: string): artifact.Split?, string
  local carried, trouble = artifact.database_in(#bytes, function(offset: integer, length: integer): string?
    return bytes:sub(offset + 1, offset + length)
  end)
  if carried == nil then return nil, trouble end
  return {
    head = bytes:sub(1, carried.offset),
    database = carried.database,
    host = carried.host,
  }, ""
end

--- Splits `bytes` with [`artifact.split`] and verifies that the digest before the trailer matches every preceding
--- byte: the launcher, each core and stub (including other systems and any kept prefix), the manifest and the
--- database. Returns nil and an error message if splitting fails or the digest does not match.
---
--- Callers that copy a program or inspect its contents start here, because program startup checks only the core it
--- runs. The digest detects damage, not tampering: anyone who can modify the file can also rewrite its digest.
function artifact.intact(bytes: string): artifact.Split?, string
  local parts, trouble = artifact.split(bytes)
  if parts == nil then return nil, trouble end
  local body = #parts.head + #parts.database
  if sha256(bytes:sub(1, body)) ~= bytes:sub(body + 1, body + digest_length) then
    return nil, "the file is damaged: its bytes do not match the digest it carries"
  end
  return parts, ""
end

--- Where a core and its stub lie in a head, for the launcher arm
--- [`keyed_head`] looks for.
local record Located
  codec: integer
  offset: integer
  stored_length: integer
  length: integer
  digest: string
  keyed: string
  identity: string
end

--- The bytes a core's or stub's entry stores, and the digest it says they hash to.
local record Range
  stored: string
  digest: string
end

--- Returns the representation of `head` (an artifact's bytes before its database, from `split`) used in a verdict's
--- key. Returns `head` unchanged unless a core in its manifest carries debug information (internal.build.core_image),
--- which is keyed by its image instead.
---
--- In that case, replaces each raw core with debug information by its image's digest ([`core_image.digest`]), every
--- other core by `b` and the digest of the core it decodes to (so a compressed core is keyed like the raw core, not
--- by its frame), and each decoder stub by `s` and its digest.
---
--- Omits the fields that record range locations and byte hashes when they match what is present: the manifest's
--- offsets, stored lengths, digests and prefix length, and a launcher arm's `cosmic_offset`, `cosmic_block`,
--- `cosmic_stored`, `cosmic_length`, `cosmic_sha256` and `cosmic_stub_*` fields. Which bytes a launcher extracts, and
--- whether they match its manifest, then depends only on the image it runs, regardless of debug information size.
--- Does not decode frames: it trusts the manifest's digest for the core, which the launcher checks when it runs.
--- Padding between ranges must be zeros, and the comment that pads the launcher is omitted. If any check fails, or a
--- stored range does not hash to its stored digest, returns `head` whole.
function artifact.keyed_head(head: string): string
  if #head < manifest_length then return head end
  local manifest_offset = #head - manifest_length
  local manifest_at = manifest_offset + 1
  if head:sub(manifest_at, manifest_at + 7) ~= manifest_magic then return head end
  local manifest_version, encoded_length, prefix_length, count, size, at =
    string.unpack(">I4I4I8I4I4", head, manifest_at + 8)
  if manifest_version ~= version or encoded_length ~= manifest_length or
      prefix_length ~= #head or count < 1 or count > max_entries or size ~= entry_length then
    return head
  end
  local shell_end = -1
  local was_end = 0
  local imaged = false
  local entries: mut {string} = {}
  local gaps: mut {string} = {}
  local ranges: mut {Range} = {}
  local cores: mut {Located} = {}
  local stubs: mut {string:Located} = {}
  for _ = 1, count do
    local target, configuration, kind, codec, offset, stored_length, length:
      integer, integer, integer, integer, integer, integer, integer
    target, configuration, kind, codec, offset, stored_length, at =
      string.unpack(">I4I4I4I4I8I8", head, at)
    local stored_digest = head:sub(at, at + 31)
    length, at = string.unpack(">I8", head, at + 32)
    local digest = head:sub(at, at + 31)
    at = at + 32
    if (kind ~= kind_core and kind ~= kind_stub) or
        (codec ~= codec_raw and codec ~= codec_zstd) then
      return head
    end
    -- An unsigned 64-bit field past math.maxinteger reads as negative.
    if offset < was_end or stored_length <= 0 or length <= 0 or
        offset > manifest_offset - stored_length then
      return head
    end
    -- A raw entry is stored uncompressed, so its stored and decoded length and digest must match; otherwise nothing
    -- would check the `digest` keyed below.
    if codec == codec_raw and (stored_length ~= length or stored_digest ~= digest) then
      return head
    end
    if shell_end < 0 then
      shell_end = offset
    else
      gaps[#gaps + 1] = head:sub(was_end + 1, offset)
    end
    local stored = head:sub(offset + 1, offset + stored_length)
    ranges[#ranges + 1] = { stored = stored, digest = stored_digest }
    local keyed: string
    if kind == kind_stub then
      keyed = "s" .. digest
    else
      local image = if codec == codec_raw then core_image.digest(stored) else nil end
      if image ~= nil then imaged = true end
      keyed = if image ~= nil then ("i" .. image) else ("b" .. digest) end
    end
    entries[#entries + 1] = string.pack(">I4I4I4", target, configuration, kind) .. keyed
    local located: Located = {
      codec = codec,
      offset = offset,
      stored_length = stored_length,
      length = length,
      digest = if kind == kind_stub then stored_digest else digest end,
      keyed = keyed,
      identity = tostring(target) .. ":" .. tostring(configuration),
    }
    if kind == kind_stub then
      stubs[located.identity] = located
    else
      cores[#cores + 1] = located
    end
    was_end = offset + stored_length
  end
  if not imaged then return head end
  for _, range in ipairs(ranges) do
    if sha256(range.stored) ~= range.digest then return head end
  end
  gaps[#gaps + 1] = head:sub(was_end + 1, manifest_offset)
  for _, gap in ipairs(gaps) do
    if gap:find("[^\0]") ~= nil then return head end
  end
  local shell = head:sub(1, shell_end)
  for _, core in ipairs(cores) do
    local stub = if core.codec == codec_zstd then stubs[core.identity] else nil end
    local text = if stub ~= nil then
      arm_fields(core.offset, core.stored_length, core.length, core.digest,
        stub.offset, stub.stored_length, stub.digest)
      else
      arm_fields(core.offset, core.stored_length, core.length, core.digest)
      end
    local found = shell:find(text, 1, true)
    if found ~= nil then
      if shell:find(text, found + 1, true) ~= nil then return head end
      shell = shell:sub(1, found - 1) .. "cosmic_core=" .. hex(core.keyed) .. " " ..
        shell:sub(found + #text)
    end
  end
  -- The comment that pads `launcher` to its fixed length varies in length with the digit counts of the omitted
  -- fields.
  shell = shell:gsub("\n# *\n$", "\n#\n")
  return table.concat({ "cosmic-head-image-v2\0", shell, "\0",
    head:sub(manifest_at, manifest_at + 15), string.pack(">I4I4", count, size),
    table.concat(entries), head:sub(at, #head) })
end

--- Returns the system name used by `--arch`: the lowercased `uname` system (with Darwin as macos) and machine, as in
--- linux-x86_64 or macos-arm64.
local function system_name(uname_os: string, uname_arch: string): string
  local name = if uname_os == "Darwin" then "macos" else uname_os:lower() end
  return name .. "-" .. uname_arch
end

--- One entry of a manifest, read back.
local record Entry
  target_id: integer
  configuration_id: integer
  kind: integer
  codec: integer
  offset: integer
  stored_length: integer
  stored_digest: string
  length: integer
  digest: string
end

--- A manifest, read back: its entries and the prefix length it encodes (which equals #head except for a kept prefix,
--- which lacks its host core's range).
local record Manifest
  entries: {Entry}
  prefix_length: integer
end

--- Reads and returns the manifest at the end of `head`, or nil and an error message on failure.
local function entries_of(head: string): Manifest?, string
  if #head < manifest_length then return nil, "too short for a manifest" end
  local manifest_at = #head - manifest_length + 1
  if head:sub(manifest_at, manifest_at + 7) ~= manifest_magic then
    return nil, "no manifest where it ends"
  end
  local manifest_version, encoded_length, prefix_length, count, size, at =
    string.unpack(">I4I4I8I4I4", head, manifest_at + 8)
  if manifest_version ~= version then return nil, version_refusal(manifest_version) end
  if encoded_length ~= manifest_length or count < 1 or count > max_entries or size ~= entry_length or
      prefix_length < manifest_length then
    return nil, "its manifest is not this version's"
  end
  local out: mut {Entry} = {}
  for _ = 1, count do
    local target, configuration, kind, codec, offset, stored_length:
      integer, integer, integer, integer, integer, integer
    target, configuration, kind, codec, offset, stored_length, at =
      string.unpack(">I4I4I4I4I8I8", head, at)
    local stored_digest = head:sub(at, at + 31)
    local length: integer
    length, at = string.unpack(">I8", head, at + 32)
    local digest = head:sub(at, at + 31)
    at = at + 32
    -- Every range lies ahead of the manifest (an unsigned 64-bit field past
    -- math.maxinteger reads as negative).
    if offset < 0 or stored_length <= 0 or length <= 0 or offset > prefix_length - manifest_length - stored_length then
      return nil, "its manifest has an entry out of range"
    end
    out[#out + 1] = {
      target_id = target, configuration_id = configuration, kind = kind, codec = codec,
      offset = offset, stored_length = stored_length, stored_digest = stored_digest,
      length = length, digest = digest,
    }
  end
  return { entries = out, prefix_length = prefix_length }, ""
end

--- One launcher arm, read back: the system it starts and the core it names.
local record Arm
  name: string
  uname_os: string
  uname_arch: string
  target_id: integer
  configuration_id: integer
end

local function arms_of(shell: string): {Arm}
  local arms: mut {Arm} = {}
  for os_name, machine, target_text, configuration_text in shell:gmatch(
      "\n  '(%S+) (%S+)'%) cosmic_os=%S+; cosmic_target_id=(%d+); cosmic_configuration_id=(%d+);") do
    arms[#arms + 1] = {
      name = system_name(os_name, machine), uname_os = os_name, uname_arch = machine,
      target_id = math.tointeger(tonumber(target_text)) or 0,
      configuration_id = math.tointeger(tonumber(configuration_text)) or 0,
    }
  end
  return arms
end

--- Returns the arm in `arms` for `target_id` and `configuration_id`, or nil if none matches.
local function arm_for(arms: {Arm}, target_id: integer, configuration_id: integer): Arm?
  for _, arm in ipairs(arms) do
    if arm.target_id == target_id and arm.configuration_id == configuration_id then return arm end
  end
  return nil
end

--- Returns the entry in `entries` with `kind`, `target_id` and `configuration_id`, or nil if none matches.
local function entry_for(entries: {Entry}, kind: integer, target_id: integer, configuration_id: integer): Entry?
  for _, entry in ipairs(entries) do
    if entry.kind == kind and entry.target_id == target_id and entry.configuration_id == configuration_id then
      return entry
    end
  end
  return nil
end

--- Returns true if `prefix` (an artifact's bytes before its database, from [`artifact.trusted_prefix`]) holds a
--- placeholder ([`artifact.placeholder`]) for any target core that a launcher starts. This means the tool was booted
--- with only the host core.
function artifact.host_only(prefix: string): boolean
  if prefix:find(placeholder_head, 1, true) == nil then return false end
  local manifest, _ = entries_of(prefix)
  if manifest == nil then return true end
  for _, entry in ipairs(manifest.entries) do
    if artifact.launched(entry.target_id) and
        prefix:sub(entry.offset + 1, entry.offset + #placeholder_head) == placeholder_head then
      return true
    end
  end
  return false
end

--- Returns the system names (as accepted by [`artifact.core_of`]) that a portable `prefix` (from
--- [`artifact.trusted_prefix`] or the head of a portable program) has a launcher arm for.
function artifact.systems(prefix: string): {string}
  local names: mut {string} = {}
  for _, arm in ipairs(arms_of(prefix:sub(1, shell_length))) do
    names[#names + 1] = arm.name
  end
  return names
end

--- Returns the core for system `name` ([`artifact.systems`]) carried by a portable `prefix`, decoded and verified
--- against its manifest digest, as a [`raw_store.Core`] for [`artifact.host_program`]. Returns nil and an error
--- message on failure, including when `prefix` holds a placeholder ([`artifact.placeholder`]) for that core.
---
--- `decode` expands a zstd frame to `length` bytes. The caller passes `decode`, just like [`artifact.Packing`]'s
--- `compress`, so this module needs no library module.
function artifact.core_of(prefix: string, name: string,
                          decode: function(frame: string, length: integer): string?, string): raw_store.Core?, string
  if #prefix < manifest_length + shell_length then
    return nil, "not a portable program's prefix"
  end
  local manifest, trouble = entries_of(prefix)
  if manifest == nil then return nil, "the prefix's manifest: " .. trouble end
  if manifest.prefix_length ~= #prefix then
    return nil, "the prefix's manifest is not this version's"
  end
  local arm: Arm? = nil
  local known: mut {string} = {}
  for _, each in ipairs(arms_of(prefix:sub(1, shell_length))) do
    known[#known + 1] = each.name
    if each.name == name then arm = each end
  end
  if arm == nil then
    return nil, "no core for " .. name .. "; this one carries " .. table.concat(known, ", ")
  end
  for _, entry in ipairs(manifest.entries) do
    if entry.kind == kind_core and entry.target_id == arm.target_id and
        entry.configuration_id == arm.configuration_id then
      if entry.codec ~= codec_raw and entry.codec ~= codec_zstd then
        return nil, "the prefix's entry for " .. name .. " is out of range"
      end
      local stored = prefix:sub(entry.offset + 1, entry.offset + entry.stored_length)
      if sha256(stored) ~= entry.stored_digest then
        return nil, "the stored core for " .. name .. " does not match its digest"
      end
      local bytes = stored
      if entry.codec == codec_zstd then
        local decoded, decode_trouble = decode(stored, entry.length)
        if decoded == nil then
          return nil, "the core for " .. name .. " cannot be decoded: " .. decode_trouble
        end
        bytes = decoded
      end
      if #bytes ~= entry.length or sha256(bytes) ~= entry.digest then
        return nil, "the decoded core for " .. name .. " does not match its digest"
      end
      if bytes:sub(1, #placeholder_head) == placeholder_head then
        return nil, "no core for " .. name .. ": " .. (placeholder_reason(bytes) or "it holds a placeholder")
      end
      return { bytes = bytes, target_id = entry.target_id, configuration_id = entry.configuration_id,
        digest = entry.digest }, ""
    end
  end
  return nil, "the prefix's manifest has no core for " .. name
end

--- Rebuilds an artifact from `parts` (from `split`) with `database` in place of the original database, keeping the
--- same head and trailer kind with a new digest. Returns nil and an error message on failure.
function artifact.rejoin(parts: artifact.Split, database: string): string?, string
  if database:sub(1, #sqlite_header) ~= sqlite_header then
    return nil, "the new database has no SQLite header"
  end
  return layout.closed(if parts.host then host_trailer_magic else trailer_magic end,
    parts.head .. database, #parts.head, sha256), ""
end

--- Returns the system name ([`artifact.systems`]) whose launcher arm in `prefix` (a portable or kept prefix) names
--- the core for `target_id` and `configuration_id`, or nil if none matches.
function artifact.system_of(prefix: string, target_id: integer, configuration_id: integer): string?
  local arm = arm_for(arms_of(prefix:sub(1, shell_length)), target_id, configuration_id)
  return if arm ~= nil then arm.name else nil end
end

--- Returns the core, kept prefix and database from a host program's `bytes`, each verified against its manifest
--- digest. Returns nil and an error message on failure.
function artifact.host_parts(bytes: string): artifact.HostParts?, string
  local parts, trouble = artifact.split(bytes)
  if parts == nil then return nil, trouble end
  if not parts.host then return nil, "not a host program: it has a launcher" end
  local manifest, entries_trouble = entries_of(parts.head)
  if manifest == nil then return nil, entries_trouble end
  local entries = manifest.entries
  local first = entries[1]
  if first == nil or first.kind ~= kind_core or first.codec ~= codec_raw or first.offset ~= 0 or #entries > 2 then
    return nil, "not a host program's manifest"
  end
  local head = parts.head
  local core = head:sub(1, first.length)
  if #core ~= first.length or first.stored_length ~= first.length or first.stored_digest ~= first.digest or
      sha256(core) ~= first.digest then
    return nil, "its core does not match its digest"
  end
  -- The layout core/portable.c reads: zero padding after each range, the
  -- kept prefix at the core's aligned end, the manifest at the next.
  local function zero(from: integer, to: integer): boolean
    return head:sub(from + 1, to):find("[^\0]") == nil
  end
  local manifest_at = #head - manifest_length
  local ends = align(first.length, core_alignment)
  if ends > manifest_at or not zero(first.length, ends) then
    return nil, "its core's padding is not the host layout's"
  end
  local kept: string? = nil
  local second = entries[2]
  if second ~= nil then
    if second.kind ~= kind_kept or second.codec ~= codec_raw or second.offset ~= ends or
        second.length ~= second.stored_length or second.digest ~= second.stored_digest then
      return nil, "its second entry is not a kept prefix after its core"
    end
    local blob = head:sub(second.offset + 1, second.offset + second.stored_length)
    if #blob ~= second.stored_length or sha256(blob) ~= second.stored_digest then
      return nil, "its kept prefix does not match its digest"
    end
    kept = blob
    local blob_end = second.offset + second.stored_length
    ends = align(blob_end, core_alignment)
    if ends > manifest_at or not zero(blob_end, ends) then
      return nil, "its kept prefix's padding is not the host layout's"
    end
  end
  if ends ~= manifest_at then
    return nil, "its manifest does not follow its ranges"
  end
  return {
    core = { bytes = core, target_id = first.target_id,
      configuration_id = first.configuration_id, digest = first.digest },
    kept = kept,
    database = parts.database,
  }, ""
end

--- Returns a host program built from the portable program `bytes` for system `name` ([`artifact.systems`]), or nil
--- and an error message on failure. The host program places that system's core, decoded by `decode` as in
--- [`artifact.core_of`], at offset 0 so the kernel runs it without a launcher.
---
--- It also keeps the portable prefix without that core's stored range (because the raw core is already present), so
--- [`artifact.portable_of`] can add the launcher back. A wasm module keeps no prefix.
function artifact.host_of(bytes: string, name: string,
                          decode: function(frame: string, length: integer): string?, string): string?, string
  local parts, trouble = artifact.split(bytes)
  if parts == nil then return nil, trouble end
  if parts.host then return nil, "already a host program" end
  local prefix = parts.head
  local core, core_trouble = artifact.core_of(prefix, name, decode)
  if core == nil then return nil, core_trouble end
  if not artifact.launched(core.target_id) then
    return artifact.host_program(core, parts.database)
  end
  local manifest, entries_trouble = entries_of(prefix)
  if manifest == nil then return nil, entries_trouble end
  local entry = entry_for(manifest.entries, kind_core, core.target_id, core.configuration_id)
  if entry == nil then return nil, "the prefix's manifest has no core for " .. name end
  local kept = prefix:sub(1, entry.offset) .. prefix:sub(entry.offset + entry.stored_length + 1)
  return layout.host_program(core, parts.database, sha256, kept)
end

--- Returns the manifest of a host program's kept prefix `blob` and the entry for the core that was cut out (the
--- "hole"), which must match `core`. Returns nil, nil and an error message on failure.
local function hole_of(blob: string, core: raw_store.Core): Manifest?, Entry?, string
  local manifest, entries_trouble = entries_of(blob)
  if manifest == nil then return nil, nil, "its kept prefix: " .. entries_trouble end
  local hole = entry_for(manifest.entries, kind_core, core.target_id, core.configuration_id)
  if hole == nil then return nil, nil, "its kept prefix names no core for its own" end
  if hole.length ~= #core.bytes or hole.digest ~= core.digest then
    return nil, nil, "its kept prefix names another core than the one it runs"
  end
  if #blob + hole.stored_length ~= manifest.prefix_length or hole.offset < shell_length or
      hole.offset > #blob - manifest_length then
    return nil, nil, "its kept prefix does not fit its manifest"
  end
  return manifest, hole, ""
end

--- Result of restoring a portable prefix from a host program's kept prefix (`restore`).
local record Restored
  prefix: string
  identical: boolean
  database: string
end

local function restore(bytes: string, compress: function(string): string?, string,
                       cores?: {string}): Restored?, string
  local host, trouble = artifact.host_parts(bytes)
  if host == nil then return nil, trouble end
  local blob = host.kept
  if blob == nil then
    return nil, "it keeps no launcher: it was written as a host program alone"
  end
  local manifest, hole, hole_trouble = hole_of(blob, host.core)
  if manifest == nil or hole == nil then return nil, hole_trouble end
  local entries = manifest.entries
  if hole.codec ~= codec_zstd and hole.codec ~= codec_raw then
    return nil, "its kept prefix stores its core by an unknown codec"
  end
  -- Every other range is checked before any is copied: the kept prefix's
  -- own digest is in the same file, so it names only what was written.
  local function stored_at(entry: Entry): string
    local at = if entry.offset > hole.offset then entry.offset - hole.stored_length else entry.offset end
    return blob:sub(at + 1, at + entry.stored_length)
  end
  for _, entry in ipairs(entries) do
    if entry ~= hole and sha256(stored_at(entry)) ~= entry.stored_digest then
      return nil, "its kept range " .. tostring(entry.target_id) .. ":" .. tostring(entry.configuration_id) ..
        " does not match its digest"
    end
  end
  local arms = arms_of(blob:sub(1, shell_length))
  local wanted: mut {string:boolean} = {}
  if cores ~= nil then
    local known: mut {string:boolean} = {}
    local names: mut {string} = {}
    for _, arm in ipairs(arms) do
      known[arm.name] = true
      names[#names + 1] = arm.name
    end
    for _, name in ipairs(cores) do
      if known[name] ~= true then
        return nil, "no core for " .. name .. "; it carries " .. table.concat(names, ", ")
      end
      wanted[name] = true
    end
  end
  local function kept_core(entry: Entry): boolean
    if cores == nil then return true end
    local arm = arm_for(arms, entry.target_id, entry.configuration_id)
    return arm ~= nil and wanted[arm.name] == true
  end
  -- Re-encode the host core as its range stored it, if the copy carries it.
  local frame = host.core.bytes
  if hole.codec == codec_zstd and kept_core(hole) then
    local framed, why = compress(host.core.bytes)
    if framed == nil then return nil, "cannot compress its core: " .. why end
    frame = framed
  end
  local frame_digest = sha256(frame)
  if cores == nil and frame_digest == hole.stored_digest then
    local prefix = blob:sub(1, hole.offset) .. frame .. blob:sub(hole.offset + 1)
    return { prefix = prefix, identical = true, database = host.database }, ""
  end
  -- Lay the prefix out again from its parts.
  local targets: mut {Target} = {}
  for _, entry in ipairs(entries) do
    if entry.kind == kind_core then
      local arm = arm_for(arms, entry.target_id, entry.configuration_id)
      if arm == nil then
        return nil, "its kept launcher has no arm for a core its manifest names"
      end
      local core: Piece
      local stub: Piece? = nil
      if not kept_core(entry) then
        local text = artifact.placeholder(arm.name, packed_without(arm.name))
        local digest = sha256(text)
        core = { target_id = entry.target_id, configuration_id = entry.configuration_id,
          kind = kind_core, codec = codec_raw, offset = 0, stored = text,
          stored_digest = digest, length = #text, digest = digest }
      else
        local stored = if entry == hole then frame else stored_at(entry) end
        local stored_digest = if entry == hole then frame_digest else entry.stored_digest end
        core = { target_id = entry.target_id, configuration_id = entry.configuration_id,
          kind = kind_core, codec = entry.codec, offset = 0, stored = stored,
          stored_digest = stored_digest, length = entry.length, digest = entry.digest }
        if entry.codec == codec_zstd then
          local other = entry_for(entries, kind_stub, entry.target_id, entry.configuration_id)
          if other ~= nil then
            stub = { target_id = other.target_id, configuration_id = other.configuration_id,
              kind = kind_stub, codec = codec_raw, offset = 0, stored = stored_at(other),
              stored_digest = other.stored_digest, length = other.length, digest = other.digest }
          elseif artifact.launched(entry.target_id) then
            return nil, "its kept core for " .. arm.name .. " has no decoder stub"
          end
        end
      end
      targets[#targets + 1] = {
        target_id = entry.target_id, configuration_id = entry.configuration_id,
        configuration = "", target = arm.name, uname_os = arm.uname_os,
        uname_arch = arm.uname_arch, core = core, stub = stub,
      }
    end
  end
  local prefix, assemble_trouble = assemble(targets, false)
  if prefix == nil then return nil, assemble_trouble end
  return { prefix = prefix, identical = false, database = host.database }, ""
end

--- Rebuilds the portable program from a host program `bytes` created by [`artifact.host_of`], restoring the host core
--- into its kept prefix (compressed with `compress`, as in [`artifact.Packing`], if the kept manifest stores it
--- compressed). Returns nil and an error message on failure.
---
--- If `cores` is given, only those systems ([`artifact.systems`]) carry their cores; every other system gets a
--- placeholder ([`artifact.placeholder`]), and the launcher is written anew.
function artifact.portable_of(bytes: string, compress: function(string): string?, string,
                              cores?: {string}): artifact.Portable?, string
  local restored, trouble = restore(bytes, compress, cores)
  if restored == nil then return nil, trouble end
  local program, program_trouble = artifact.program(restored.prefix, restored.database)
  if program == nil then return nil, program_trouble end
  return { bytes = program, identical = restored.identical }, ""
end

--- Returns the portable prefix restored from a host program `bytes` written by `pack` ([`artifact.host_of`]), with
--- its host core put back as in [`artifact.portable_of`]. Returns nil and an error message on failure.
function artifact.kept_prefix(bytes: string, compress: function(string): string?, string): string?, string
  local restored, trouble = restore(bytes, compress)
  if restored == nil then return nil, trouble end
  return restored.prefix, ""
end

--- Returns the prefix for building a portable program: the prefix retained at startup, or, for a host program with a
--- kept prefix ([`artifact.host_of`]), that prefix with its host core restored ([`artifact.kept_prefix`]). Returns
--- nil and an error message on failure.
function artifact.portable_prefix(compress: function(string): string?, string): string?, string
  local prefix, trouble = artifact.trusted_prefix()
  if prefix ~= nil then return prefix, "" end
  local file, _ = artifact.trusted_file(true)
  if file == nil then return nil, trouble end
  local kept, kept_trouble = artifact.kept_prefix(file.bytes!, compress)
  if kept == nil then return nil, trouble .. "; " .. kept_trouble end
  return kept, ""
end

--- Returns the launcher and cores of a portable or host program `bytes` in manifest order, for display to a reader.
--- Returns nil and an error message on failure.
function artifact.parts(bytes: string): {artifact.Part}?, string
  local split, trouble = artifact.split(bytes)
  if split == nil then return nil, trouble end
  local out: mut {artifact.Part} = {}
  local function list(prefix: string, manifest: Manifest, launcher_state: string, core_state: string,
                      hole?: Entry): string?
    local entries = manifest.entries
    out[#out + 1] = { name = "launcher", state = launcher_state, size = shell_length }
    local arms = arms_of(prefix:sub(1, shell_length))
    for _, entry in ipairs(entries) do
      if entry.kind == kind_core then
        local arm = arm_for(arms, entry.target_id, entry.configuration_id)
        local name = if arm ~= nil then arm.name else
          "core " .. tostring(entry.target_id) .. ":" .. tostring(entry.configuration_id) end
        local state = core_state
        local stored = entry.stored_length
        if entry == hole then
          -- The host core, which the host program holds raw.
          state = "runs"
          stored = entry.length
        else
          local at = entry.offset
          if hole ~= nil and at > hole.offset then at = at - hole.stored_length end
          if entry.codec == codec_raw and prefix:sub(at + 1, at + #placeholder_head) == placeholder_head then
            state = "placeholder"
          end
        end
        out[#out + 1] = { name = name, state = state, size = stored }
      end
    end
    return nil
  end
  if not split.host then
    local manifest, manifest_trouble = entries_of(split.head)
    if manifest == nil then return nil, manifest_trouble end
    local why = list(split.head, manifest, "runs", "carried")
    if why ~= nil then return nil, why end
    return out, ""
  end
  local host, host_trouble = artifact.host_parts(bytes)
  if host == nil then return nil, host_trouble end
  local kept = host.kept
  if kept == nil then
    return { { name = "core " .. tostring(host.core.target_id) .. ":" .. tostring(host.core.configuration_id),
      state = "runs", size = #host.core.bytes } }, ""
  end
  local kept_manifest, hole, hole_trouble = hole_of(kept, host.core)
  if kept_manifest == nil or hole == nil then return nil, hole_trouble end
  local why = list(kept, kept_manifest, "kept", "kept", hole)
  if why ~= nil then return nil, why end
  return out, ""
end

return artifact
