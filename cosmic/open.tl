--- Custom open rules for the desktop served by `cosmic desktop`. The desktop's `open.tl` file is a program that
--- defines rules. These rules run before the desktop's built-in handling for a file, a site, or an app. They apply to
--- a Cmd-click or Ctrl-click, a tap on a phone, and `open`.
---
---     local Open = require("cosmic.open")
---     Open.run({
---       { match = [[#(\d+)]], site = "https://github.com/cosmic-lua/cosmic/pull/$1" },
---       { match = [[note:(\w+)]], file = "notes/$1.md" },
---       { match = [[commit ([0-9a-f]{7,})]], command = "git show $1" },
---       { match = [[ask: (.+)]], comment = "Look into this: $1" },
---     })
---
--- `match` is a [`cosmic.regex`] pattern. It matches the pressed line at the press position, or the whole input given
--- to `open`. In the rule's output, `$1` is the first capture group, `$0` is the whole match, and `$$` is a literal
--- `$`. The first matching rule wins. A rule that names a missing file does not match.
---
--- Rules never execute commands automatically. A `site` prompts for confirmation with its full address. A `command`
--- is placed at the prompt for you to read and run with Enter. A `comment` is placed in the chat message box along
--- with the pressed line. On a phone, a button shows the command or comment to run or send. In a terminal, `open`
--- prints the command for you to enter. In a `command`, write `$1` without quotes: it expands to one shell-quoted
--- word, and the rule does not match if that word begins with `-`.
---
--- [`Open.run`] also accepts sizes, which define selectable pieces of text. The desktop highlights one Block of text,
--- and pressing it shrinks the selection to the next smaller piece at that position. In an editor, pressing selected
--- text expands the selection, wrapping from the largest piece back to the word. The built-in sizes are Word, Name,
--- Text, Command, Sentence, Line, and Block. A custom size with a built-in name replaces it. A size with an empty
--- `match` removes that built-in size, except Block, because something is always highlighted. Custom sizes are
--- searched within 8 KB of the press, and a Block within about 16 KB of text at a time:
---
---     Open.run({}, {
---       { name = "Block", match = [[(?ms)^local function .*?^end$]] },
---       { name = "Sentence", match = "" },
---     })
---
--- The program runs once, and again whenever the file changes, so it can compute its rules (for example, from a
--- project's files).

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Regex = require("cosmic.regex")

--- Limits on the number of rules or sizes, pattern length in bytes, and rule output length in bytes.
local RULES_MOST <const> = 200
local PATTERN_MOST <const> = 1000
local GIVES_MOST <const> = 2000
--- Maximum length of a size name, in bytes.
local NAME_MOST <const> = 24

local record Open
  --- Action for text matching a rule. Set exactly one of `file`, `site`, `command`, or `comment`.
  record Rule
    --- The pattern for the text.
    match: string
    --- File path, relative to the home directory.
    file?: string
    --- Site URL, such as `https://…`.
    site?: string
    --- Shell command to place at the prompt. Capture groups are shell-quoted as needed.
    command?: string
    --- Message for the agent about the pressed line.
    comment?: string
  end

  --- A piece of text that pressing a selection can select.
  record Size
    --- Name of the size, used to replace a built-in size. Block is the highlighted unit.
    name: string
    --- Pattern for the piece; it may span multiple lines. If it has a capture group, the first group is the piece.
    --- Leading and trailing whitespace is trimmed, except at the start of a line.
    match: string
    --- Whether this size applies only to prose (such as a talk or a page), not to files or terminals.
    prose?: boolean
  end

  enum Kind
    "file"
    "site"
    "command"
    "comment"
  end

  --- Result of a matching rule.
  record Found
    --- Which of the four rule kinds matched.
    kind: Kind
    --- The expanded file path, site address, command line, or comment.
    to: string
    --- Part of the matched text before the press position.
    left: string
    --- Part of the matched text after the press position.
    right: string
  end
end

--- Returns `rule`'s output template and kind, or nil if it sets none or more than one of the four fields.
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

--- Returns whether a capture group appears inside quotes in `template`. Captured text is shell-quoted as one word,
--- which surrounding quotes would break.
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

--- Returns a message describing what is wrong with `rule`, or nil if it is valid.
local function fault(rule: Open.Rule): string?
  local template = gives(rule)
  if template == nil then return "must have one of file, site, command, or comment" end
  if #rule.match > PATTERN_MOST or #template > GIVES_MOST then return "it is too long" end
  local pattern, why = Regex.compile(rule.match)
  if pattern == nil then return tostring(why) end
  if rule.command ~= nil and in_quotes(template) then
    return "do not quote or escape a group in command; it is quoted automatically"
  end
  for sign in template:gsub("%$%$", ""):gmatch("%$(.?)") do
    local number = if sign:find("^%d$") ~= nil then math.tointeger(tonumber(sign)) else nil end
    if number == nil then return "a $ must be followed by a digit or another $" end
    if number > pattern.group_count then return "match has no group " .. sign end
  end
  return nil
end

--- Returns a message describing what is wrong with `size`, or nil if it is valid.
local function fault_of_size(size: Open.Size): string?
  if size.name == "" or #size.name > NAME_MOST or size.name:find("%c") ~= nil then
    return "name must be 1 to " .. tostring(NAME_MOST) .. " bytes with no control characters"
  end
  if #size.match > PATTERN_MOST then return "it is too long" end
  local pattern, why = Regex.compile(size.match)
  if pattern == nil then return tostring(why) end
  return nil
end

--- Checks that every entry in `rules` and `sizes` is valid. Returns true, or nil and a [`Failure`] naming the first
--- invalid entry.
function Open.check(rules: {Open.Rule}, sizes?: {Open.Size}): (true) | (nil, Failure)
  local all = sizes or {}
  if #rules > RULES_MOST or #all > RULES_MOST then
    return nil, Failure.new("open: more than " .. tostring(RULES_MOST) .. " rules or sizes")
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

--- Returns `text` quoted as a single shell word.
local function quoted(text: string): string
  if text:find("^[%w_./~+@=:,][%w_./~+@=:,%-]*$") ~= nil then return text end
  return "'" .. text:gsub("'", "'\\''") .. "'"
end

--- Returns all matches from `rules` spanning the position between `before` and `after`, or only whole-line matches
--- when `whole` is true.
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
          -- Reject control characters (not visible in a line) and expanded values that look like command options.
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

--- Returns matches from `rules` for the position between `before` and `after` in a line, in rule order. The first
--- usable match wins. Rules that [`Open.check`] rejects produce no matches.
function Open.find(rules: {Open.Rule}, before: string, after: string): {Open.Found}
  return find(rules, before, after, false)
end

--- Returns matches from `rules` covering all of `text`, as [`Open.find`] does. Rules that match only part of `text`
--- produce no matches.
function Open.find_whole(rules: {Open.Rule}, text: string): {Open.Found}
  return find(rules, "", text, true)
end

--- Sends `rules` and selection `sizes` to the desktop. Call this as the last statement of `open.tl`. Raises if any
--- rule or size is invalid.
--- @entry the desktop's `open.tl`, which a person writes
function Open.run(rules: {Open.Rule}, sizes?: {Open.Size})
  Open.check(rules, sizes)!
  Fs.stdout:write(Json.encode_any({ rules = rules, sizes = sizes or {} })! .. "\n")!
end

return Open
