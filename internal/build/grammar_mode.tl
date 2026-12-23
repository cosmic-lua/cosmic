--- What a compile with run-time checks writes beside the program ([`internal.build.importer`]'s `checked_tool`).
---
--- A module of its own, because [`internal.build.test_key`] reads it and a harness module reaches no more of the tree than it must.
local record GrammarMode
  --- What a checked compile writes, which every key of a checked run holds: the compile keys
  --- ([`importer.checked_tool`]) and the verdict keys ([`internal.build.declared_key`]'s `checks`). A check
  --- added to the compile (returns, fields) changes it, and so moves both at once.
  mut checks_format: string
end

GrammarMode.checks_format = "fact-wraps\0parameter-checks\0return-checks\0field-checks\0class-names\0counted"

return GrammarMode
