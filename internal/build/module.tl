--- A staged module and the plan fields compilation fills in. Kept apart
--- from the compiler so position checks and test-input readers depend on
--- the shape without depending on code generation or contract checking.

local type Positions = require("lang.positions")
local type PolicyRules = require("internal.build.policy_rules")
local type SyntaxStub = require("internal.build.syntax_stub")

local record module
  record Plan is Positions.Module
    path: string
    file: string
    kind: string
    source: string
    source_hash: string
    mut requires: {string}
    --- The bare names the runner calls: a `kind = "test"` module's own `local function test_*` names, or a
    --- `kind = "example"` module's `Example.<name>` names. Empty for any other kind. The two never mix in one module,
    --- because a file is only ever one kind.
    tests: {string}
    --- A test or example module's `policy` declaration ([`cosmic.test`]), or nil if it has no declaration (see
    --- [`internal.build.test_inputs`]).
    inputs: PolicyRules.Declared?
    has_top_level_return?: boolean
    --- True only for a module [`internal.build.doctest`] produced from a
    --- guide (`doc/guides/*.md`, `doc/guides/internal/*.md`) rather than read off disk as `.tl`
    --- source.
    generated?: boolean
    mut key?: string
    --- `key` without the compiler: the digest of the kinds and sources of the module's import graph alone. A
    --- sandboxed test's key holds this in place of `key` ([`internal.build.declared_key`]), because that key holds
    --- what the compiler made of the graph by the bytes the compiler produced.
    mut graph_key?: string
    --- The compiled Lua of a module that [`internal.build.importer.compile`] compiled in this run or copied from
    --- another checkout's compile. Nil for a compile that was already in the cache, whose Lua is not read back.
    mut lua?: string
    --- The source's stub ([`internal.build.syntax_stub`]), which cosmic's own build holds to the source's type, and
    --- whether it is declaration-only. Nil for a source with no top-level `return`, which has no stub.
    mut stub?: SyntaxStub.Made
  end
end

return module
