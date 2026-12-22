--- The shared caches' format names and creation statements, owned by the
--- build. Writers initialize only their current tables; maintenance reads
--- these definitions without opening a cache through a writer or migrating it.
--- No compiler, test coordinator, CLI or SQLite connection belongs here.

--- A table name's prefix and the version of it that is current. A local type, so the module table gains no
--- field for it.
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
  --- Current closure-store digest table.
  mut stores: string
  --- Current table of what each test that runs the program read of its modules.
  mut observed: string
  --- Compile/parse prefixes and current versions, for writer migration.
  mut compile_versions: {Version}
  --- What the name of every table that a shared cache has held begins with, before its version's number.
  mut prefixes: {string}
  --- Statements the compile cache initializes with.
  mut compiles: {string}
  --- Current table of the boot bridge's compiles (core/bridge.lua), which
  --- only the bridge writes, in plain Lua before any Teal has loaded.
  mut bridge: string
  --- Statements the bridge makes its table with; core/bridge.lua holds
  --- the same ones.
  mut bridge_statements: {string}
  --- Statements the verdict cache initializes with.
  mut verdicts: {string}
  --- The supported observation-keyed verdict table, retained by current writers.
  mut legacy_verdicts: string
end

local compiled <const> = "compiled_v2"
local parsed <const> = "parsed_v1"
local compressed <const> = "compressed_v1"
local bridge <const> = "bridge_v2"
local declared <const> = "declared_v1"
local stores <const> = "stores_v1"
local observed <const> = "observed_v1"
cache_formats.compiled, cache_formats.parsed, cache_formats.compressed = compiled, parsed, compressed
cache_formats.declared, cache_formats.stores, cache_formats.observed = declared, stores, observed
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
  -- `requires` apart from `rows`, and not deflated: [`internal.build.importer`]'s
  -- fixed point reads it of every source, where it takes `rows` only
  -- of the analyzer it settles on.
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
  -- A static file's gzip and zstd as [`internal.build.writer`] keeps them in a working database's `compressed`, by the same
  -- key; NULL where one is not worth keeping. `digest` is of the key and both, so a damaged row is a miss.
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

-- Not in `compiles`: [`internal.build.shared_compiles`] makes and drops only its
-- own tables, and the bridge makes this one when it first keeps a row.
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
  "CREATE TABLE IF NOT EXISTS " .. stores .. [[ (address TEXT PRIMARY KEY,
                                                digest TEXT NOT NULL,
                                                used_ns INTEGER NOT NULL)]],
  "CREATE INDEX IF NOT EXISTS " .. stores .. "_by_use ON " .. stores .. " (used_ns)",
  -- `verdict` is the key of the row of `declared` the test passed under, whose coverage and duration a run that
  -- stands on these reads takes.
  "CREATE TABLE IF NOT EXISTS " .. observed .. [[ (rest_key TEXT PRIMARY KEY,
                                                  names BLOB NOT NULL,
                                                  digest TEXT NOT NULL,
                                                  verdict TEXT NOT NULL,
                                                  used_ns INTEGER NOT NULL)]],
  "CREATE INDEX IF NOT EXISTS " .. observed .. "_by_use ON " .. observed .. " (used_ns)",
  "CREATE INDEX IF NOT EXISTS " .. observed .. "_by_verdict ON " .. observed .. " (verdict)",
}

--- The observation format that preceded declared-input verdicts. Only this
--- version's historical shape is supported; a number in a name is no schema.
cache_formats.legacy_verdicts = [[CREATE TABLE verdicts_v4 (key TEXT PRIMARY KEY,
  test TEXT NOT NULL, module_key TEXT NOT NULL, reads BLOB NOT NULL,
  hits BLOB NOT NULL, elapsed_ns INTEGER NOT NULL, used_ns INTEGER NOT NULL,
  origin TEXT NOT NULL)]]

return cache_formats
