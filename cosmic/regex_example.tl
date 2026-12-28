--- Worked examples for [`cosmic.regex`]. `cosmic docs` shows each example under the symbol it demonstrates, and
--- `cosmic test` runs them like any other test. See doc/design.md's `examples` table.

local Regex = require("cosmic.regex")

local record Example
end

--- Compile a pattern once, then find its first match and read its groups
--- by number or by name.
function Example.compile()
  local date = assert(Regex.compile("(?<year>\\d{4})-(?<month>\\d{2})-(?<day>\\d{2})"))
  local m = assert(date:find("released on 2026-11-29, at last"))
  print(m.text, m.start, m.stop, m:group("month"), m:group(1))
  assert(m.text == "2026-11-29" and m:group("day") == "29")
end

--- A refused pattern returns nil and a `Failure` whose column is the offending byte.
function Example.compile_refused()
  local pattern, why = Regex.compile("a(b")
  print(tostring(why))
  assert(pattern == nil and why.column == 2)
end

--- Each match in turn, left to right.
function Example.find_all()
  local word = assert(Regex.compile("\\w+"))
  local words: mut {string} = {}
  for m in word:find_all("one, two; three") do
    table.insert(words, m.text)
  end
  print(table.concat(words, " "))
  assert(#words == 3 and words[3] == "three")
end

--- Replace each match, naming groups in the template.
function Example.replace()
  local swap = assert(Regex.compile("(?<first>\\w+) (?<last>\\w+)"))
  local swapped, count = swap:replace("Ada Lovelace", "${last}, $first")
  print(swapped, count)
  assert(swapped == "Lovelace, Ada" and count == 1)
end

--- Cut a text at each match of a separator.
function Example.split()
  local comma = assert(Regex.compile("\\s*,\\s*"))
  local fields = comma:split("a , b,c ,d")
  print(table.concat(fields, "|"))
  assert(#fields == 4 and fields[2] == "b")
end

--- A pattern that matches a text as written, whatever it holds.
function Example.escape()
  local exact = assert(Regex.compile(Regex.escape("1+1=2?")))
  print(exact.source)
  assert(exact:test("is 1+1=2? yes") and not exact:test("11=2"))
end

return Example
