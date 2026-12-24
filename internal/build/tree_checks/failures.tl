--- The check of the tree that a function of the standard library answers a failure as a `Failure` ([`cosmic.failure`]),
--- which says its kind, errno and path, and not as words alone.

local _ = require("internal.build.reads.all")
local symbols = require("internal.cosmic.symbols")
local tree_common = require("internal.build.tree_checks.common")
local type build_schema = require("internal.build.schema")
local type Build = build_schema.Build

local record tree_failures
end

--- What the function of `signature` (a function's, a function type's, or a field's of one) returns, as the signature
--- spells it; "" where it returns nothing or is no function.
local function returned(signature: string): string
  local split = tree_common.signature_split(signature)
  if split == nil then return "" end
  return split.returns:match("^:%s*(.*)$") or ""
end

--- Whether the function of `signature` answers a failure as words: a pair whose second is a `string` (or a `string?`)
--- beside a first that is nil, may be, or is a boolean or `false`.
function tree_failures.words(signature: string): boolean
  for _, answer in ipairs(tree_common.parts(returned(signature), "|")) do
    local values = tree_common.parts(answer:match("^%((.*)%)$") or answer, ",")
    local first, second = values[1], values[2]
    if #values == 2 and first ~= nil and (second == "string" or second == "string?") and
        (first == "nil" or first == "boolean" or first == "false" or first:sub(-1) == "?") then
      return true
    end
  end
  return false
end

--- Each public function of `db` that answers a failure as words ([`tree_failures.words`]), as
--- `<file>:<line>: <module> <symbol> ...`.
function tree_failures.worded(db: Build): {string}
  local rows, trouble = db:rows(
    "SELECT d.module, d.symbol, d.signature, d.file, d.line FROM docs d WHERE " .. symbols.shown_docs("d", true) ..
      " AND d.signature LIKE '%string%' ORDER BY d.file, d.line, d.id")
  if rows == nil then
    return { "reading the docs: " .. tostring(trouble) }
  end
  local out: mut {string} = {}
  for _, row in ipairs(rows) do
    if tree_failures.words(row:text(3)) then
      out[#out + 1] = row:text(4) .. ":" .. tostring(row:integer(5)) .. ": " .. row:text(1) .. " " .. row:text(2) ..
        " answers a failure as a string, which holds no kind, errno or path: return `(T) | (nil, Failure)` " ..
        "(cosmic/failure.tl), `(true) | (nil, Failure)` where it has no value to return"
    end
  end
  return out
end

return tree_failures
