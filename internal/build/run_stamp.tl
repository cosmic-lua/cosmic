--- Tracks the last good build for a file run (`cosmic f.tl` in a tree). If nothing a build reads has changed, the run
--- reuses the existing projection without deriving, compiling, or writing.
---
--- The writer leaves a projection untouched if its file signature ([`internal.build.writer`]'s `signature_sql`)
--- matches what it would write. That signature depends on the working database rows: the plan and inputs derived and
--- compiled from the staged files, the staged files themselves, the zones, the web assets, the identities in `meta`,
--- and the link resolution digest ([`link_index.digest`]). The key here digests the inputs that produce those rows,
--- taken after staging and before deriving:
---
--- - every staged file, link file, tool file, zone, and web asset;
--- - the `derived` rows and plan left by the last build (a refused build of a tree later reverted leaves different
---   rows, and tree checks read what each compile in the plan kept, [`internal.build.tree_checks.checked`]);
--- - the links digest;
--- - the identities of the running binary (what compiles, writes, links against, and boots);
--- - the module named by the run.
---
--- If a run's key matches the one kept by the last good run of its module, and the projection's signature matches the
--- one that run wrote, the run would write that projection again. A run keeps its key only if its build left nothing
--- out and refused nothing, so a run that warned of a module builds and warns again.
---
--- After a build writes its projection, the key is computed again from what that write signed: the digest of the rows
--- the build made (which the next run's stage finds) and the links digest. Neither is read again from the working
--- database because the write has ended its transaction. Another run may have staged an edit there, and a key over
--- that edit beside this projection would hold for a tree this build never saw.

local type work_schema = require("internal.build.work_schema")
local type Database = work_schema.Database
local build_paths = require("internal.build.paths")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local run_inputs = require("internal.build.run_inputs")
local Store = require("cosmic.store")

local record run_stamp
  --- Returns the identity that keys a compile by this binary ([`internal.build.code_identity`]'s `coded`), so a
  --- project's rows made by another compiler are compiled again.
  own_tool: function(): string

  --- Returns [`run_stamp.own_tool`] as the build that wrote this binary left it, without checking it against the
  --- binary's rows ([`internal.build.code_identity`]'s `coded_as_written`). That check digests every module, which is
  --- a third of a run that finds its last good run. Use this only for the key of such a lookup: the kept runs belong
  --- to tools whose stamp was checked, so a binary whose rows changed since may match a run of the tool it was made
  --- from, not its own. No compile is keyed by it.
  tool_as_written: function(): string

  --- Returns the key for a run of module `target` in a tree, compiled with `tool` (the tool string passed to
  --- [`importer.compile_for`]). Set `own` to true for cosmic's own tree; `db` is the working database as the stage
  --- left it, with its transaction open. Returns nil if `db` or the links cannot provide a key.
  key: function(db: Database, own: boolean, tool: string, target: string): string?

  --- Returns the key that the next run of `target`, compiled with `tool`, finds after a write whose rows digested to
  --- `rows` and links to `links` ([`writer.signed`]). Returns nil if the write ended with no digest of its rows.
  key_of: function(tool: string, target: string, rows: string, links: string): string?

  --- Records the build that a stale tool rebuilt itself from as the last good build of the whole project, for the
  --- tool made from the projection at `projection`. That tool then finds the tree already built, as it would have
  --- built it itself. `tool` is what compiled the build, and `signed` is what the write signed. The key uses the
  --- identities recorded in `projection`, which are the identities the new tool carries. The caller has verified that
  --- the build refused nothing and that the tree's own writer wrote it. A key for a tool made by another compiler
  --- does not match that tool, so it builds.
  leave: function(dir: string, projection: string, tool: string, rows: string, links: string, signature: string)

  --- Returns true if the run with `key` is the last good run of `target` in the tree directory `dir`, and the
  --- projection at `projection` is the one that run left.
  holds: function(dir: string, key: string, target: string, projection: string): boolean

  --- Records `key` as the last good run of `target` in `dir`, beside `signature` from the projection its build wrote
  --- ([`writer.signed`]). A failure to record it only costs the next run its shortcut, so this function returns
  --- nothing.
  mark: function(dir: string, key: string, target: string, signature: string)
  --- The target under which a build of the whole project records its last good run (not a module name).
  whole: string
end

--- Returns the path in `dir` that stores the last good run of `target`.
local function file_of(dir: string, target: string): string
  return dir .. "/runs/" .. Hash.hex_sha256(target)
end

--- Returns the signature carried by the projection at `path`, or nil if none can be read.
local function signature_of(path: string): string?
  local db, _ = Sqlite.open(path)
  if db == nil then return nil end
  local row, _ = db:one("SELECT value FROM meta WHERE key = 'projected'")
  local _, _ = db:close()
  if row == nil then return nil end
  return row:as_text(1)
end

run_stamp.whole = ""

function run_stamp.own_tool(): string
  return require("internal.build.code_identity").coded()
end

function run_stamp.tool_as_written(): string
  return require("internal.build.code_identity").coded_as_written()
end

--- Returns the key for a build of `target` by `tool`, over the digest of its rows, its links, and the `identities` of
--- the tool that finds it (`boot_hash`, `image_hash`, `runtime_basis` and `writer`).
local function keyed(tool: string, target: string, rows: string, links: string, identities: {string}): string?
  if rows == "" then return nil end
  return Hash.hex_sha256(table.concat({ tool, target, rows, links, table.concat(identities, "\0") }, "\0"))
end

function run_stamp.key_of(tool: string, target: string, rows: string, links: string): string?
  return keyed(tool, target, rows, links, { Store.meta("boot_hash") or "", Store.meta("image_hash") or "",
    Store.meta("runtime_basis") or "", Store.meta("writer") or "" })
end

function run_stamp.leave(dir: string, projection: string, tool: string, rows: string, links: string, signature: string)
  local db, _ = Sqlite.open(projection)
  if db == nil then return end
  local row, _ = db:one("SELECT (SELECT value FROM meta WHERE key = 'boot_hash'), " ..
      "(SELECT value FROM meta WHERE key = 'image_hash'), (SELECT value FROM meta WHERE key = 'runtime_basis'), " ..
      "(SELECT value FROM meta WHERE key = 'writer')")
  local _, _ = db:close()
  if row == nil then return end
  local identities: mut {string} = {}
  for at = 1, 4 do
    identities[at] = row:as_text(at) or ""
  end
  local key = keyed(tool, run_stamp.whole, rows, links, identities)
  if key ~= nil then run_stamp.mark(dir, key, run_stamp.whole, signature) end
end

function run_stamp.key(db: Database, own: boolean, tool: string, target: string): string?
  local rows = run_inputs.digest(db)
  if rows == nil then return nil end
  -- What the links name, with the library as the writer gives it.
  local link_index = require("internal.build.link_index")
  local links, _ = link_index.digest(db, if own then nil else link_index.running() end)
  if links == nil then return nil end
  return run_stamp.key_of(tool, target, rows, links)
end

function run_stamp.holds(dir: string, key: string, target: string, projection: string): boolean
  local kept, _ = Fs.read(file_of(dir, target))
  if kept == nil then return false end
  -- What a build left out may be in the tree no more, and its rows go with a write.
  local left, _ = Fs.status(build_paths.under(dir).left)
  if left == nil or left.exists then return false end
  local signature = signature_of(projection)
  if signature == nil or signature == "" then return false end
  return kept == key .. "\n" .. signature .. "\n"
end

function run_stamp.mark(dir: string, key: string, target: string, signature: string)
  if signature == "" then return end
  local made, _ = Fs.mkdirs(dir .. "/runs")
  if not made then return end
  local _, _ = Fs.write(file_of(dir, target), key .. "\n" .. signature .. "\n")
end

return run_stamp
