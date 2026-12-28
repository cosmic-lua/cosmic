--- The names of the standard library's modules, which the binary carries: its public namespace `cosmic.*` and its
--- internals `internal.cosmic.*`. A project defines neither: the tool reads both from the binary, never from a
--- project's tree.

local record LibraryNames
end

--- Whether `name` is a module of the standard library: under `cosmic.*` or `internal.cosmic.*` (the bare
--- `cosmic` is not asked here).
function LibraryNames.has(name: string): boolean
  return name:sub(1, 7) == "cosmic." or name:sub(1, 16) == "internal.cosmic."
end

--- The SQL condition that the module name in `column` is one [`LibraryNames.has`] holds.
function LibraryNames.where(column: string): string
  return "(" .. column .. " GLOB 'cosmic.*' OR " .. column .. " GLOB 'internal.cosmic.*')"
end

--- The SQL condition that the module name in `column` is one that the standard library runs on: one that
--- [`LibraryNames.has`] holds, or of the checker (`lang.*`), which [`cosmic.load`] requires.
function LibraryNames.carried(column: string): string
  return "(" .. LibraryNames.where(column) .. " OR " .. column .. " GLOB 'lang.*')"
end

return LibraryNames
