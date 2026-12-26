--- Settings as a text that a person or a program can read and write: a line for each, with its name, its value and, behind
--- a ` # `, what it may be. The desktop that `cosmic desktop` serves shows those of each window so, in the file
--- `/dev/windows/ID/settings`, and an app has some of its own with [`cosmic.ui`]'s `settings`.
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
--- A text sets what its lines name, and the other settings stay as they are.
---
--- What new windows begin with is in one file of the person's, `~/.config/cosmic/settings`, whose lines begin with what they are
--- for: a kind of window, or the name of a file or an app, in which `*` stands for any text. The model of `cosmic agent model` is there too:
---
---     agent: model haiku
---     *.md: wrap off
---     dial: size 20
---
--- [`Settings.defaults`] reads it, and [`Settings.keep`] changes a line of it.

local Failure = require("cosmic.failure")
local String = require("cosmic.string")

--- The most choices that a line names.
local SHOWN_MOST <const> = 8

--- The most bytes of a value.
local VALUE_MOST <const> = 200

local record Settings
  --- One that there is. With neither `choices` nor `least` and `most`, any text of one line is a value.
  record Setting
    --- a word
    name: string
    --- what it is now
    value: string
    --- what it may be, where that is one of some words
    choices?: {string}
    --- where it is a whole number, no less than this
    least?: integer
    --- and no more than this
    most?: integer
    --- what lists the choices, for a setting with more than a line can name
    lists?: string
  end

  --- What a line sets.
  record Change
    --- the name of the setting
    name: string
    --- what it is to be, which it can be
    value: string
  end
end

--- What `setting` may be, in words.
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

--- Why `value` is none of `setting`, or nil where it is one.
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

--- `line` without its comment, which a `#` with space on both sides begins: so `#ff0000` is a value.
local function said(line: string): string
  local bare = (line .. " "):gsub("%s#%s.*$", "")
  return String.trim(bare)
end

--- `text` on one line, without what would begin a comment.
local function plain(text: string): string
  -- A name stands before it, and maybe a comment after it.
  local line = " " .. text:gsub("%c+", " ") .. " "
  while line:find("%s#%s") ~= nil do
    line = line:gsub("%s#%s", " ")
  end
  return String.trim(line)
end

--- Whether a line can begin with `name`.
local function is_word(name: string): boolean
  return name:find("^%w[%w_.%-]*$") ~= nil
end

--- The settings of `list` as a text, one on each line. One whose name is no word of letters, digits, `_`, `.` and `-` is left out.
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

--- What becomes of the settings of `list` where each of `wanted` is set: those that are to be another, in the order of `list`. Of two for the same
--- setting the later one counts. Nil and a [`Failure`] with the place in `wanted` as its line where one names no setting of `list`, or a value that
--- it cannot have: then nothing is to be set.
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
    -- The one that it has is no fault of whoever writes it back.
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

--- What the lines of `text` set among the settings of `list`, as [`Settings.set`] says. An empty line and one that begins with `#` set
--- nothing. The [`Failure`] has the line of `text`.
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

--- What a line of the defaults says: what it is for, a name and a value.
local function parts(line: string): (string, string, string)
  local whose, name, value = said(line):match("^([^#:%s][^:]-)%s*:%s*([^%s#]%S*)%s*(.*)$")
  if whose == nil or name == nil or value == nil then return "", "", "" end
  return whose, name, value
end

--- What the lines of `text` give to whatever has one of the names `names`, as `{ "editor", "notes.md" }`. Where two lines give the same
--- setting, the later one counts. Whether a window has such a setting is for [`Settings.changes`] to say.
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

--- The value that the lines of `text` give to the setting `name` of just what `whose` names, by no `*`: what [`Settings.keep`] wrote. Nil where
--- there is none.
function Settings.kept(text: string, whose: string, name: string): string?
  local found: string? = nil
  for line in String.lines(text) do
    local its, set, value = parts(line)
    if its == whose and set == name then found = value end
  end
  return found
end

--- `text` with a line that gives `value` as the setting `name` to what `whose` names, in the place of the one there was, or with none
--- where `value` is nil. All its other lines stay as they are, and so does the comment of this one.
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
