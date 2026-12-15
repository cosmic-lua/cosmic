--- Writes core/regex_unicode.c from the Unicode files vendor/ holds, as
--- [`internal.build.unicode_tables`] makes it: run after a version bump of
--- vendor/ucd-case-folding, vendor/ucd-categories or vendor/ucd-scripts.
---
---     bin/cosmic internal/build/write_unicode_tables.tl
---
--- Run it from the tree's root: the paths are the root's.

local Fs = require("cosmic.fs")
local UnicodeTables = require("internal.build.unicode_tables")

return function(_argv: {string}): integer
  local sources: UnicodeTables.Sources = {
    case_folding = Fs.read(UnicodeTables.CASE_FOLDING)!,
    categories = Fs.read(UnicodeTables.CATEGORIES)!,
    scripts = Fs.read(UnicodeTables.SCRIPTS)!,
  }
  assert(Fs.write(UnicodeTables.OUTPUT, UnicodeTables.render(sources)))
  print("wrote " .. UnicodeTables.OUTPUT)
  return 0
end
