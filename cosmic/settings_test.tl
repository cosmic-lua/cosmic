--- Tests of [`cosmic.settings`].

local Settings = require("cosmic.settings")

local LIST: {Settings.Setting} = {
  { name = "model", value = "haiku", choices = { "opus", "sonnet", "haiku", "a", "b", "c", "d", "e", "f", "g" }, lists = "cosmic agent model" },
  { name = "wrap", value = "on", choices = { "on", "off" } },
  { name = "size", value = "14", least = 10, most = 30 },
  { name = "city", value = "New #York\nis  # big" },
}

--- What `text` sets, or why it does not.
local function sets(text: string): string
  local changes, why = Settings.changes(LIST, text)
  if changes == nil then return tostring(why) end
  local out: mut {string} = {}
  for i, one in ipairs(changes) do
    out[i] = one.name .. "=" .. one.value
  end
  return table.concat(out, "|")
end

local function says(got: string, wanted: string)
  assert(got == wanted, got)
end

local function test_its_own_text_changes_nothing()
  local text = Settings.text(LIST)
  assert(text:find("model haiku  ", 1, true) ~= nil, text)
  says(text:match("#[^\n]*\n") or "", "# opus, sonnet, haiku, a, b, c, d, e and 2 more: cosmic agent model\n")
  says(text:match("city.*$") or "", "city New York is   big\n")
  says(sets(text), "")
end

local function test_a_line_sets_one()
  says(sets("model g"), "model=g")
  says(sets("\n# all of it\n  wrap\toff # on, off\r\nsize 30\n"), "wrap=off|size=30")
  says(sets("city São  Paulo # of 2"), "city=São  Paulo")
  says(sets("city C#"), "city=C#")
  says(sets("city"), "city=")
end

local function test_what_is_no_value_is_refused()
  says(sets("wrap off\nwrap maybe"), "wrap is one of on, off at line 2")
  says(sets("wrap"), "wrap is one of on, off at line 1")
  says(sets("modell g"), "no setting has the name modell: there is model, wrap, size and city at line 1")
  for _, value in ipairs({ "9", "31", "12.5", "x", "", "99999999999999999999" }) do
    says(sets("size " .. value), "size is a whole number, 10 to 30 at line 1")
  end
  says(sets("city " .. string.rep("x", 201)), "city has 200 bytes at most at line 1")
  local _, why = Settings.changes({}, "wrap on")
  says(tostring(why), "no setting has the name wrap: there are none at line 1")
end
