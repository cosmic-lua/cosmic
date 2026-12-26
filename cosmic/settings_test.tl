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
  says(text:match("city.*$") or "", "city New #York is  big\n")
  says(sets(text), "")
end

local function test_a_line_sets_one()
  says(sets("model g"), "model=g")
  says(sets("\n# all of it\n  wrap\toff # on, off\r\nsize 30\n"), "wrap=off|size=30")
  says(sets("city São  Paulo # of 2\r"), "city=São  Paulo")
  says(sets("city C#"), "city=C#")
  says(sets("city"), "city=")
  says(sets("city #1"), "city=#1")
  -- The last line counts, also where it is what was there.
  says(sets("wrap off\nwrap on\nsize 12\nsize 13"), "size=13")
end

local function test_what_is_no_value_is_refused()
  says(sets("wrap off\nwrap maybe"), "wrap is one of on, off at line 2")
  says(sets("wrap"), "wrap is one of on, off at line 1")
  says(sets("modell g"), "no setting has the name modell: there is model, wrap, size and city at line 1")
  for _, value in ipairs({ "9", "31", "12.5", "x", "", "99999999999999999999" }) do
    says(sets("size " .. value), "size is a whole number, 10 to 30 at line 1")
  end
  says(sets("city " .. string.rep("x", 201)), "city has 200 bytes at most at line 1")
  -- Yet what is there may be written back.
  local odd: {Settings.Setting} = { { name = "size", value = "5", least = 10 }, { name = "color", value = "#f00" }, { name = "two words", value = "x" }, { name = "sign", value = "# x" } }
  says(Settings.text(odd), "size 5      # 10 or more\ncolor #f00\nsign x\n")
  local changes = Settings.changes(odd, Settings.text(odd) .. "color #0f0\ncolor  # none")!
  assert(#changes == 1 and changes[1]!.value == "")
  local _, why = Settings.changes({}, "wrap on")
  says(tostring(why), "no setting has the name wrap: there are none at line 1")
end

local function test_the_defaults_of_a_window()
  local text = "agent: model haiku # quick\n* : wrap on\n*.md: wrap off\nsub/*: size 12\n\n# *.md: wrap on\nnonsense\na.b:size 9\n: x y\n"
  local function given(names: {string}): string
    local out: mut {string} = {}
    for i, one in ipairs(Settings.defaults(text, names)) do
      out[i] = one.name .. "=" .. one.value
    end
    return table.concat(out, "|")
  end
  says(given({ "agent" }), "model=haiku|wrap=on")
  says(given({ "editor", "sub/notes.md", "notes.md" }), "wrap=off|size=12")
  says(given({ "axb" }), "wrap=on")
  says(given({ "a.b" }), "wrap=on|size=9")
  says(given({}), "")
end

local function test_a_line_is_kept_among_the_others()
  says(Settings.keep("", "agent", "model", "haiku"), "agent: model haiku\n")
  says(Settings.keep("a: b c", "agent", "model", "haiku"), "a: b c\nagent: model haiku\n")
  says(Settings.keep("agent: model x  # why\nagent: model y\nagent: effort z\n", "agent", "model", "o/p:free"), "agent: model o/p:free  # why\nagent: effort z\n")
  says(Settings.keep("agent: model x\n", "agent", "model"), "")
end

local function test_what_is_kept_is_of_one_name()
  local text = Settings.keep("*: model sonnet\n", "agent", "model", "haiku")
  says(Settings.kept(text, "agent", "model") or "none", "haiku")
  says(Settings.kept("*: model sonnet\n", "agent", "model") or "none", "none")
end
