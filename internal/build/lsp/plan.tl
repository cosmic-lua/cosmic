--- Data types for the compilation plan ([`internal.build.module`]) and pre-check build refusals that `cosmic lsp`
--- ([`internal.build.lsp.check`]) derives from a single parse of a document ([`internal.build.lsp.syntax_read`]).
--- These refusals cover a `global`, a refused analysis, a [`Test.policy`] outside a test, a test that returns a
--- value, and an example that returns no value. The plan uses the import path and kind listed in the working
--- database. [`plan.refusal_of`] parses a formatted build refusal back into its location.

local analysis_schema = require("lang.analysis_schema")
local type Ast = require("lang.ast")
local type Derivation = require("internal.build.syntax_derivation")
local type build_module = require("internal.build.module")

local record plan
  --- A build refusal beyond the checker's errors: its location in checker lines and columns, and its reason.
  record Refusal
    line: integer
    column: integer
    message: string
    --- The diagnostic code the checker includes after the message, if any (such as `unused_variable` in "unused
    --- variable b (unused_variable): name it ...").
    code?: string
    --- The 1-based starting byte offset of the fault in the checked text, if the checker reported one
    --- ([`internal.build.lsp.syntax_read`]). A refusal parsed from text alone has no offset and is placed at its
    --- column.
    offset?: integer
    --- The byte length of the fault starting at `offset`, if the checker reported it.
    length?: integer
    --- The starting byte offset of the second location the finding involves in the checked text, such as where a name
    --- was first given or where a field is declared.
    other?: integer
    --- The byte length of the second location.
    other_length?: integer
  end

  --- The result of `plan_of` in [`internal.build.lsp.syntax_read`]: the build plan for a document (nil if the text
  --- does not parse, in which case the checker reports the errors), the build refusals found from parsing, and
  --- whether the build stops there without checking.
  record Planned
    plan: build_module.Plan?
    refusals: {Refusal}
    halted: boolean
    --- Whether the text parses.
    parsed: boolean
    --- The modules required by the document and their locations, in order; empty if the text does not parse.
    requires: {Site}
    --- The syntax tree of the text if it parses, and the analysis result if analysis accepted it
    --- ([`Derivation.Known`]). Rows for the same text are derived from these ([`internal.build.lsp.source`]'s
    --- `requires_of`).
    chunk: Ast.Chunk?
    known: Derivation.Known?
  end

  --- A `require` of a document: the module it names, and where.
  record Site
    name: string
    line: integer
    column: integer
  end

  --- The refusals reported when the checker compiles a text.
  record Compiled
    refusals: {Refusal}
  end

  --- A module's import path and its kind, as the `inputs` view names them.
  record Named
    path: string
    kind: string
  end
end

local type Refusal = plan.Refusal
local type Named = plan.Named

--- Returns the import path and kind a build assigns to `name` below the root when the working database does not list
--- it yet. The kind comes from `kind_of` in [`lang.analysis_schema`] using `name` and `text` (a declaration's kind is
--- read from its text), matching the `inputs` view. A template (internal/build/derivation.tl) is a module, and its
--- path is the file path with the extension dropped.
function plan.named(name: string, text?: string): Named
  if name:match("%.tmpl$") ~= nil then
    local template = name:gsub("%.tmpl$", ""):gsub("/init$", "")
    return { path = (template:gsub("/", ".")), kind = "module" }
  end
  local stem = name:gsub("%.d%.tl$", "")
  if stem == name then stem = name:gsub("/init%.tl$", "") end
  if stem == name then stem = name:gsub("%.tl$", "") end
  return { path = (stem:gsub("/", ".")), kind = analysis_schema.kind_of(name, text) }
end

--- Returns the integer parsed from `digits`.
local function number_of(digits: string): integer
  local value = math.tointeger(tonumber(digits))
  if value == nil then return 1 end
  return value
end

--- Parses a build refusal `said` (`file:line:column: why`, `file:line: why` or `file: why`). Uses the first line or
--- first column if `said` omits them.
function plan.refusal_of(said: string): Refusal
  local y, x, why = said:match("^[^:\n]*:(%d+):(%d+): (.*)$")
  if y ~= nil and x ~= nil and why ~= nil then
    return { line = number_of(y), column = number_of(x), message = why, code = why:match(" %((%l[%l%d_]*)%): ") }
  end
  local line, rest = said:match("^[^:\n]*:(%d+): (.*)$")
  if line ~= nil and rest ~= nil then
    return { line = number_of(line), column = 1, message = rest, code = rest:match(" %((%l[%l%d_]*)%): ") }
  end
  local plain = said:match("^[^:\n]*: (.*)$") or said
  return { line = 1, column = 1, message = plain, code = plain:match(" %((%l[%l%d_]*)%): ") }
end

return plan
