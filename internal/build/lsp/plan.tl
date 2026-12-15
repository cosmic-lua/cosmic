--- The shapes of what a build refuses of a module that one parse of it tells, before it checks it, as `cosmic lsp`
--- ([`internal.build.lsp.check`]) finds it of a document ([`internal.build.lsp.syntax_read`]): a `global`, an analysis it refuses, a
--- [`Test.policy`] outside a test, a test that returns a value, an example that returns none; the plan ([`internal.build.module`])
--- a build compiles it by, from the import path and kind the working database lists it as. A refusal worded as a build words
--- one is read back into where it is ([`plan.refusal_of`]).

local analysis_schema = require("internal.build.analysis_schema")
local type Ast = require("lang.ast")
local type Derivation = require("internal.build.syntax_derivation")
local type build_module = require("internal.build.module")

local record plan
  --- What a build refuses beyond the checker's errors: where, in the
  --- checker's lines and columns, and why.
  record Refusal
    line: integer
    column: integer
    message: string
    --- The code the checker words after the message, `unused_variable` in
    --- "unused variable b (unused_variable): name it ...", where it does.
    code?: string
    --- The byte the place at fault starts at in the checked text, from 1, where the checker said so
    --- ([`internal.build.lsp.syntax_read`]): a refusal read from words alone has none, and is placed at its column.
    offset?: integer
    --- How many bytes from `offset` the place at fault spans, where the checker said so.
    length?: integer
    --- The second place the finding involves, its first byte in the checked text: where a name was first given, where a
    --- field is declared.
    other?: integer
    --- How many bytes the second place spans.
    other_length?: integer
    --- What the checker files it as: an error, a warning (an unused name) or a hint. A build refuses each; nil is an error.
    severity?: Severity
  end

  --- How a finding is shown in an editor.
  enum Severity
    "error"
    "warning"
    "hint"
  end

  --- What [`internal.build.lsp.syntax_read`]'s `plan_of` makes of a document: the plan a build makes of it,
  --- nil for a text that does not parse, whose errors the checker reports;
  --- what a build refuses that the parse tells; and whether a build stops
  --- there, checking nothing.
  record Planned
    plan: build_module.Plan?
    refusals: {Refusal}
    halted: boolean
    --- Whether the text parses.
    parsed: boolean
    --- What it requires and where, in order: none for a text that does not parse.
    requires: {Site}
    --- The syntax tree of the text, where it parses, and what the analysis read of it where it took it
    --- ([`Derivation.Known`]): the rows of the same text are derived of them ([`internal.build.lsp.source`]'s `requires_of`).
    chunk: Ast.Chunk?
    known: Derivation.Known?
  end

  --- A `require` of a document: the module it names, and where.
  record Site
    name: string
    line: integer
    column: integer
  end

  --- What the new checker's compile of a text refused it for.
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

--- The import path and kind a build gives the file `name` below the root
--- that the working database does not list yet. The kind is
--- [`internal.build.analysis_schema`]'s `kind_of` of the path and the `text` of the
--- file (a declaration's kind is read from its text), as the `inputs` view
--- says it; a template (internal/build/derivation.tl) is a module, and its path is
--- the file's with the extension dropped.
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

--- The number `digits` spell.
local function number_of(digits: string): integer
  local value = math.tointeger(tonumber(digits))
  if value == nil then return 1 end
  return value
end

--- The refusal `said`, as a build words one (`file:line:column: why`,
--- `file:line: why` or `file: why`), at the place it names: the first
--- line, or its first column, where it names none.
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
