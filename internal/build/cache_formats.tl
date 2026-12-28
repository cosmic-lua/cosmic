--- The shared caches' format names and creation statements, owned by the
--- build. Writers initialize only their current tables; maintenance reads
--- these definitions without opening a cache through a writer or migrating it.
--- No compiler, test coordinator, CLI or SQLite connection belongs here.

--- A table name prefix and its current version. A local type, so the module table gains no field for it.
local record Version
  prefix: string
  number: integer
end

local record cache_formats
  --- Current compiled-module table.
  mut compiled: string
  --- Current parsed-source table.
  mut parsed: string
  --- Current table of static files' gzip and zstd ([`internal.build.writer`]'s `compressed`).
  mut compressed: string
  --- Current declared-input verdict table.
  mut declared: string
  --- Current table of what each test that runs the program read of the program: its modules, tables and `meta` rows.
  mut observed: string
  --- Compile/parse prefixes and current versions, for writer migration.
  mut compile_versions: {Version}
  --- Table name prefixes (before the version number) for every table a shared cache has held.
  mut prefixes: {string}
  --- Statements the compile cache initializes with.
  mut compiles: {string}
  --- Current table of the boot bridge's compiles (core/bridge.lua). Only the bridge writes this table, in plain Lua
  --- before any Teal loads.
  mut bridge: string
  --- Statements that create the bridge table. core/bridge.lua holds the same statements.
  mut bridge_statements: {string}
  --- Statements the verdict cache initializes with.
  mut verdicts: {string}
  --- The supported tables of earlier formats, retained by current writers.
  mut legacy_verdicts: {string}
end

local compiled <const> = "compiled_v2"
local parsed <const> = "parsed_v1"
local compressed <const> = "compressed_v1"
local bridge <const> = "bridge_v2"
local declared <const> = "declared_v1"
local observed <const> = "observed_v1"
cache_formats.compiled, cache_formats.parsed, cache_formats.compressed = compiled, parsed, compressed
cache_formats.declared, cache_formats.observed = declared, observed
cache_formats.bridge = bridge
cache_formats.compile_versions = { { prefix = "compiled_v", number = 2 }, { prefix = "parsed_v", number = 1 },
  { prefix = "compressed_v", number = 1 } }

cache_formats.prefixes = { "compiled_v", "parsed_v", "compressed_v", "bridge_v", "declared_v", "stores_v", "observed_v",
  "verdicts_v", "check_memo_v" }

cache_formats.compiles = {
  "CREATE TABLE IF NOT EXISTS " .. compiled .. [[ (key TEXT PRIMARY KEY,
                                                  lua BLOB NOT NULL,
                                                  bytecode BLOB NOT NULL,
                                                  refs BLOB NOT NULL,
                                                  digest TEXT NOT NULL,
                                                  size INTEGER NOT NULL,
                                                  used_ns INTEGER NOT NULL)]],
  "CREATE INDEX IF NOT EXISTS " .. compiled .. "_by_use ON " .. compiled .. " (used_ns)",
  -- `requires` holds the names found by parsing, one per line, stored separately from `rows` and not deflated.
  "CREATE TABLE IF NOT EXISTS " .. parsed .. [[ (analyzer TEXT NOT NULL,
                                                source_hash TEXT NOT NULL,
                                                mapped INTEGER NOT NULL,
                                                requires TEXT NOT NULL,
                                                rows BLOB NOT NULL,
                                                digest TEXT NOT NULL,
                                                size INTEGER NOT NULL,
                                                used_ns INTEGER NOT NULL,
                                                PRIMARY KEY (analyzer, source_hash, mapped))]],
  "CREATE INDEX IF NOT EXISTS " .. parsed .. "_by_use ON " .. parsed .. " (used_ns)",
  "CREATE INDEX IF NOT EXISTS " .. parsed .. "_by_source ON " .. parsed .. " (source_hash)",
  -- A static file's gzip and zstd output, keyed the same as [`internal.build.writer`]'s `compressed` table in a
  -- working database. Either column is NULL if that format is not worth keeping. `digest` covers the key and both
  -- columns, so a damaged row is a miss.
  "CREATE TABLE IF NOT EXISTS " .. compressed .. [[ (path TEXT NOT NULL,
                                                    sha256 TEXT NOT NULL,
                                                    rules TEXT NOT NULL,
                                                    core TEXT NOT NULL,
                                                    gzip BLOB,
                                                    zstd BLOB,
                                                    digest TEXT NOT NULL,
                                                    size INTEGER NOT NULL,
                                                    used_ns INTEGER NOT NULL,
                                                    PRIMARY KEY (path, sha256, rules, core))]],
  "CREATE INDEX IF NOT EXISTS " .. compressed .. "_by_use ON " .. compressed .. " (used_ns)",
}

-- Not in `compiles`: [`internal.build.shared_compiles`] creates and drops only its own tables, and the bridge creates
-- this table when it first stores a row.
cache_formats.bridge_statements = {
  "CREATE TABLE IF NOT EXISTS " .. bridge .. [[ (key TEXT PRIMARY KEY,
                                                kind TEXT NOT NULL,
                                                declared TEXT NOT NULL,
                                                payload BLOB NOT NULL,
                                                digest TEXT NOT NULL,
                                                size INTEGER NOT NULL,
                                                used_ns INTEGER NOT NULL)]],
  "CREATE INDEX IF NOT EXISTS " .. bridge .. "_by_use ON " .. bridge .. " (used_ns)",
}

cache_formats.verdicts = {
  "CREATE TABLE IF NOT EXISTS " .. declared .. [[ (key TEXT PRIMARY KEY,
                                                  test TEXT NOT NULL,
                                                  hits BLOB NOT NULL,
                                                  elapsed_ns INTEGER NOT NULL,
                                                  used_ns INTEGER NOT NULL,
                                                  origin TEXT NOT NULL,
                                                  parts TEXT NOT NULL DEFAULT '')]],
  "CREATE INDEX IF NOT EXISTS " .. declared .. "_by_use ON " .. declared .. " (used_ns)",
  -- `verdict` is the key of the `declared` row the test passed under. A run that relies on these reads takes that
  -- row's coverage and duration.
  "CREATE TABLE IF NOT EXISTS " .. observed .. [[ (rest_key TEXT PRIMARY KEY,
                                                  names BLOB NOT NULL,
                                                  digest TEXT NOT NULL,
                                                  verdict TEXT NOT NULL,
                                                  used_ns INTEGER NOT NULL)]],
  "CREATE INDEX IF NOT EXISTS " .. observed .. "_by_use ON " .. observed .. " (used_ns)",
  "CREATE INDEX IF NOT EXISTS " .. observed .. "_by_verdict ON " .. observed .. " (verdict)",
}

--- Earlier table formats that an older cache file may still hold: verdicts by what a test was observed to read, and
--- the digest of each closure store's bytes. Only their historical shape is supported. A number in a name is not a
--- schema.
cache_formats.legacy_verdicts = {
  [[CREATE TABLE verdicts_v4 (key TEXT PRIMARY KEY,
  test TEXT NOT NULL, module_key TEXT NOT NULL, reads BLOB NOT NULL,
  hits BLOB NOT NULL, elapsed_ns INTEGER NOT NULL, used_ns INTEGER NOT NULL,
  origin TEXT NOT NULL)]],
  "CREATE TABLE stores_v1 (address TEXT PRIMARY KEY, digest TEXT NOT NULL, used_ns INTEGER NOT NULL)",
}

return cache_formats
