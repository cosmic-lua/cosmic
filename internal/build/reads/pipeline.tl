--- A module that requires this one declares that it reads the sources of the modules the checker's identity hashes ([`internal.build.code_walk`]'s walk from [`internal.build.pipeline`]).
---
--- A test's pure store ([`internal.build.closure_store`]) keeps the text its closure's modules declare they read, found by which of
--- these modules the closure holds: the declaration is an import, so the key follows the importers with no run of them.
--- A query of text no module of the closure declares fails in the pure store. The vocabulary is
--- [`internal.build.code_walk`]'s `markers`.
---
--- @public
local record reads
  reads: string
end

local declared: reads = { reads = "pipeline" }

return declared
