--- Shared helper for [`internal.build.code_identity`] tests. Checks that the stamps for the code walks a worker reads
--- are carried to the worker and match what its carried code computes.

local Stamp = require("internal.build.stamp")
local Store = require("cosmic.store")
local CodeHash = require("internal.build.code_hash")
local code_identity = require("internal.build.code_identity")
local importer = require("internal.build.importer")
-- Required for the closure: computing an identity lexes each module, which a stamped run never does.
local _ = require("internal.build.code_text")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): the sources of the checker's walk and the
-- analyzer's.
local _ = require("internal.build.reads.pipeline")
local _ = require("internal.build.reads.analyzer")

local record code_identity_fixture
  --- Raises unless the running binary carries `stamp_coded` and `stamp_analyzer`, and each matches what the carried
  --- code computes ([`code_identity.code_of`], [`importer.analyzer_identity`]).
  stamps_hold: function()
end

function code_identity_fixture.stamps_hold()
  local carried = CodeHash.carried(Store.source, Store.withheld)
  local coded = Stamp.read("stamp_coded")
  assert(coded ~= nil, "the running binary carries no stamp of the code that compiles")
  local worked = assert(code_identity.code_of(carried, Store.meta("runtime_basis") or ""))
  assert(worked == coded, "the stamp " .. coded .. " does not match what the carried code computes: " .. worked)
  -- With a basis other than the binary's, the same code is computed fresh rather than read from the stamp.
  local rebased = code_identity.coded("another basis")
  assert(rebased == assert(code_identity.code_of(carried, "another basis")) and rebased ~= coded, rebased)
  assert(code_identity.coded(Store.meta("runtime_basis")) == coded, "the binary's own basis named another identity")
  local analyzer = Stamp.read("stamp_analyzer")
  assert(analyzer ~= nil, "the running binary carries no stamp of the analyzer")
  local named = importer.analyzer_identity({ basis = Store.meta("runtime_basis") or "", read = carried })
  assert(named == analyzer, "the stamp " .. analyzer .. " does not match what the carried analyzer computes: " .. named)
end

return code_identity_fixture
