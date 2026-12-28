--- What a file run (`cosmic f.tl` in a tree) keeps of its last good build: a run of a tree in which nothing a
--- build reads has moved runs the projection that build left, and derives, compiles and writes nothing.
---
--- The writer leaves a projection as it is where the file's signature ([`internal.build.writer`]'s `signature_sql`) is the
--- one it would write. That signature is a function of rows of the working database: the
--- plan and inputs that derive and compile make of the staged files, the staged files, the zones, the web assets,
--- the identities in `meta`, and the digest of what the tree's links are resolved from ([`link_index.digest`]).
--- The key here is a digest of what those are made from, taken after the stage and before any derive:
---
--- - every staged file, link file, tool file, zone and web asset;
--- - the `derived` rows and the plan the last build left: a build that was refused, of a tree put back since, leaves
---   others, and the checks of the tree read what each compile of the plan kept
---   ([`internal.build.tree_checks.checked`]);
--- - the links' digest;
--- - the identities of the running binary: what compiles, writes, links against and boots;
--- - the module the run names.
---
--- A run whose key is the one the last good run of its module kept, beside a projection whose signature is the one
--- that run wrote, would write that projection again. A run keeps its key only where its build left nothing out and
--- refused nothing, so a run that warned of a module builds, and warns, again.
---
--- The key is taken again once a build has written its projection, over what that write signed: the digest of the rows
--- the build made, which are the rows the next run's stage finds, and the links' digest. Neither is read again from
--- the working database: the write has ended its transaction, so another run may have staged an edit there, and a key
--- over that edit beside this projection would hold for a tree this build never saw.

local type work_schema = require("internal.build.work_schema")
local type Database = work_schema.Database
local build_paths = require("internal.build.paths")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local run_inputs = require("internal.build.run_inputs")
local Store = require("cosmic.store")

local record run_stamp
  --- The identity a compile of this binary's own is keyed by ([`internal.build.code_identity`]'s `coded`), so a project's rows
  --- made by another compiler are compiled again.
  own_tool: function(): string

  --- [`run_stamp.own_tool`] as the build that wrote this binary left it, not checked against the binary's rows
  --- ([`internal.build.code_identity`]'s `coded_as_written`): that check digests every module, a third of a run that finds its
  --- last good one. Only for the key of such a find: the runs kept are of tools whose stamp was checked, so a binary whose
  --- rows were changed since may find a run of the tool it was made from, and not its own. No compile is keyed by it.
  tool_as_written: function(): string

  --- The key of a run of the module `target` in a tree (cosmic's own where `own`), compiled with `tool`
  --- (the tool string [`importer.compile_for`] is given), over the working database `db` as the stage left it, its
  --- transaction open. Returns nil where `db` or the links cannot say.
  key: function(db: Database, own: boolean, tool: string, target: string): string?

  --- The key the next run of `target`, compiled with `tool`, finds after a write whose rows digested to `rows` and
  --- links to `links` ([`writer.signed`]). Nil where the write ended with no digest of its rows.
  key_of: function(tool: string, target: string, rows: string, links: string): string?

  --- Keeps the build a stale tool rebuilt itself from as the last good one of the whole project, for the tool made of
  --- the projection at `projection`: that tool finds the tree built, as itself would have built it. `tool` is what
  --- compiled it and `signed` what the write signed. The key is of the identities `projection` records, which are those
  --- the new tool carries. The caller has seen that the build refused nothing and that the tree's own writer wrote it. A
  --- key for a tool that another compiler makes is no key of that tool, which so builds.
  leave: function(dir: string, projection: string, tool: string, rows: string, links: string, signature: string)

  --- Whether the run whose key is `key` is the last good one of `target` in the tree directory `dir`, and the
  --- projection at `projection` is the one that run left.
  holds: function(dir: string, key: string, target: string, projection: string): boolean

  --- Keeps `key` as the last good run of `target` in `dir`, beside `signature`, that of the projection its build
  --- wrote ([`writer.signed`]). A failure to keep it costs the next run its shortcut only, so it returns nothing.
  mark: function(dir: string, key: string, target: string, signature: string)
  --- The target a build of the whole project keeps its last good run under: no module's name.
  whole: string
end

--- The file of `dir` that keeps the last good run of `target`.
local function file_of(dir: string, target: string): string
  return dir .. "/runs/" .. Hash.hex_sha256(target)
end

--- The signature the projection at `path` carries, or nil where there is none to read.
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

--- The key of a build of `target` by `tool`, over the digest and the links of its rows and the `identities` of the tool
--- that finds it: the values of its `boot_hash`, `image_hash`, `runtime_basis` and `writer`.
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
