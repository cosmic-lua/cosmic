--- Formats a Teal file and verifies [`internal.build.fix.layout`] before writing to disk. Each source produces either
--- a verified layout or a refusal:
---
--- 1. Parse the source, and refuse it with the parser's error if it fails (a file with an error has no syntax tree to
---    preserve).
--- 2. Lay out the source.
--- 3. Read the layout back and compare it with the source ([`internal.build.fix.equiv`]): they must have the same
---    tokens (except trailing table commas), comments, doc comments and syntax tree.
--- 4. Lay out the result again with [`internal.build.fix.layout`]; it must be unchanged so a second run of the
---    formatter changes nothing.
---
--- A layout that fails step 3 or 4 is a fault in the layout, not the file. The file is refused and the refusal names
--- what differs.
---
--- If [`internal.build.fix.layout`] returns the source unchanged, steps 3 and 4 are skipped: re-reading the source
--- yields the source, and because [`Layout.of`] depends only on its arguments, laying it out again produces the same
--- result.
---
--- A file name ending in `.d.tl` is parsed as a declaration file (`decl`); its bodies are laid out like any other
--- file.
---
--- [`internal.build.fix.layout`] and [`internal.build.fix.breaks`] define line breaks, line width and what the layout
--- adds or leaves alone.
local Ast = require("lang.ast")
local Equiv = require("internal.build.fix.equiv")
local Layout = require("internal.build.fix.layout")

local record Format
  --- Why a source is refused: `syntax` for a lexical or syntax error in the file, `equivalence` for a layout that
  --- does not match the file, and `unstable` for a layout that is not a fixed point.
  enum Kind
    "syntax"
    "equivalence"
    "unstable"
  end

  --- The result of formatting a source: the layout in `text`, or nil `text` with the refusal's `kind` and `why`.
  record Result
    text?: string
    kind?: Kind
    --- "" when `text` is present; otherwise `name:line:column: message` for a syntax error, or `name: ...` for other
    --- refusals.
    why: string
  end

  --- A layout function with the signature of [`internal.build.fix.layout`]'s `of`.
  type Layouter = function(source: string, name: string, dialect?: Ast.Dialect): string?, string

  --- Formats `source` (the contents of `name`) and returns the layout or a refusal. A `name` ending in `.d.tl` is
  --- read as a declaration file. `layout` produces the layout to check and defaults to [`internal.build.fix.layout`];
  --- tests pass a faulty layouter to verify refusal. The second pass for the fixed-point check always uses
  --- [`internal.build.fix.layout`].
  format: function(source: string, name: string, layout?: Layouter): Result

  --- Returns the dialect for `name`: `decl` for a declaration file, `tl` for any other.
  dialect_of: function(name: string): Ast.Dialect
end

function Format.dialect_of(name: string): Ast.Dialect
  return if name:sub(-5) == ".d.tl" then "decl" else "tl" end
end

function Format.format(source: string, name: string, layout?: Format.Layouter): Format.Result
  local dialect = Format.dialect_of(name)
  local laid, why = (layout or Layout.of)(source, name, dialect)
  if laid == nil then
    return { kind = "syntax", why = why }
  end
  if layout == nil and laid == source then
    return { text = laid, why = "" }
  end
  local difference = Equiv.difference(Equiv.read(source, name, dialect), Equiv.read(laid, name, dialect))
  if difference ~= nil then
    return { kind = "equivalence", why = name .. ": the layout is not the same as the file: " .. difference }
  end
  local again, _ = Layout.of(laid, name, dialect)
  if again ~= laid then
    return { kind = "unstable", why = name .. ": the layout is not a fixed point: laying it out again changes it" }
  end
  return { text = laid, why = "" }
end

return Format
