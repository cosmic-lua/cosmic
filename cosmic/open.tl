--- What a person's own words open on the desktop that `cosmic desktop` serves. The file `open.tl` of the desktop is a program
--- that gives rules, which come before what the desktop knows by itself: a file, a site, an app. They hold for a click with Cmd or
--- Ctrl, for a tap on a phone, and for `open`.
---
---     local Open = require("cosmic.open")
---     Open.run({
---       { match = [[#(\d+)]], site = "https://github.com/cosmic-lua/cosmic/pull/$1" },
---       { match = [[note:(\w+)]], file = "notes/$1.md" },
---       { match = [[commit ([0-9a-f]{7,})]], command = "git show $1" },
---       { match = [[ask: (.+)]], comment = "Look into this: $1" },
---     })
---
--- `match` is a pattern of [`cosmic.regex`]. It is looked for in the line of the text that was pressed, at the place of the press, or it takes the
--- whole of what `open` was given. In what the rule gives, `$1` is the text of its first group, `$0` all that matched, and `$$` a `$`. The first rule that
--- fits counts, and one that names a file that is not there does not fit.
---
--- A rule runs nothing: a `site` is asked for, with its whole address, a `command` is put at the prompt, where the person reads it and presses Enter, and
--- a `comment` waits in the message box of the chat, with the line that was pressed. A phone has a button that shows the command or the words, which
--- runs or says them. `open` in a terminal tells the command, for the person to enter. In a `command`, write `$1` without quotes: it is
--- one word, with the quotes that it needs, and a rule does not fit where that word would begin with `-`, as an option does.
---
--- [`Open.run`] also takes sizes, the pieces that a text has. The desktop lights one Block of the text in front, and a press on it takes less: the next smaller piece at that
--- place. In an editor a press on selected text takes more, and after the largest piece the word again. The desktop has Word, Name, Text, Command, Sentence, Line and
--- Block by itself. A size of yours with one of these names takes its place, and one whose `match` is empty takes it away, but for Block, as something is always lit. A size of
--- yours is looked for within 8 KB of the press, and a Block in about 16 KB of text at a time:
---
---     Open.run({}, {
---       { name = "Block", match = [[(?ms)^local function .*?^end$]] },
---       { name = "Sentence", match = "" },
---     })
---
--- The program itself runs once, and again when the file has changed. So it may work out its rules, as from the files of a project.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Regex = require("cosmic.regex")

--- The most rules, or sizes, and the most bytes of a pattern and of what a rule gives.
local RULES_MOST <const> = 200
local PATTERN_MOST <const> = 1000
local GIVES_MOST <const> = 2000
--- The most bytes of the name of a size.
local NAME_MOST <const> = 24

local record Open
  --- What becomes of a text that a rule fits. It has one of `file`, `site`, `command` and `comment`.
  record Rule
    --- the pattern of the text
    match: string
    --- the name of a file, from the home directory
    file?: string
    --- the address of a site, `https://…`
    site?: string
    --- a line for the shell, to be put at the prompt. What a group took is in quotes there where it needs them.
    command?: string
    --- words for the agent, about the line
    comment?: string
  end

  --- A piece of a text that a press on what is selected can select.
  record Size
    --- what it is called, to replace it: a Block is what is lit
    name: string
    --- the pattern of the piece, which may take several lines. Where it has a group, the first one is the piece. White space at the ends is left out, but for the start of a line.
    match: string
    --- whether it is for prose alone, as a talk or a page is, and not for a file or a terminal
    prose?: boolean
  end

  enum Kind
    "file"
    "site"
    "command"
    "comment"
  end

  --- What a rule gave.
  record Found
    --- which of the four it is
    kind: Kind
    --- the name, the address, the line or the words
    to: string
    --- what matched, in two parts: before the place that was pressed
    left: string
    --- and after it
    right: string
  end
end

--- What `rule` gives, and as what, or nil where it has none of the four, or more than one.
local function gives(rule: Open.Rule): (string?, Open.Kind)
  local found: string? = nil
  local kind: Open.Kind = "file"
  local count = 0
  local function take(what: Open.Kind, value?: string)
    if value ~= nil then
      found, kind, count = value, what, count + 1
    end
  end
  take("file", rule.file)
  take("site", rule.site)
  take("command", rule.command)
  take("comment", rule.comment)
  if count ~= 1 then return nil, kind end
  return found, kind
end

--- Whether a group stands in quotes in the line `template`. What it took becomes one word, which quotes around it would undo.
local function in_quotes(template: string): boolean
  if template:find("\\%$%d") ~= nil then return true end
  local open = ""
  for sign in template:gsub("\\[^$]", ""):gmatch("['\"$]%d?") do
    if sign:sub(1, 1) == open then
      open = ""
    elseif sign:sub(1, 1) == "$" then
      if open ~= "" and #sign == 2 then return true end
    elseif open == "" then
      open = sign:sub(1, 1)
    end
  end
  return false
end

--- What is wrong with `rule`, or nil.
local function fault(rule: Open.Rule): string?
  local template = gives(rule)
  if template == nil then return "it has one of file, site, command and comment" end
  if #rule.match > PATTERN_MOST or #template > GIVES_MOST then return "it is too long" end
  local pattern, why = Regex.compile(rule.match)
  if pattern == nil then return tostring(why) end
  if rule.command ~= nil and in_quotes(template) then
    return "a group stands in quotes, or behind a backslash, in command: write it without, as it gets the quotes that it needs"
  end
  for sign in template:gsub("%$%$", ""):gmatch("%$(.?)") do
    local number = if sign:find("^%d$") ~= nil then math.tointeger(tonumber(sign)) else nil end
    if number == nil then return "a $ in what it gives stands before a digit or another $" end
    if number > pattern.group_count then return "match has no group " .. sign end
  end
  return nil
end

--- What is wrong with `size`, or nil.
local function fault_of_size(size: Open.Size): string?
  if size.name == "" or #size.name > NAME_MOST or size.name:find("%c") ~= nil then
    return "its name has 1 to " .. tostring(NAME_MOST) .. " bytes, and no control character"
  end
  if #size.match > PATTERN_MOST then return "it is too long" end
  local pattern, why = Regex.compile(size.match)
  if pattern == nil then return tostring(why) end
  return nil
end

--- Whether each of `rules` and `sizes` can be used, or nil and a [`Failure`] that names the first that cannot.
function Open.check(rules: {Open.Rule}, sizes?: {Open.Size}): (true) | (nil, Failure)
  local all = sizes or {}
  if #rules > RULES_MOST or #all > RULES_MOST then
    return nil, Failure.new("open: more than " .. tostring(RULES_MOST) .. " rules, or sizes")
  end
  for i, rule in ipairs(rules) do
    local wrong = fault(rule)
    if wrong ~= nil then
      return nil, Failure.new("open: rule " .. tostring(i) .. ", " .. rule.match .. ": " .. wrong)
    end
  end
  for i, size in ipairs(all) do
    local wrong = fault_of_size(size)
    if wrong ~= nil then
      return nil, Failure.new("open: size " .. tostring(i) .. ", " .. size.name .. ": " .. wrong)
    end
  end
  return true
end

--- `text` as one word of the shell.
local function quoted(text: string): string
  if text:find("^[%w_./~+@=:,][%w_./~+@=:,%-]*$") ~= nil then return text end
  return "'" .. text:gsub("'", "'\\''") .. "'"
end

--- What `rules` give for the place between `before` and `after`, or where `whole`, those that take all of the line.
local function find(rules: {Open.Rule}, before: string, after: string, whole: boolean): {Open.Found}
  local found: mut {Open.Found} = {}
  local line = before .. after
  for _, rule in ipairs(rules) do
    local template, kind = gives(rule)
    local pattern, _ = Regex.compile(if whole then "\\A(?:" .. rule.match .. ")\\z" else rule.match end)
    if template ~= nil and pattern ~= nil and fault(rule) == nil then
      for match in pattern:find_all(line) do
        if match.start > #before + 1 then break end
        local fits = match.stop >= #before and match.stop >= match.start
        if fits then
          local option = false
          local to = template:gsub("()%$(.)", function(place: integer, sign: string): string
            if sign == "$" then return "$" end
            local took = match:group(math.tointeger(tonumber(sign)) or 0) or ""
            if kind ~= "command" then return took end
            option = option or (took:sub(1, 1) == "-" and template:sub(1, place - 1):find("[^%s%d]$") == nil)
            return quoted(took)
          end)
          -- What is not seen in a line is no part of one, and what was printed gives a program no option.
          if to:find("%c") == nil and not option then
            found[#found + 1] = { kind = kind, to = to, left = line:sub(match.start, #before), right = line:sub(#before + 1, match.stop) }
          end
          break
        end
      end
    end
  end
  return found
end

--- What `rules` give for the place between `before` and `after` in a line, in their order: the first that can be used is the one that counts.
--- Rules that [`Open.check`] refuses give nothing.
function Open.find(rules: {Open.Rule}, before: string, after: string): {Open.Found}
  return find(rules, before, after, false)
end

--- What `rules` give for all of `text`, as [`Open.find`] does: a rule that takes a part of it gives nothing.
function Open.find_whole(rules: {Open.Rule}, text: string): {Open.Found}
  return find(rules, "", text, true)
end

--- Gives `rules`, and the `sizes` of what is selected, to the desktop: the last statement of `open.tl`. Raises where one cannot be used.
--- @entry the desktop's `open.tl`, which a person writes
function Open.run(rules: {Open.Rule}, sizes?: {Open.Size})
  Open.check(rules, sizes)!
  Fs.stdout:write(Json.encode_any({ rules = rules, sizes = sizes or {} })! .. "\n")!
end

return Open
