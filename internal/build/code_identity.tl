--- The identity of the code that compiles ([`internal.build.code_walk`]'s `compile_roots`: the checker, its readers, the
--- plans, the derivation and the template compiler), which every compile is keyed by: an edit to any of it compiles the
--- tree again. A module of its own, apart from the checker, so that a run whose every module a cache holds names the
--- compile without loading the checker's hundred modules.

local CodeHash = require("internal.build.code_hash")
local CodeWalk = require("internal.build.code_walk")
local Env = require("cosmic.env")
local Sqlite = require("cosmic.sqlite")
local Stamp = require("internal.build.stamp")
local Store = require("cosmic.store")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): the sources of the walk.
local _ = require("internal.build.reads.pipeline")

local record code_identity
  --- The identity over the modules `read` covers, on the runtime basis `basis` ([`internal.build.identity`]'s `runtime_basis`), as
  --- [`code_identity.coded`] takes it: what [`internal.build.stamps`] keeps as `stamp_coded`. Each module of the walk is in it by its name and
  --- its code text ([`internal.build.code_text`]), so that an edit to a comment or to layout moves no compile's key. The basis holds what
  --- no module does: the pins and patches Lua is built from, and the declarations the checker types a program with
  --- (lang/prelude.d.tl, lang/stdlib.d.tl), which decide what every compile accepts. Nil and why where the walk
  --- fails or `read` refuses a module.
  code_of: function(read: CodeHash.Reader, basis: string): string?, string

  --- The identity of the code the running binary carries, by its sources: the tool string its compiles are keyed by
  --- ([`internal.build.importer`]'s `compile`) and a projection records as what compiled it (`compiled_by`). A parse is keyed by the
  --- part of it a parse runs, and no more ([`internal.build.importer`]'s `analyzer_identity`). `basis` stands in for the basis the
  --- binary records: a rebuild of cosmic's own tree checks it by the tree's declarations of the language, and the tool
  --- that wrote this one may have taken the basis by an older definition.
  coded: function(basis?: string): string

  --- [`code_identity.coded`] from the stamp as the build that wrote the binary's database left it, its bond to the rows
  --- not checked ([`Stamp.written`]): what tells a settled tool from one to write again
  --- ([`internal.build.fresh_tool`]'s `unsettled`), and what finds the last good run of a file
  --- ([`internal.build.run_stamp`]), at a tenth of the cost. No compile is keyed by it.
  coded_as_written: function(): string

  --- [`code_identity.coded`] over the code the working database `db` stages on the runtime basis `basis`, in place of
  --- the code the running binary carries: the identity of a boot, which runs the tree's own code under a bootstrap
  --- release that carries another. nil and why where the tree holds none.
  coded_of: function(db: Sqlite.Handle, basis: string): string?, string
end

--- The identity of the code the running binary carries, which nothing in this process changes: read once, rather than
--- hashing the sources of the checker's closure again for each compile of a process that compiles many trees.
local record Remembered
  mut code: string?
end

local carried_identity: Remembered = { code = nil }

function code_identity.code_of(read: CodeHash.Reader, basis: string): string?, string
  local names, trouble = CodeWalk.reach(CodeWalk.pipeline, read.requires)
  if names == nil then return nil, tostring(trouble) end
  return CodeHash.identity({ names = names, head = basis, hash = CodeHash.of(read.source) })
end

function code_identity.coded(basis?: string): string
  local own_basis = Store.meta("runtime_basis") or ""
  if basis ~= nil and basis ~= own_basis then
    local named, why = code_identity.code_of(CodeHash.carried(Store.source, Store.withheld), basis)
    if named == nil then error(why, 0) end
    return named
  end
  local code = carried_identity.code
  if code == nil then
    code = Stamp.read("stamp_coded")
    if code == nil then
      local worked, trouble = code_identity.code_of(CodeHash.carried(Store.source, Store.withheld), own_basis)
      if worked == nil then error(trouble, 0) end
      code = worked
    end
    carried_identity.code = code
  end
  return code
end

function code_identity.coded_as_written(): string
  local code = if carried_identity.code == nil and Env.read("COSMIC_STAMPS") ~= "0" then Stamp.written("stamp_coded")
    else nil end
  return code or code_identity.coded()
end

function code_identity.coded_of(db: Sqlite.Handle, basis: string): string?, string
  local staged = CodeHash.staged(db)
  local pipeline, trouble = staged.source("internal.build.pipeline")
  if pipeline == nil then
    return nil, if trouble ~= "" then trouble else "the tree holds no internal/build/pipeline.tl, so it names no code that compiles" end
  end
  return code_identity.code_of(staged, basis)
end

return code_identity
