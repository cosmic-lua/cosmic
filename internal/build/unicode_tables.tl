--- Generates the C Unicode tables for [`core/regex_parse.c`] from three Unicode Character Database files in `vendor/`:
--- `CaseFolding.txt` (vendor/ucd-case-folding), `DerivedGeneralCategory.txt` (vendor/ucd-categories), and
--- `Scripts.txt` (vendor/ucd-scripts).
---
--- - Case orbits: each character that simple case folding (status `C` or `S`) joins to another, paired with the next
---   character that folds with it in order, with the last wrapping back to the first. For example, `k`, `K`, and
---   U+212A KELVIN SIGN form one orbit.
--- - Properties: each two-letter general category except `Cn` (an unassigned character has no category to match) and
---   each script, by name, with its character ranges.
---
--- The generated C lives in core/regex_unicode.c, which regex_parse.c includes. A test
--- ([`internal/build/unicode_tables_test.tl`]) verifies that it matches the vendored files. Run
--- `bin/cosmic internal/build/write_unicode_tables.tl` to regenerate it after a version bump.

local String = require("cosmic.string")

local record UnicodeTables
  --- The texts of the three files.
  record Sources
    case_folding: string
    categories: string
    scripts: string
  end

  --- Paths, relative to the tree root, for the generated tables file and the source files it is built from.
  OUTPUT: string
  CASE_FOLDING: string
  CATEGORIES: string
  SCRIPTS: string
end

UnicodeTables.OUTPUT = "core/regex_unicode.c"
UnicodeTables.CASE_FOLDING = "vendor/ucd-case-folding/CaseFolding.txt"
UnicodeTables.CATEGORIES = "vendor/ucd-categories/DerivedGeneralCategory.txt"
UnicodeTables.SCRIPTS = "vendor/ucd-scripts/Scripts.txt"

--- A range of characters, first and last.
local record Range
  lo: integer
  hi: integer
end

--- Returns the fields of each data line in a UCD file, with comments stripped and each field trimmed.
local function data_lines(text: string): {{string}}
  local out: mut {{string}} = {}
  for line in text:gmatch("[^\n]+") do
    local data = String.trim((line:gsub("#.*$", "")))
    if data ~= "" then
      local fields: mut {string} = {}
      for _, field in ipairs(String.split(data, ";")) do
        fields[#fields + 1] = String.trim(field)
      end
      out[#out + 1] = fields
    end
  end
  return out
end

--- Returns the code point parsed from a hex UCD field. Raises if `field` is not a valid hex code point.
local function code(field: string): integer
  local value = math.tointeger(tonumber(field, 16))
  if value == nil or field:find("^%x+$") == nil then
    error("unicode_tables: not a code point: " .. field)
  end
  return value
end

--- Returns the character ranges for each value in a file of `range ; value` lines, sorted with adjacent ranges
--- merged.
local function ranges_by_value(text: string): {string: {Range}}
  local found: mut {string: mut {Range}} = {}
  for _, fields in ipairs(data_lines(text)) do
    local first, last = fields[1]!:match("^(%x+)%.%.(%x+)$")
    local lo = code(first or fields[1]!)
    local hi = if last ~= nil then code(last) else lo end
    local value = fields[2]!
    local list = found[value] or {}
    found[value] = list
    list[#list + 1] = { lo = lo, hi = hi }
  end
  local out: mut {string: {Range}} = {}
  for value, list in pairs(found) do
    table.sort(list, function(a: Range, b: Range): boolean return a.lo < b.lo end)
    local joined: mut {Range} = {}
    local top: Range? = nil
    for _, r in ipairs(list) do
      if top ~= nil and r.lo <= top.hi + 1 then
        top = { lo = top.lo, hi = math.max(top.hi, r.hi) }
      else
        if top ~= nil then joined[#joined + 1] = top end
        top = r
      end
    end
    if top ~= nil then joined[#joined + 1] = top end
    out[value] = joined
  end
  return out
end

--- Returns true if `a` comes before `b` byte by byte, matching C's strcmp order.
local function before(a: string, b: string): boolean
  for i = 1, math.min(#a, #b) do
    local x, y = a:byte(i)!, b:byte(i)!
    if x ~= y then return x < y end
  end
  return #a < #b
end

--- Returns the case orbits from CaseFolding.txt: pairs of each character with another case and the next character in
--- its orbit, sorted by character.
local function orbits(text: string): {{integer}}
  local members: mut {integer: mut {integer}} = {}
  --- Maps each character to the target character that all members of its orbit fold to.
  local seen: mut {integer: integer} = {}
  for _, fields in ipairs(data_lines(text)) do
    local status = fields[2]!
    if status == "C" or status == "S" then
      local from, to = code(fields[1]!), code(fields[3]!)
      -- core/regex_parse.c walks an orbit until it comes back to where it
      -- started: a character in two orbits would never come back.
      if seen[from] ~= nil or (seen[to] ~= nil and seen[to] ~= to) then
        local twice = if seen[from] ~= nil then from else to end
        error(string.format("unicode_tables: U+%04X is in two case orbits", twice))
      end
      seen[from], seen[to] = to, to
      local orbit = members[to] or { to }
      members[to] = orbit
      orbit[#orbit + 1] = from
    end
  end
  local out: mut {{integer}} = {}
  for _, orbit in pairs(members) do
    table.sort(orbit)
    for i, cp in ipairs(orbit) do
      out[#out + 1] = { cp, orbit[i % #orbit + 1]! }
    end
  end
  table.sort(out, function(a: {integer}, b: {integer}): boolean return a[1]! < b[1]! end)
  return out
end

--- Formats `numbers` as lines of C with `per` values per line, each as `0x...`.
local function hex_lines(numbers: {integer}, per: integer): string
  local lines: mut {string} = {}
  local line: mut {string} = {}
  for _, n in ipairs(numbers) do
    local text = string.format("0x%X,", n)
    line[#line + 1] = text
    if #line == per then
      lines[#lines + 1] = "  " .. table.concat(line, " ")
      line = {}
    end
  end
  if #line > 0 then lines[#lines + 1] = "  " .. table.concat(line, " ") end
  return table.concat(lines, "\n")
end

--- Returns the C source for the Unicode tables built from `sources`.
function UnicodeTables.render(sources: UnicodeTables.Sources): string
  local version = sources.case_folding:match("^# CaseFolding%-([%d.]+)%.txt") or "?"
  local properties: mut {string: {Range}} = {}
  for name, list in pairs(ranges_by_value(sources.categories)) do
    if name ~= "Cn" then properties[name] = list end
  end
  for name, list in pairs(ranges_by_value(sources.scripts)) do
    if properties[name] ~= nil then
      error("unicode_tables: a script and a category are both named " .. name)
    end
    properties[name] = list
  end
  local names: mut {string} = {}
  for name in pairs(properties) do
    names[#names + 1] = name
  end
  table.sort(names, before)
  local bounds: mut {integer} = {}
  local rows: mut {string} = {}
  for _, name in ipairs(names) do
    local list = properties[name]!
    rows[#rows + 1] = string.format('  {"%s", %d, %d},', name, #bounds // 2, #list)
    for _, r in ipairs(list) do
      bounds[#bounds + 1] = r.lo
      bounds[#bounds + 1] = r.hi
    end
  end
  local orbit_lines: mut {string} = {}
  local line: mut {string} = {}
  for _, pair in ipairs(orbits(sources.case_folding)) do
    local text = string.format("{0x%X, 0x%X},", pair[1]!, pair[2]!)
    line[#line + 1] = text
    if #line == 4 then
      orbit_lines[#orbit_lines + 1] = "  " .. table.concat(line, " ")
      line = {}
    end
  end
  if #line > 0 then orbit_lines[#orbit_lines + 1] = "  " .. table.concat(line, " ") end
  return table.concat({
    "/* The Unicode tables of core/regex_parse.c, which includes this file: it is",
    " * built only there (the checks of each core C file read it alone, so each table is",
    " * marked unused for them). Made by internal/build/unicode_tables.tl from Unicode " .. version .. "'s",
    " * CaseFolding.txt, DerivedGeneralCategory.txt and Scripts.txt (vendor/ucd-*):",
    " * do not edit it; `bin/cosmic internal/build/write_unicode_tables.tl` writes it again. */",
    "",
    "#include <stdint.h>",
    "",
    "/* Each character with another case, in order, then the next character of",
    " * its orbit: the characters a simple case folding joins, in order, the last",
    " * leading back to the first. */",
    "static const uint32_t unicode_orbits[][2] __attribute__((unused)) = {",
    table.concat(orbit_lines, "\n"),
    "};",
    "",
    "/* The first and last character of each range of each property. */",
    "static const uint32_t unicode_bounds[] __attribute__((unused)) = {",
    hex_lines(bounds, 8),
    "};",
    "",
    "/* Each general category (but Cn) and script by name, in byte order:",
    " * `count` ranges of unicode_bounds from range `first`. */",
    "static const struct unicode_property {",
    "  const char *name;",
    "  uint32_t first;",
    "  uint32_t count;",
    "} unicode_properties[] __attribute__((unused)) = {",
    table.concat(rows, "\n"),
    "};",
    "",
  }, "\n")
end

return UnicodeTables
