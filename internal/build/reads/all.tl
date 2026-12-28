--- A module that requires this module declares that it reads any text in the store (sources, stubs, docs, places,
--- links and the rest), so a test importing it receives the full store instead of the pure store.
---
--- A test's pure store ([`internal.build.closure_store`]) keeps the text that modules in the test's closure declare
--- they read, based on which of these modules the closure imports. Because the declaration is an import, the key
--- follows importers without running them. Querying text that no module in the closure declares fails in the pure
--- store. The vocabulary is [`internal.build.code_walk`]'s `markers`.
---
--- @public
local record reads
  reads: string
end

local declared: reads = { reads = "all" }

return declared
