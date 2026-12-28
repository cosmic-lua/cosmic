--- Settings in a text format that people and programs can read and write. Each line holds a setting's name, its
--- value, and the allowed values after ` # `. The desktop of use.cosmic.as exposes each window's settings in
--- `/dev/windows/ID/settings`, and an app declares its own with [`cosmic.ui`]'s `settings`.
---
---     local Settings = require("cosmic.settings")
---     local list: {Settings.Setting} = {
---       { name = "wrap", value = "on", choices = { "on", "off" } },
---       { name = "size", value = "14", least = 10, most = 30 },
---     }
---     Fs.stdout:write(Settings.text(list))!
---     for _, one in ipairs(Settings.changes(list, "wrap off\n")!) do
---       print(one.name, one.value)
---     end
---
--- A text updates only the settings its lines name. Other settings stay unchanged.
---
--- Defaults for new windows live in `~/.config/cosmic/settings`. Each line starts with a target: a window kind, a
--- file name, or an app name, where `*` matches any text. `cosmic agent model` stores its model there too:
---
---     agent: model haiku
---     *.md: wrap off
---     dial: size 20
---
--- [`Settings.defaults`] reads it, and [`Settings.keep`] changes a line of it.

local Failure = require("cosmic.failure")
local String = require("cosmic.string")

--- Maximum choices listed on one line.
local SHOWN_MOST <const> = 8

--- Maximum length of a value in bytes.
local VALUE_MOST <const> = 200

local record Settings
  --- A single setting. When `choices`, `least`, and `most` are all omitted, any single-line text is a valid value.
  record Setting
    --- a word
    name: string
    --- The current value.
    value: string
    --- Allowed values, when the setting takes a fixed set of words.
    choices?: {string}
    --- Minimum allowed value, for an integer setting.
    least?: integer
    --- Maximum allowed value, for an integer setting.
    most?: integer
    --- Where to find the full list of choices, when there are too many to list on one line.
    lists?: string
  end

  --- A change to one setting.
  record Change
    --- The setting name.
    name: string
    --- The new value.
    value: string
  end
end

--- Formats the allowed values of `setting` as text.
local function allowed(setting: Settings.Setting): string
  local choices = setting.choices
  if choices ~= nil then
    local shown = table.concat(choices, ", ", 1, math.min(#choices, SHOWN_MOST))
    local lists = setting.lists
    if #choices > SHOWN_MOST then
      shown = shown .. " and " .. tostring(#choices - SHOWN_MOST) .. " more"
      if lists ~= nil then shown = shown .. ": " .. lists end
    end
    return shown
  end
  local least, most = setting.least, setting.most
  if least ~= nil and most ~= nil then return tostring(least) .. " to " .. tostring(most) end
  if least ~= nil then return tostring(least) .. " or more" end
  if most ~= nil then return tostring(most) .. " or less" end
  return ""
end

--- Returns an error message if `value` is invalid for `setting`, or nil if it is valid.
local function fault(setting: Settings.Setting, value: string): string?
  local choices = setting.choices
  if choices ~= nil then
    for _, choice in ipairs(choices) do
      if choice == value then return nil end
    end
    return setting.name .. " is one of " .. allowed(setting)
  end
  local least, most = setting.least, setting.most
  if least ~= nil or most ~= nil then
    local number = if value:find("^%-?%d+$") ~= nil then math.tointeger(tonumber(value)) else nil end
    if number == nil or (least ~= nil and number < least) or (most ~= nil and number > most) then
      return setting.name .. " is a whole number, " .. allowed(setting)
    end
    return nil
  end
  if #value > VALUE_MOST then
    return setting.name .. " has " .. tostring(VALUE_MOST) .. " bytes at most"
  end
  return nil
end

--- Returns `line` without its trailing comment. A comment starts with `#` surrounded by spaces, so `#ff0000` stays a
--- value.
local function said(line: string): string
  local bare = (line .. " "):gsub("%s#%s.*$", "")
  return String.trim(bare)
end

--- Returns `text` flattened to one line with any comment delimiter removed.
local function plain(text: string): string
  -- Pad with spaces because a name precedes the value and a comment may follow it.
  local line = " " .. text:gsub("%c+", " ") .. " "
  while line:find("%s#%s") ~= nil do
    line = line:gsub("%s#%s", " ")
  end
  return String.trim(line)
end

--- Returns whether `name` is a valid setting name at the start of a line.
local function is_word(name: string): boolean
  return name:find("^%w[%w_.%-]*$") ~= nil
end

--- Formats `list` as text, one setting per line. Omits any setting whose name is not a word made of letters, digits,
--- `_`, `.`, and `-`.
function Settings.text(list: {Settings.Setting}): string
  local wide = 0
  for _, one in ipairs(list) do
    if is_word(one.name) and #one.value <= 24 then
      wide = math.max(wide, #one.name + #one.value + 1)
    end
  end
  local lines: mut {string} = {}
  for _, one in ipairs(list) do
    if is_word(one.name) then
      local line, may = one.name .. " " .. plain(one.value), plain(allowed(one))
      if may ~= "" then line = line .. string.rep(" ", wide - #line) .. "  # " .. may end
      lines[#lines + 1] = line .. "\n"
    end
  end
  return table.concat(lines)
end

--- Validates `wanted` against `list` and returns the settings whose values change, in the order of `list`. When
--- `wanted` sets the same setting twice, the later entry wins. If any entry names an unknown setting or an invalid
--- value, returns nil and a [`Failure`] with the entry's index in `wanted` as its line, and nothing is set.
function Settings.set(list: {Settings.Setting}, wanted: {Settings.Change}): ({Settings.Change}) | (nil, Failure)
  local names: mut {string} = {}
  local now, values: mut {string: Settings.Setting}, mut {string: string} = {}, {}
  for _, one in ipairs(list) do
    if is_word(one.name) then
      names[#names + 1] = one.name
      now[one.name] = one
    end
  end
  for at, one in ipairs(wanted) do
    local setting = now[one.name]
    if setting == nil then
      local there = if #names == 0 then "there are none" else "there is " .. String.listed(names) end
      return nil, Failure.at("no setting has the name " .. String.cut(one.name, 40) .. ": " .. there, at)
    end
    -- Do not reject a setting's current value when it is written back unchanged.
    local wrong = if one.value ~= plain(setting.value) then fault(setting, one.value) else nil end
    if wrong ~= nil then return nil, Failure.at(wrong, at) end
    values[one.name] = one.value
  end
  local changes: mut {Settings.Change} = {}
  for _, one in ipairs(list) do
    local value = values[one.name]
    if value ~= nil and now[one.name] == one and value ~= plain(one.value) then
      changes[#changes + 1] = { name = one.name, value = value }
    end
  end
  return changes
end

--- Parses `text` and returns the changes to `list`, following the rules of [`Settings.set`]. Empty lines and lines
--- starting with `#` are ignored. On failure, the [`Failure`] reports the line number in `text`.
function Settings.changes(list: {Settings.Setting}, text: string): ({Settings.Change}) | (nil, Failure)
  local wanted: mut {Settings.Change} = {}
  local places: mut {integer} = {}
  local at = 0
  for line in String.lines(text) do
    at = at + 1
    local name, value = said(line):match("^([^%s#]%S*)%s*(.*)$")
    if name ~= nil and value ~= nil then
      wanted[#wanted + 1] = { name = name, value = value }
      places[#places + 1] = at
    end
  end
  local changes, why = Settings.set(list, wanted)
  if changes == nil then return nil, Failure.at(why.message, places[why.line or 1] or 1) end
  return changes
end

--- Parses a defaults line into its target, setting name, and value.
local function parts(line: string): (string, string, string)
  local whose, name, value = said(line):match("^([^#:%s][^:]-)%s*:%s*([^%s#]%S*)%s*(.*)$")
  if whose == nil or name == nil or value == nil then return "", "", "" end
  return whose, name, value
end

--- Returns the default changes from `text` whose target matches any entry in `names`, such as
--- `{ "editor", "notes.md" }`. When two matching lines set the same setting, the later line wins.
--- [`Settings.changes`] checks whether a window supports each setting.
function Settings.defaults(text: string, names: {string}): {Settings.Change}
  local found: mut {Settings.Change} = {}
  for line in String.lines(text) do
    local whose, name, value = parts(line)
    local form = "^" .. whose:gsub("[%^%$%(%)%%%.%[%]%+%-%?]", "%%%0"):gsub("%*", ".*") .. "$"
    for _, one in ipairs(names) do
      if whose ~= "" and one:find(form) ~= nil then
        local others: mut {Settings.Change} = {}
        for _, had in ipairs(found) do
          if had.name ~= name then others[#others + 1] = had end
        end
        others[#others + 1] = { name = name, value = value }
        found = others
        break
      end
    end
  end
  return found
end

--- Returns the value that `text` gives to setting `name` for the exact target `whose` (without `*` matching), as
--- written by [`Settings.keep`]. Returns nil if no line matches.
function Settings.kept(text: string, whose: string, name: string): string?
  local found: string? = nil
  for line in String.lines(text) do
    local its, set, value = parts(line)
    if its == whose and set == name then found = value end
  end
  return found
end

--- Returns `text` with the line for target `whose` and setting `name` set to `value`, added when there is none, or
--- removed when `value` is nil. Other lines and any trailing comment on the updated line stay unchanged.
function Settings.keep(text: string, whose: string, name: string, value?: string): string
  local lines: mut {string} = {}
  local wanted = if value ~= nil then whose .. ": " .. name .. " " .. plain(value) else nil end
  for line in String.lines(text) do
    local its, set = parts(line)
    if its ~= whose or set ~= name then
      lines[#lines + 1] = line
    elseif wanted ~= nil then
      lines[#lines + 1] = wanted .. ((line .. " "):match("(%s+#%s.-)%s*$") or "")
      wanted = nil
    end
  end
  if lines[#lines] == "" then lines[#lines] = nil end
  if wanted ~= nil then lines[#lines + 1] = wanted end
  return if #lines == 0 then "" else table.concat(lines, "\n") .. "\n" end
end

return Settings
