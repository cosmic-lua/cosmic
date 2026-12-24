--- The work of [`cosmic.yaml`], held to a ratio: four times the text costs about four times as much, whatever it
--- holds. A quadratic form costs about sixteen times.
local Speed = require("lang.speed")
local Test = require("cosmic.test")
local Yaml = require("cosmic.yaml")

Test.policy{}

--- Texts by name, each of a size in proportion to `n`; the reader looks ahead or back in each.
local function texts(n: integer): {string: string}
  return {
    ["a usual file"] = ("- name: x y\n  on: [a, b]\n  run: |\n    make\n"):rep(n),
    ["spaces inside a value"] = "a: b" .. (" "):rep(n * 20) .. "c", ["colons in a value"] = "a: " .. ("b:"):rep(n * 10),
    ["spaces before line ends"] = "'" .. ("a    \n "):rep(n * 4) .. "'", ["blank lines"] = "a:" .. ("\n "):rep(n * 10) .. "\nb: 1",
    ["blank lines in a value"] = "a: x" .. ("\n \n y"):rep(n * 4), ["digits"] = "a: " .. ("1"):rep(n * 20) .. "x",
    ["base 60"] = "a: " .. ("1:1"):rep(n * 7), ["marks in a block"] = "a: |\n" .. ("  ---\n"):rep(n * 4),
    ["lists in a list"] = "[" .. ("[],"):rep(n * 5) .. "]", ["escapes"] = '"' .. ("\\n"):rep(n * 10) .. '"',
    ["lines like marks"] = "---\n" .. ("---a: |\n x\n"):rep(n),
  }
end

local function test_a_read_is_linear()
  local small, large = texts(100), texts(400)
  for name, text in pairs(small) do
    local longer = assert(large[name])
    local ok, why = Speed.within(function()
      local _, _ = Yaml.front_matter(text)
      local _, _ = Yaml.decode(text)
    end, function()
      local _, _ = Yaml.front_matter(longer)
      local _, _ = Yaml.decode(longer)
    end, 6)
    assert(ok, "four times " .. name .. " cost more than six times as much: " .. why)
  end
end
