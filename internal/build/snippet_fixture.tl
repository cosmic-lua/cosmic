--- A snippet of Teal for a test whose subject is a module's types, not the checker: the checker reads it as a file
--- alone ([`Alone.checked`]), whichever grammar the run asks for, so the verdict and its words are one in both.
--- One checker lives as long as the module ([`Alone.keeping`]), so what a snippet lowers of the standard library
--- is lowered once for the test's snippets, not once for each.
---
--- The module that uses it declares `profiles = { "cosmic" }` and the grant `{ path = "o/bin", letters = "rx" }`, which put
--- the declarations of the standard library the tool carries in its store, and requires the `cosmic.*` modules the snippets
--- name with `local type _ = require(...)`, so that the store holds them.
local Alone = require("lang.alone")

local record SnippetFixture
  --- Whether `text`, a module of its own, passes the checker: true and "", or false and the lines that
  --- refuse it.
  compiles: function(text: string): boolean, string

end

local record Held
  mut kept: Alone.Kept?
end

local held: Held = { kept = nil }

--- The checker of a file alone, made once for the module.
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
