--- @public
--- Decides whether a line typed at a prompt is a shell command or words for an agent, for prompts that accept both
--- (such as `cosmic sh` when an agent is listening).
---
--- What the shell can run stays with the shell, along with lines meant for it: lines with shell syntax or an option,
--- and command names that are one letter off. A typo costs nothing. Show the choice before the line is entered,
--- because no rule classifies every line right.
---
---     local place: Prompt.Place = { names = { cat = true, wc = true }, own = {}, replies = false,
---       file = function(name: string): boolean return name == "notes.md" end }
---     assert(Prompt.for_agent("what does this folder hold?", place))
---     assert(not Prompt.for_agent("cat notes.md | wc -l", place))

local record Prompt
  --- What the shell knows of where the line is typed.
  record Place
    --- Whether the shell runs something by this name.
    names: {string: boolean}
    --- Commands the user defined, whose arguments may be any words.
    own: {string: boolean}
    --- Whether there is a file by this name.
    file: function(string): boolean
    --- Whether the agent spoke last, so that a word alone may answer it.
    replies: boolean
  end
end

local function set(words: string): {string: boolean}
  local made: mut {string: boolean} = {}
  for word in words:gmatch("%S+") do
    made[word] = true
  end
  return made
end

--- Words that a sentence has, and a command seldom takes.
local JOINS <const> = set("the all an my me your you this that these those with from into to for of on is are was were be what which who how why when where " ..
    "please and or but not any some every each there it its it's i i'm can could would should does did about than because by as at in so we us our they them")
--- Words that begin a request and are not commands.
local BEGINS <const> = set("what what's whats why how how's where where's when who's whose can can't could would will should shall do does did is are am was were has have i i'd i'm i'll we we'd you " ..
    "please create write draw show list explain describe summarize summarise tell give get add remove delete change rename move fix improve translate count " ..
    "plot design generate look try let let's help turn put set play teach suggest plan hello hi hey thanks thank ok okay sure no nope yeah yep great cool nice continue undo")
--- Words that say something alone.
local ALONE <const> = set("hello hi hey thanks ok okay sure nope yeah yep great cool nice continue")
--- Pattern for a window ID, which has no vowels and is not a word.
local WINDOW <const> = "^[b-df-hj-kmnp-tv-xz][b-df-hj-kmnp-tv-xz2-9][b-df-hj-kmnp-tv-xz2-9][b-df-hj-kmnp-tv-xz2-9]$"
--- Replies to the agent, even when the shell has a command with the same name.
local ANSWERS <const>: {string: boolean} = { yes = true, no = true, ok = true, okay = true, sure = true, yep = true, nope = true, yeah = true, thanks = true, stop = true,
  ["go ahead"] = true, ["go on"] = true, ["do it"] = true, ["yes please"] = true, ["no thanks"] = true }
--- What a person may write for `mv` and the like.
local MOVES <const> = set("move remove delete rename copy")
--- Words that begin a request and are also common program names.
local PROGRAMS <const> = set("make convert compare test run start stop build use go check install")
--- Commands that take any words.
local TAKES <const> = set("echo printf export alias readonly local unset expr eval exec command builtin return exit trap cosmic desk git hint seq xargs env nohup sudo sh bash source")
--- Commands whose arguments are often plain words, so a single sentence word is weak evidence.
local NAMING <const> = set("grep egrep fgrep mkdir touch cp mv ln tr sed awk rmdir diff cmp read")
--- Subcommands of `git`, which is often mistyped as `it`.
local GIT <const> = set("add commit status push pull log diff clone checkout branch merge stash rebase fetch show")
--- Common programs from other systems that a user might expect here.
local ELSEWHERE <const> = set("npm npx yarn pnpm node deno bun pip pip3 python python3 ruby perl php java cargo rustc docker podman kubectl brew apt apt-get dnf yum pacman apk " ..
    "sudo systemctl service ssh scp rsync curl wget gcc clang cmake ninja nvim nano less emacs helm flutter rails vagrant tmux screen htop zsh bash fish gh aws gcloud terraform psql mysql sqlite3 code")

--- Returns whether `a` and `b` are within one edit (an insertion, deletion, substitution, or swap of two adjacent
--- letters). When `short` is true, also matches very short words.
local function near(a: string, b: string, short: boolean): boolean
  if #a > #b then a, b = b, a end
  if #b - #a > 1 or #b < 2 then return false end
  local at = 1
  while at <= #a and a:byte(at) == b:byte(at) do at = at + 1 end
  if #a < #b then return (short or #a > 2) and a:sub(at) == b:sub(at + 1) end
  if a:sub(at, at + 1) == b:sub(at, at + 1):reverse() and a:sub(at + 2) == b:sub(at + 2) then
    return true
  end
  -- Two words of two or three letters are near each other by chance.
  return (short or #a > 3) and a:sub(at + 1) == b:sub(at + 1)
end

--- Returns whether `text` contains shell syntax. When `strict` is true, also matches characters rare in a sentence.
local function syntax(text: string, strict: boolean): boolean
  if text:find("[|<>;&`\\%c]") ~= nil or text:find("%$[%a_({?@*#!]") ~= nil then return true end
  if text:find("^[%[%]{}()!#=~./%-]") ~= nil or text:find("^[%w_]+=") ~= nil or text:find("%s%-%-?%a") ~= nil then
    return true
  end
  return strict and text:find("[*\"$(){}%[%]=]") ~= nil
end

--- Whether `word` reads as the name of a file, or as a number.
local function filed(word: string): boolean
  return word:find("[%w_]%.%a%w*$") ~= nil or word:find("/", 1, true) ~= nil or word:find("^%d+$") ~= nil
end

--- Returns whether `first` may be a typo for a command in `names` or on another system.
local function slip(first: string, names: {string: boolean}, short: boolean): boolean
  for name in pairs(names) do
    if near(first, name, short) then return true end
  end
  for name in pairs(ELSEWHERE) do
    if near(first, name, short) then return true end
  end
  return false
end

--- Returns whether `line` is meant for the agent rather than the shell.
function Prompt.for_agent(line: string, place: Prompt.Place): boolean
  local text = (line:match("^%s*(.-)%s*$") or ""):gsub("\u{2019}", "'")
  -- Replace URLs so their punctuation does not look like shell syntax.
  local bare = text:gsub("%f[%w]%a+://%S+", "address")
  local words: mut {string} = {}
  local joins, files = 0, 0
  for word in bare:gmatch("%S+") do
    local plain = word:gsub("^[\"(]+", ""):gsub("[%.,;!?:\")]+$", ""):lower()
    words[#words + 1] = plain
    if #words > 1 and JOINS[plain] == true and not place.file(word) then joins = joins + 1 end
    if #words > 1 and (filed(plain) or place.file(word)) then files = files + 1 end
  end
  local first = words[1]
  if first == nil then return false end
  local typed = bare:match("^%S+") or ""
  -- A number alone replies to an agent that listed choices.
  if place.replies and bare:find("^%d%d?$") ~= nil then return true end
  if place.replies and ANSWERS[table.concat(words, " ")] == true then return true end
  local option = bare:find("%s%-%-?%a") ~= nil
  local known = place.names[first] == true
  if known or PROGRAMS[first] == true then
    if place.own[first] == true then return false end
    -- The desktop has `tell` and `send` commands that take a window ID; a sentence continues with a word instead.
    if known and (first == "tell" or first == "send") then
      local second = bare:match("^%a+%s+([^%s;&|<>]*)")
      return second ~= nil and second:find("^[%w\x80-\xff]") ~= nil and second:find(WINDOW) == nil
    end
    if first == "time" and place.names[words[2] or ""] == true then return false end
    -- Many commands take `all` as a final argument.
    if words[#words] == "all" and not place.file("all") then joins = joins - 1 end
    if #words < 3 or option or (known and TAKES[first] == true) then return false end
    if words[3] == "in" and (first == "for" or first == "case" or first == "select") then
      return false
    end
    -- The shell would execute backticked text in a sentence that only mentions a command, such as: find out what
    -- `rm x` does.
    if typed:lower() == first and NAMING[first] == nil then
      local signs = if known then "[|;&<>$=\\]" else "[|=\\]" end
      local quotes = bare:find("`", 1, true) ~= nil and (joins > 0 or not known)
      if bare:find(signs) == nil and (quotes or joins > (if known then 1 else 0 end)) then
        return true
      end
    end
    -- A quote inside a word is an apostrophe; any other starts a quoted string.
    local prose = bare:gsub("(%a)'(%a)", "%1%2")
    if syntax(prose, true) or prose:find("'", 1, true) ~= nil then return false end
    if NAMING[first] == true then return joins > 1 and #words > 3 end
    return joins > 0 or (not known and files == 0 and #words > 3)
  end
  if first:find("^[%a\x80-\xff][%a\x80-\xff'%-]*$") == nil or typed:find("^[%[%]{}!#=~./%-]") ~= nil then
    return false
  end
  if ELSEWHERE[first] == true or place.file(typed) then return false end
  local asks = bare:sub(-1) == "?"
  if #words > 1 and (BEGINS[first] == true or JOINS[first] == true) then
    if MOVES[first] == true and files == #words - 1 then return false end
    if first == "it" and GIT[words[2]] == true then return false end
    if slip(first, place.names, true) then
      return not option and (joins > 0 or asks or #words > 3)
    end
    -- The shell has no such command, but it would still execute the backticked part of a line such as: explain what
    -- `rm x` does.
    return joins > 0 or asks or BEGINS[first] == true
  end
  if syntax(bare, false) then return false end
  if #words == 1 and ALONE[first] == true then return true end
  if #first < 3 or slip(first, place.names, false) then return false end
  if #words < 3 then
    return files == 0 and (asks or (#first > 3 and (place.replies or joins > 0)))
  end
  return joins > 0 or asks or (files == 0 and #words > 3)
end

return Prompt
