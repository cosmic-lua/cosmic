--- Computes the identity of the code that compiles ([`internal.build.code_walk`]'s `compile_roots`: the checker, its
--- readers, the plans, the derivation and the template compiler). Every compile is keyed by this identity, so editing
--- any of that code recompiles the tree. This lives in its own module, separate from the checker, so a run where
--- every module is cached can compute the compile identity without loading the checker's hundred modules.

local CodeHash = require("internal.build.code_hash")
local CodeWalk = require("internal.build.code_walk")
local Env = require("cosmic.env")
local Sqlite = require("cosmic.sqlite")
local Stamp = require("internal.build.stamp")
local Store = require("cosmic.store")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): the sources of the walk.
local _ = require("internal.build.reads.pipeline")

local record code_identity
  --- Returns the identity over the modules `read` covers on the runtime basis `basis` ([`internal.build.identity`]'s
  --- `runtime_basis`), as [`code_identity.coded`] takes it and [`internal.build.stamps`] stores it as `stamp_coded`.
  --- Each module in the walk is included by its name and code text ([`internal.build.code_text`]), so editing a
  --- comment or layout does not change any compile key. The basis covers what no module holds: the pins and patches
  --- Lua is built from, and the declarations the checker types a program with (lang/prelude.d.tl, lang/stdlib.d.tl),
  --- which decide what every compile accepts. Returns nil and an error message if the walk fails or `read` refuses a
  --- module.
  code_of: function(read: CodeHash.Reader, basis: string): string?, string

  --- Returns the identity of the code the running binary carries, computed from its sources. Compiles are keyed by
  --- this tool string ([`internal.build.importer`]'s `compile`), and a projection records it as `compiled_by`. A
  --- parse is keyed only by the part of the code that a parse runs ([`internal.build.importer`]'s
  --- `analyzer_identity`). If given, `basis` overrides the basis recorded in the binary: rebuilding cosmic's own tree
  --- checks it against the tree's language declarations, whereas the tool that wrote the binary may have used an
  --- older basis definition.
  coded: function(basis?: string): string

  --- Returns [`code_identity.coded`] from the stamp left by the build that wrote the binary's database, without
  --- checking its bond to the rows ([`Stamp.written`]). This distinguishes a settled tool from one to write again
  --- ([`internal.build.fresh_tool`]'s `unsettled`) and finds the last good run of a file
  --- ([`internal.build.run_stamp`]) at a tenth of the cost. No compile is keyed by it.
  coded_as_written: function(): string

  --- Returns [`code_identity.coded`] over the code staged in the working database `db` on the runtime basis `basis`,
  --- instead of the code the running binary carries. This is the identity of a boot, which runs the tree's own code
  --- under a bootstrap release that carries different code. Returns nil and an error message if the tree holds no
  --- code.
  coded_of: function(db: Sqlite.Handle, basis: string): string?, string
end

--- Cached identity of the code the running binary carries, which never changes during this process. Reading it once
--- avoids re-hashing the sources of the checker's closure for each compile in a process that compiles many trees.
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
