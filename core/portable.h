/*
 * Cosmic portable artifact format, version 3.
 *
 * All integers are unsigned and big endian.  The file is:
 *
 *   16 KiB shell header
 *   16 KiB-aligned exact stored slices (cores and decoder stubs), with
 *   zero-filled gaps
 *   one 4 KiB manifest block
 *   SQLite database
 *   SHA-256 of every byte above[32]
 *   48-byte trailer
 *
 * The manifest header is 32 bytes:
 *
 *   magic[8], version:u32, encoded_length:u32, prefix_length:u64,
 *   entry_count:u32, entry_length:u32
 *
 * Each 104-byte entry is:
 *
 *   target_id:u32, configuration_id:u32, kind:u32, codec:u32,
 *   offset:u64, stored_length:u64, stored_sha256[32],
 *   length:u64, sha256[32]
 *
 * `offset`, `stored_length` and `stored_sha256` locate and name the bytes in
 * the file; `length` and `sha256` name the core those bytes decode to, and
 * are the core's identity everywhere else (the cache entry, the stamp, the
 * runtime digest).  A `kind` of COSMIC_PORTABLE_KIND_CORE is a core and
 * COSMIC_PORTABLE_KIND_STUB the decoder stub of the same target and
 * configuration; a stub is always raw.  A `codec` of
 * COSMIC_PORTABLE_CODEC_RAW stores the bytes as they are (stored length and
 * digest equal length and digest) and COSMIC_PORTABLE_CODEC_ZSTD stores one
 * zstd frame, which the stub decodes.  The identity of an entry is its
 * target, configuration and kind, and is unique.  A compressed core of a
 * target the release mask names needs a stub entry.  The core for wasm has
 * none, since no launcher starts it: a program for wasm is written from it.
 *
 * Entries occupy the start of the manifest block and the rest is zero.  The
 * fixed manifest block lets program(prefix, database) locate it without
 * searching bytes that belong to a core.  The trailer is:
 *
 *   magic[8], version:u32, encoded_length:u32,
 *   manifest_offset:u64, manifest_length:u64,
 *   database_offset:u64, database_length:u64
 *
 * Nothing at startup reads the digest ahead of the trailer: a start checks the
 * core it runs, and hashing the whole file would cost more than the start.
 * The verbs that copy a program or list what it holds check it (cosmic pack,
 * cosmic bom FILE), so damage to a database or another system's core is found
 * there.
 *
 * A host program is the same pieces with no launcher and one raw core, the
 * running host's, at the very start of the file so that the kernel executes
 * it directly:
 *
 *   exact raw core, zero-filled to a 16 KiB boundary
 *   one 4 KiB manifest block with one entry, at offset 0
 *   SQLite database
 *   SHA-256 of every byte above[32]
 *   48-byte trailer whose magic is COSMIC_HOST_TRAILER_MAGIC
 *
 * It runs only where its core does.  It may keep one more range, a whole
 * portable prefix (launcher, stored cores and stubs, and their manifest), so
 * that the launcher can be added back:
 *
 *   exact raw core, zero-filled to a 16 KiB boundary
 *   kept portable prefix, zero-filled to a 16 KiB boundary
 *   one 4 KiB manifest block with two entries: the core at offset 0, then
 *   the kept prefix (COSMIC_PORTABLE_KIND_KEPT, raw) right after it
 *   SQLite database
 *   SHA-256 of every byte above[32]
 *   48-byte trailer whose magic is COSMIC_HOST_TRAILER_MAGIC
 *
 * Startup never reads the kept prefix: it is bytes to copy, which the
 * writer that adds the launcher back checks against the entry's digest.
 * A portable artifact carries no kept range.
 *
 * build.zig is the authority on targets.  It compiles the release target
 * mask and release configuration id into portable.c; they are not repeated
 * here.  A prefix may carry entries beyond the required release ones (the
 * core for wasm, or a sanitized core).
 */

#ifndef COSMIC_PORTABLE_H
#define COSMIC_PORTABLE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#define COSMIC_PORTABLE_VERSION 3u
#define COSMIC_PORTABLE_SHELL_LENGTH UINT64_C(16384)
#define COSMIC_PORTABLE_CORE_ALIGNMENT UINT64_C(16384)
#define COSMIC_PORTABLE_MANIFEST_LENGTH UINT64_C(4096)
#define COSMIC_PORTABLE_MANIFEST_HEADER_LENGTH 32u
#define COSMIC_PORTABLE_ENTRY_LENGTH 104u
#define COSMIC_PORTABLE_TRAILER_LENGTH UINT64_C(48)
#define COSMIC_PORTABLE_MAX_ENTRIES 8u
#define COSMIC_PORTABLE_SHA256_LENGTH 32u

#define COSMIC_PORTABLE_MANIFEST_MAGIC "CosmicM1"
#define COSMIC_PORTABLE_TRAILER_MAGIC "CosmicT1"
#define COSMIC_HOST_TRAILER_MAGIC "CosmicH1"
#define COSMIC_PORTABLE_MAGIC_LENGTH 8u

#define COSMIC_PORTABLE_KIND_CORE 1u
#define COSMIC_PORTABLE_KIND_STUB 2u
#define COSMIC_PORTABLE_KIND_KEPT 3u
#define COSMIC_PORTABLE_CODEC_RAW 0u
#define COSMIC_PORTABLE_CODEC_ZSTD 1u

struct cosmic_portable_entry {
  uint32_t target_id;
  uint32_t configuration_id;
  uint32_t kind;
  uint32_t codec;
  /* Where the stored bytes lie, how long they are and what they hash to. */
  uint64_t offset;
  uint64_t stored_length;
  unsigned char stored_sha256[COSMIC_PORTABLE_SHA256_LENGTH];
  /* The core they decode to: its length and digest, which equal the stored
   * ones for a raw entry. */
  uint64_t length;
  unsigned char sha256[COSMIC_PORTABLE_SHA256_LENGTH];
};

struct cosmic_portable {
  uint64_t prefix_length;
  uint64_t manifest_offset;
  uint64_t manifest_length;
  uint64_t database_offset;
  uint64_t database_length;
  uint32_t entry_count;
  struct cosmic_portable_entry entries[COSMIC_PORTABLE_MAX_ENTRIES];
  struct cosmic_portable_entry selected;
};

enum cosmic_artifact_format {
  COSMIC_ARTIFACT_PORTABLE,
  COSMIC_ARTIFACT_HOST
};

#define COSMIC_ARTIFACT_PATH_CAPACITY 4096u

/* One portable artifact descriptor, owned until its database closes. */
struct cosmic_artifact {
  char logical_path[COSMIC_ARTIFACT_PATH_CAPACITY];
  int fd;
  uint64_t device;
  uint64_t inode;
  uint64_t file_size;
  struct cosmic_portable portable;
  /* A host program: the file is the running core itself. A split start
   * (`split`) is one too: `fd` is its core, with no database behind it. */
  int host;
  /* A split start (`--database`): `fd` holds the bare core, `logical_path`
   * names the database it runs against, and `portable.selected` is that
   * core with the digest the database records for it. */
  int split;
  /* A split start's database descriptor, which its connection reads
   * through, where `database_held`: a relaunch hands it on
   * ([`Proc.relaunch`]), so the child reads the file this process checked
   * and never opens the path again. */
  int database_held;
  int database_fd;
  /* Whether the selected core's bytes have been hashed against the
   * manifest's digest: 0 not yet, 1 they match, -1 they differ. A portable
   * start checks the cached raw core at startup; a host program hashes its
   * range only when its identity is asked for; a compressed range is never
   * hashed against the raw digest. */
  int core_checked;
};

/*
 * Validates framing, ranges, identities and padding for the given format,
 * without choosing a core or requiring this build's release targets. Nonzero
 * target and configuration IDs need not be known to this build. On success
 * `selected` remains zero; on failure every byte of *out is zero and *error
 * optionally names the rejected invariant. Success clears *error.
 *
 * This checks only the SQLite header, not database integrity, and does not
 * validate core digests or native executable headers. The caller keeps fd
 * open and its contents unchanged while using the resulting ranges.
 */
bool cosmic_artifact_decode (int fd, enum cosmic_artifact_format format,
                             struct cosmic_portable *out, const char **error);

/*
 * Decodes and validates the file currently held open by fd.  target_id and
 * configuration_id are the running core's compiled fields.  On every error
 * this returns false, leaves all of *out zero, and optionally names the
 * rejected invariant through *error.  It returns true only after every range
 * is safe to use and `selected` matches the compiled fields.
 */
bool cosmic_portable_decode (int fd, uint32_t target_id,
                             uint32_t configuration_id,
                             struct cosmic_portable *out,
                             const char **error);

/*
 * Decodes and validates a host program held open by fd, the same way: one
 * entry, the compiled one, at offset 0. Its core's digest is not checked
 * here; see cosmic_artifact_core_matches.
 */
bool cosmic_host_decode (int fd, uint32_t target_id, uint32_t configuration_id,
                         struct cosmic_portable *out, const char **error);

/* Whether the file held open by fd ends in a host program trailer. */
bool cosmic_host_trailer (int fd);

void cosmic_artifact_init (struct cosmic_artifact *artifact);
void cosmic_artifact_close (struct cosmic_artifact *artifact);
/* Reads exactly `length` bytes at `offset` of `fd` into `into`, through
 * EINTR: false when they cannot all be read. */
bool cosmic_read_at (int fd, void *into, size_t length, uint64_t offset);
/* Reads exactly `length` bytes at `offset` of the artifact into `into`:
 * false when they cannot all be read. */
bool cosmic_artifact_read (const struct cosmic_artifact *artifact, void *into,
                           size_t length, uint64_t offset);

#endif
