--- Shared rule for public signature checks ([`internal.build.tree_checks.durations`],
--- [`internal.build.tree_checks.flags`]). Kept separate from [`internal.build.tree_checks.common`] because that
--- module's dependencies are part of the key for the reads that `cosmic fix` keeps.

local _ = require("internal.build.reads.all")
local symbols = require("internal.cosmic.symbols")
local type build_schema = require("internal.build.schema")

local record tree_signatures
end

--- Checks public symbols in `db` (excluding the agent's modules) whose signature matches SQL `LIKE` `like`. `names`
--- returns the offending names in a signature. Returns `<file>:<line>: <module> <symbol>` with the message `says`
--- returns for each offending name of a symbol not in `held` (`<module> <symbol>`), plus each entry in `held` that
--- does not break the rule, formatted with `stale`.
function tree_signatures.told(db: build_schema.Build, like: string, held: {string}, names: function(string): {string},
                              says: function(string): string, stale: string): {string}
  local rows, trouble = db:rows(
    "SELECT d.module, d.symbol, d.signature, d.file, d.line FROM docs d WHERE " .. symbols.shown_docs("d", true) ..
      " AND d.signature LIKE ?1 AND d.module <> 'cosmic.agent' AND d.module NOT GLOB 'cosmic.agent.*'" ..
      " ORDER BY d.file, d.line, d.id", { { text = like } })
  if rows == nil then
    return { "reading the docs: " .. tostring(trouble) }
  end
  local seen: mut {string: boolean} = {}
  for _, symbol in ipairs(held) do
    seen[symbol] = false
  end
  local out: mut {string} = {}
  for _, row in ipairs(rows) do
    local symbol = row:text(1) .. " " .. row:text(2)
    for _, name in ipairs(names(row:text(3))) do
      if seen[symbol] ~= nil then
        seen[symbol] = true
      else
        out[#out + 1] = row:text(4) .. ":" .. tostring(row:integer(5)) .. ": " .. symbol .. says(name)
      end
    end
  end
  for _, symbol in ipairs(held) do
    if seen[symbol] ~= true then out[#out + 1] = symbol .. stale end
  end
  return out
end

return tree_signatures
