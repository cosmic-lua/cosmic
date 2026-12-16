local ZigMirrors = require("ci.zig_mirrors")

--- A zig_fetch.tl that lists `urls`, with a string before the list that is no mirror.
local function source(urls: {string}): string
  local quoted: mut {string} = {}
  for i, url in ipairs(urls) do
    quoted[i] = '  "' .. url .. '",'
  end
  return 'local NAME <const> = "https://ziglang.org/download/"\n' ..
    "local MIRRORS <const>: {string} = {\n" .. table.concat(quoted, "\n") .. "\n}\n" ..
    'local OTHER <const> = "https://example.test"\n'
end

--- A context of `listed` in zig_fetch.tl and `published` text, or a fetch that fails with `trouble`.
local function context(listed: {string}, published: string, trouble?: string): ZigMirrors.Context
  return {
    source = source(listed),
    fetch = function(url: string): string?, string
      assert(url == ZigMirrors.url, url)
      if trouble ~= nil then return nil, trouble end
      return published, ""
    end,
  }
end

local function test_the_published_lines_are_the_mirrors()
  local got = table.concat(ZigMirrors.published("https://b.test\n\n# a note\n  https://a.test  \nhttps://b.test\n"), " ")
  assert(got == "https://a.test https://b.test", got)
end

local function test_the_listed_strings_are_only_the_lists()
  local got = table.concat(assert(ZigMirrors.listed(source({ "https://b.test", "https://a.test" }))), " ")
  assert(got == "https://a.test https://b.test", got)
  local none, why = ZigMirrors.listed("local X = {}\n")
  assert(none == nil, why)
  assert(why:find("no `local MIRRORS", 1, true), why)
end

--- The same mirrors in another order pass.
local function test_the_same_mirrors_pass()
  local said = ZigMirrors.check(context({ "https://b.test", "https://a.test" }, "https://a.test\nhttps://b.test\n"))
  assert(said:find("lists the 2 mirrors https://", 1, true), said)
end

--- A difference fails, naming each mirror to add and to drop.
local function test_a_difference_names_each_mirror()
  local ok, err = pcall(ZigMirrors.check, context({ "https://a.test", "https://gone.test" },
    "https://a.test\nhttps://new.test\n"))
  assert(not ok)
  local text = tostring(err)
  assert(text:find("  add  https://new.test", 1, true), text)
  assert(text:find("  drop https://gone.test", 1, true), text)
end

--- A failed fetch, or an empty list, fails the check.
local function test_a_failed_fetch_fails()
  local ok, err = pcall(ZigMirrors.check, context({ "https://a.test" }, "", "status 503"))
  assert(not ok)
  assert(tostring(err):find("status 503", 1, true), tostring(err))
  ok, err = pcall(ZigMirrors.check, context({ "https://a.test" }, "# nothing\n"))
  assert(not ok)
  assert(tostring(err):find("lists no mirror", 1, true), tostring(err))
end
