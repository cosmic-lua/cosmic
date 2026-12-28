--- Checks a Teal snippet for a test whose subject is a module's types rather than the checker itself. The checker
--- reads each snippet as a standalone file ([`Alone.checked`]), regardless of the grammar the run asks for, so the
--- verdict and its messages are the same in both. One checker lives for the life of the module ([`Alone.keeping`]),
--- so standard-library declarations are lowered once for all snippets in the test.
---
--- A test module that uses this fixture declares `profiles = { "cosmic" }` and the grant
--- `{ path = "o/bin", letters = "rx" }` to make the tool's standard-library declarations available in its store. It
--- also requires each `cosmic.*` module the snippets name with `local type _ = require(...)` so the store holds them.
local Alone = require("lang.alone")

local record SnippetFixture
  --- Returns true and "" if `text` passes the checker as a standalone module, or false and the error lines if it
  --- fails.
  compiles: function(text: string): boolean, string

end

local record Held
  mut kept: Alone.Kept?
end

local held: Held = { kept = nil }

--- Returns the standalone-file checker, creating it once for the module.
local function kept(): Alone.Kept
  local made = held.kept
  if made == nil then
    made = Alone.keeping("snippet.tl", (assert(Alone.options())))
    held.kept = made
  end
  return made
end

local function lua(text: string): string?, string
  local made = kept():check(text)
  if made.code == nil then
    return nil, table.concat(made.lines, "\n")
  end
  return made.code, ""
end

function SnippetFixture.compiles(text: string): boolean, string
  local code, trouble = lua(text)
  if code == nil then
    return false, trouble
  end
  return true, ""
end

return SnippetFixture
