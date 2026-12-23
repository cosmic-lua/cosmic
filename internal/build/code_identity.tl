--- The identity of the code that reads and checks a source ([`internal.build.pipeline`] and every module of the tree it reaches),
--- which every compile is keyed by: an edit to the checker or to a reader compiles the tree again. A module of its own,
--- apart from the checker, so that a run whose every module a cache holds names the compile without loading the
--- checker's hundred modules.

local CodeHash = require("internal.build.code_hash")
local CodeWalk = require("internal.build.code_walk")
local Env = require("cosmic.env")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Stamp = require("internal.build.stamp")
local Store = require("cosmic.store")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): the sources of the checker's walk.
local _ = require("internal.build.reads.pipeline")

local record code_identity
  --- The identity of the code over the modules `read` covers, as [`code_identity.coded`] hashes it: what
  --- [`internal.build.stamps`] keeps as `stamp_coded`. Nil and why where the walk fails or `read` refuses a module.
  code_of: function(read: CodeHash.Reader): string?, string

  --- The tool string a compile is keyed by, given the one the harness chose ([`internal.build.grammar_mode`]'s `tool`): that and the
  --- identity of the code that reads and checks a source, which is the source, as the running binary carries it,
  --- of every module of the tree (`lang.*`, `internal.build.*`) that [`internal.build.pipeline`] reaches, this module among them. A compile made with it is
  --- keyed by it, so that an edit to the checker or to a reader compiles the tree again; the compiler's identity
  --- ([`internal.build.identity`]) holds none of it, so a default run is not read again for it. A parse is keyed by the part of it
  --- a parse runs, and no more ([`internal.build.parse_derive`], [`internal.build.importer`]'s `analyzer_identity`).
  coded: function(tool: string): string

  --- [`code_identity.coded`] from the stamp as the build that wrote the binary's database left it, its bond to the rows
  --- not checked ([`Stamp.written`]): what tells a settled tool from one to write again
  --- ([`internal.build.fresh_tool`]'s `unsettled`), at a tenth of the cost. No compile is keyed by it.
  coded_as_written: function(tool: string): string

  --- [`code_identity.coded`] over the code the working database `db` stages, parsed, in place of the code the running
  --- binary carries: the identity of a boot, which runs the tree's own code under a bootstrap release that carries
  --- another. nil and why where the tree is not parsed.
  coded_of: function(tool: string, db: Sqlite.Handle): string?, string
end

--- The identity of the code that reads and checks ([`code_identity.coded`]), over the modules `reader` covers: each module
--- of [`internal.build.code_walk`]'s walk from this one by its name and its code text ([`internal.build.code_text`]), so that an edit to a
--- comment or to layout moves no compile's key. What the walk leaves out of this module's own
--- requires, and why, is [`CodeWalk.type_only`]. Nil and why where the walk fails or `reader` refuses a module.
local function identity(reader: CodeHash.Reader): string?, string
  local names, trouble = CodeWalk.reach(CodeWalk.pipeline, reader.requires)
  if names == nil then return nil, tostring(trouble) end
  return CodeHash.identity({ names = names, hash = CodeHash.of(reader.source) })
end

--- The identity of the code the running binary carries, which nothing in this process changes: read once, rather than
--- hashing the sources of the checker's closure again for each compile of a process that compiles many trees.
local record Remembered
  mut code: string?
end

local carried_identity: Remembered = { code = nil }

function code_identity.code_of(read: CodeHash.Reader): string?, string
  return identity(read)
end

function code_identity.coded(tool: string): string
  local code = carried_identity.code
  if code == nil then
    code = Stamp.read("stamp_coded")
    if code == nil then
      local worked, trouble = identity(CodeHash.carried(Store.source, Store.withheld))
      if worked == nil then error(trouble, 0) end
      code = worked
    end
    carried_identity.code = code
  end
  return Hash.hex_sha256(tool .. "\0" .. code)
end

function code_identity.coded_as_written(tool: string): string
  local code = if carried_identity.code == nil and Env.read("COSMIC_STAMPS") ~= "0" then Stamp.written("stamp_coded")
    else nil end
  if code == nil then return code_identity.coded(tool) end
  return Hash.hex_sha256(tool .. "\0" .. code)
end

function code_identity.coded_of(tool: string, db: Sqlite.Handle): string?, string
  -- The requires of a source are rows the parse of it made, so a tree not parsed yet has none: the identity would be the
  -- pipeline's own source alone, and an edit to the checker would read as none.
  local rows, trouble = db:rows(
    "SELECT count(*) FROM inputs i JOIN requires r ON r.source_hash = i.source_hash WHERE i.path = 'internal.build.pipeline'")
  if rows == nil then
    return nil, tostring(trouble)
  end
  local count = rows[1]
  if count == nil or count:integer(1) == 0 then
    return nil, "internal/build/pipeline.tl is not parsed yet, so the code that reads the tree cannot be named"
  end
  local code, code_trouble = identity(CodeHash.staged(db))
  if code == nil then return nil, code_trouble end
  return Hash.hex_sha256(tool .. "\0" .. code), ""
end

return code_identity
