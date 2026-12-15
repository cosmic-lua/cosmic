--- A module that requires this one declares that it reads any text of the store (sources, stubs, docs, places, links and the rest), so a test importing it is given the full store, not the pure one.
---
--- A test's pure store ([`internal.build.closure_store`]) keeps the text its closure's modules declare they read, found by which of
--- these modules the closure holds: the declaration is an import, so the key follows the importers with no run of them.
--- [`internal.build.tree_checks.readers`]'s `text_readers` holds a module that reads text to one of these. The vocabulary is
--- [`internal.build.code_walk`]'s `markers`.
---
--- @public
local record reads
  reads: string
end

local declared: reads = { reads = "all" }

return declared
