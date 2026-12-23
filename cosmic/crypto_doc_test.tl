--- doc/crypto.md lists every algorithm the crypto modules take: each
--- value of [`Key.Algorithm`], [`Hash.Algorithm`], [`Cipher.Algorithm`] and
--- [`Jose.Algorithm`], read from the modules' own source, is named in
--- backticks on the first line of a list entry of the doc. An algorithm added to one of the enums fails here until
--- the doc has an entry for it.
local Ast = require("lang.ast")
local Fs = require("cosmic.fs")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local Test = require("cosmic.test")

Test.policy{ grants = {
  { path = "doc/crypto.md", letters = "r" }, { path = "cosmic/key.tl", letters = "r" },
  { path = "cosmic/hash.tl", letters = "r" }, { path = "cosmic/cipher.tl", letters = "r" },
  { path = "cosmic/jose.tl", letters = "r" },
} }

--- The values of the enum `name` in `members`, or in a record among
--- them, at any depth; nil where there is none.
local function values_in(members: {Ast.Stat | Ast.Member}, name: string): {string}?
  for _, m in ipairs(members) do
    if m.kind == "Enum" and m.name.name == name then
      local values: mut {string} = {}
      for _, v in ipairs(m.values) do
        values[#values + 1] = v.value
      end
      return values
    elseif m.kind == "Record" then
      local found = values_in(m.members, name)
      if found ~= nil then return found end
    end
  end
  return nil
end

--- The values of the enum `name` that the module at `path` declares.
local function enum_values(path: string, name: string): {string}
  local source = assert(Fs.read(path))
  local parsed = Parser.parse(Lexer.lex(source, path), path, "tl")
  assert(#parsed.errors == 0, path .. ": does not parse")
  local values = values_in(parsed.chunk.body.stats, name)
  assert(values ~= nil and #values > 0, path .. ": no enum " .. name)
  return values
end

local function test_the_doc_lists_every_algorithm_the_crypto_modules_take()
  local entries: mut {string} = {}
  for line in (assert(Fs.read("doc/crypto.md")) .. "\n"):gmatch("([^\n]*)\n") do
    if line:sub(1, 2) == "- " then entries[#entries + 1] = line end
  end
  local entry_text = table.concat(entries, "\n")
  local record Enum
    path: string
    name: string
  end
  local enums: {Enum} = {
    { path = "cosmic/key.tl", name = "Algorithm" },
    { path = "cosmic/hash.tl", name = "Algorithm" },
    { path = "cosmic/cipher.tl", name = "Algorithm" },
    { path = "cosmic/jose.tl", name = "Algorithm" },
  }
  local missing: mut {string} = {}
  for _, e in ipairs(enums) do
    for _, value in ipairs(enum_values(e.path, e.name)) do
      if not entry_text:find("`" .. value .. "`", 1, true) then
        missing[#missing + 1] = e.path .. " " .. e.name .. " " .. value
      end
    end
  end
  assert(#missing == 0, "doc/crypto.md has no entry for: " .. table.concat(missing, ", "))
end
