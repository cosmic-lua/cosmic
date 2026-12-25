--- The fixed terms of the artifact layout (version 3) that every writer of
--- one shares: [`internal.build.artifact`], which writes portable and host programs
--- for the build, and [`cosmic.store`]'s [`Store.host_program`], which
--- writes a host program for any program that asks. A host program is the
--- running core at offset 0, zero-filled to the core alignment, a manifest
--- naming it as the one entry (a raw core), a database, the digest of all of
--- that and a trailer whose magic says host: the kernel runs it directly, with no launcher, where
--- that core runs. It requires nothing at run time (only a type), so a verdict key that turns on it
--- turns on the layout alone.
---
---     local layout = require("internal.cosmic.artifact_layout")
---     print(layout.version) -- 3

local type raw_store = require("internal.cosmic.store")

local record artifact_layout
  --- The layout version this writer writes and its readers read.
  version: integer
  --- The bytes of a portable program's launcher, ahead of its cores.
  shell_length: integer
  --- What each core's offset is a multiple of.
  core_alignment: integer
  --- The bytes the manifest takes, zero-filled past its entries.
  manifest_length: integer
  --- The bytes of the manifest's head, ahead of its first entry.
  manifest_header_length: integer
  --- The bytes of one entry of the manifest.
  entry_length: integer
  --- The bytes of the digest between the database and the trailer: the raw
  --- SHA-256 of every byte ahead of it.
  digest_length: integer
  --- The bytes of the trailer, at the file's end.
  trailer_length: integer
  --- The manifest's magic, its first 8 bytes.
  manifest_magic: string
  --- A portable program's trailer magic.
  trailer_magic: string
  --- A host program's trailer magic.
  host_trailer_magic: string
  --- What a SQLite database begins with.
  sqlite_header: string
  --- An entry's kind: a core.
  kind_core: integer
  --- An entry's kind: the stub that decodes a compressed core.
  kind_stub: integer
  --- An entry's kind: a portable prefix a host program keeps, so the
  --- launcher can be added back (its host core's stored range cut out,
  --- since the host program holds that core raw at offset 0).
  kind_kept: integer
  --- An entry's codec: its bytes stored as they are.
  codec_raw: integer
  --- An entry's codec: its bytes stored as a zstd frame.
  codec_zstd: integer
end

artifact_layout.version = 3
artifact_layout.shell_length = 16384
artifact_layout.core_alignment = 16384
artifact_layout.manifest_length = 4096
artifact_layout.manifest_header_length = 32
artifact_layout.entry_length = 104
artifact_layout.digest_length = 32
artifact_layout.trailer_length = 48
artifact_layout.manifest_magic = "CosmicM1"
artifact_layout.trailer_magic = "CosmicT1"
artifact_layout.host_trailer_magic = "CosmicH1"
artifact_layout.sqlite_header = "SQLite format 3\0"
artifact_layout.kind_core = 1
artifact_layout.kind_stub = 2
artifact_layout.kind_kept = 3
artifact_layout.codec_raw = 0
artifact_layout.codec_zstd = 1

--- `value` rounded up to a multiple of `boundary`.
function artifact_layout.align(value: integer, boundary: integer): integer
  return ((value + boundary - 1) // boundary) * boundary
end

--- One manifest entry's bytes: the target and configuration it is for,
--- its kind and codec, where its stored bytes start and their digest,
--- then the length and digest of what they decode to.
function artifact_layout.entry(target_id: integer, configuration_id: integer, kind: integer,
                               codec: integer, offset: integer, stored: string,
                               stored_digest: string, length: integer, digest: string): string
  return string.pack(">I4I4I4I4I8I8", target_id, configuration_id, kind, codec, offset, #stored) ..
    stored_digest .. string.pack(">I8", length) .. digest
end

--- The trailer of `magic` that ends a program whose head (everything ahead of its database) and database have these
--- lengths.
function artifact_layout.trailer(magic: string, head_length: integer, database_length: integer): string
  local L = artifact_layout
  return magic .. string.pack(">I4I4I8I8I8I8", L.version, L.trailer_length,
    head_length - L.manifest_length, L.manifest_length, head_length, database_length)
end

--- The program whose head and database are `body`, the head `head_length` bytes of it: `body`, its digest by
--- `sha256`, and a trailer of `magic`.
function artifact_layout.closed(magic: string, body: string, head_length: integer,
                                sha256: function(string): string): string
  local digest = sha256(body)
  assert(#digest == artifact_layout.digest_length, "a program is closed by a raw SHA-256")
  return body .. digest .. artifact_layout.trailer(magic, head_length, #body - head_length)
end

--- A host program of `core` and `database` (see the top of this module).
--- With `kept`, it keeps those bytes too, right behind the core's padding,
--- as a second entry of kind `kind_kept`: the portable prefix it was cut
--- from, less its host core's stored range ([`internal.build.artifact`]'s `host_of`).
--- The caller passes `sha256`, which gives the 32 raw bytes of a string's
--- SHA-256, so this module requires nothing.
--- Nil and why when `database` has no SQLite header or `core` is empty
--- or has no digest.
function artifact_layout.host_program(core: raw_store.Core, database: string,
                                      sha256: function(string): string, kept?: string): string?, string
  local L = artifact_layout
  if #database < #L.sqlite_header or database:sub(1, #L.sqlite_header) ~= L.sqlite_header then
    return nil, "host program database has no SQLite header"
  end
  if #core.bytes == 0 or #core.digest ~= 32 then
    return nil, "host program core is empty or has no digest"
  end
  if kept == "" then
    return nil, "host program kept prefix is empty"
  end
  local core_end = L.align(#core.bytes, L.core_alignment)
  local manifest_offset = core_end
  local entries = L.entry(core.target_id, core.configuration_id,
    L.kind_core, L.codec_raw, 0, core.bytes, core.digest, #core.bytes, core.digest)
  local count = 1
  local parts: mut {string} = { core.bytes, string.rep("\0", core_end - #core.bytes) }
  if kept ~= nil then
    local digest = sha256(kept)
    entries = entries .. L.entry(core.target_id, core.configuration_id,
      L.kind_kept, L.codec_raw, core_end, kept, digest, #kept, digest)
    count = 2
    manifest_offset = L.align(core_end + #kept, L.core_alignment)
    parts[#parts + 1] = kept
    parts[#parts + 1] = string.rep("\0", manifest_offset - core_end - #kept)
  end
  local prefix_length = manifest_offset + L.manifest_length
  local manifest = L.manifest_magic .. string.pack(">I4I4I8I4I4", L.version, L.manifest_length,
    prefix_length, count, L.entry_length) .. entries
  parts[#parts + 1] = manifest
  parts[#parts + 1] = string.rep("\0", L.manifest_length - #manifest)
  parts[#parts + 1] = database
  return L.closed(L.host_trailer_magic, table.concat(parts), prefix_length, sha256), ""
end

return artifact_layout
