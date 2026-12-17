--- The module store, as the core provides it. `require` reads a database
--- and nothing else; these are the ways in that `require` does not cover.
--- @kind binding

local type sqlite = require("internal.cosmic.sqlite")

local record store
  --- The running core, as trusted_core hands it over.
  record Core
    --- The core's exact bytes, as the artifact holds them.
    bytes: string
    --- The target the artifact's manifest names it by.
    target_id: integer
    --- The configuration the artifact's manifest names it by.
    configuration_id: integer
    --- Its SHA-256 digest, as 32 raw bytes, which its bytes match.
    digest: string
  end

  --- The file the running artifact was started from, as trusted_file
  --- hands it over.
  record ArtifactFile
    --- Its size in bytes.
    size: integer
    --- Its mode.
    mode: integer
    --- Its device and inode.
    dev: integer
    ino: integer
    --- Its modification and change times: seconds, and the nanoseconds
    --- beyond them.
    mtime: integer
    mtime_ns: integer
    ctime: integer
    ctime_ns: integer
    --- Its bytes, where they were asked for.
    bytes: string
  end

  --- The paths of the files the runtime holds open for the store: each
  --- database `require` searches, then its `-wal` and `-shm` siblings.
  paths: function(): {string}

  --- Opens a projected module database and searches it ahead of every other.
  attach: function(path: string): boolean, string

  --- One module's compiled bytes, for a caller that must load the chunk
  --- in an environment of its own.
  bytecode: function(name: string): string?, string

  --- One entry of the meta table, which is where the build records what
  --- it decided. Nil when no database holds that key.
  meta: function(key: string): string?

  --- One module's Teal source, or a declaration's, from the binary's own
  --- database and no other: what a checker building another tree needs
  --- to type a `require` of this one's modules.
  source: function(name: string): string?, string

  --- Every database `require` searches, in search order, each as a
  --- borrowed [`cosmic.sqlite`] handle that reads only and never closes
  --- the connection under it.
  databases: function(): {sqlite.Handle}

  --- Calls the function searching only the binary's own database, then
  --- puts every other back, whether it returned or raised.
  alone: function(function())

  --- The names the binary's own `imports` table records a module
  --- requiring, sorted: none for a name it holds no row of. Nil and why
  --- when the query failed.
  requires: function(name: string): {string}?, string

  --- One time zone's TZif file, by IANA name, from the binary's own
  --- database: nil and why when it carries no such zone or the query
  --- failed.
  zoneinfo: function(name: string): string?, string

  --- Every time zone name the binary's own database carries, as a set,
  --- or nil and why when the query failed.
  zone_names: function(): {string:boolean}?, string

  --- What this process has read of the binary's own modules so far: each
  --- module, stub or declaration read by name, in the order first read,
  --- and why it read every module's contents another way (a scan, the
  --- program's bytes), "" where it has not. What a test's key could hold
  --- in place of every module (internal/build/test_worker.tl).
  observed: function(): {string}, string

  --- Private retained-artifact capability. Only trusted internal.build.artifact receives
  --- this raw table; cosmic.store deliberately exposes no wrapper for it.
  trusted_prefix: function(): string?, string

  --- Private: the running core's exact bytes, checked against its manifest,
  --- which a host program is made from.
  trusted_core: function(): Core?, string

  --- Private: the bytes of the database the running artifact carries, a
  --- host program's or a portable one's. Nil and why for a bare core
  --- started on a database.
  trusted_database: function(): string?, string

  --- Private: the file the running artifact was started from, from its
  --- retained descriptor: its identity and times, and its bytes where
  --- `bytes` is true. Nil and why where none is retained (a split or native start).
  trusted_file: function(bytes: boolean): ArtifactFile?, string
end

return store
