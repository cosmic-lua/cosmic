--- The rules of `.gitignore` and `.gitattributes` files, for [`cosmic.git`].

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local sys = require("cosmic.sys")
local GitGlob = require("internal.cosmic.git_glob")
local GitFiles = require("internal.cosmic.git_files")

local record GitRules
  --- The most bytes this module reads from an attributes or ignore file. git skips attributes files of 100 MiB (whose
  --- rules take gigabytes) and has no limit for ignore files. Any lookup a larger file could affect is refused instead.
  MAX_RULES: integer

  --- The ignore rules in force in a directory: those of its own file, and those of the directories above it.
  record Ignores
    rules: {IgnoreRule}
    above?: Ignores
    --- Total size in bytes of the files these rules come from.
    size: integer
  end

  --- One attribute a line of a .gitattributes file gives a path.
  record AttrSetting
    name: string
    --- "set" (`text`), "unset" (`-text`), "unspecified" (`!text`) or
    --- "value" (`eol=lf`).
    how: string
    value: string
  end

  --- What an attributes file says.
  record AttrFile
    rules: {AttrRule}
    --- The settings each macro it defines (`[attr]name settings`) stands for.
    macros: {string:{AttrSetting}}
    --- Whether it exceeds [`MAX_RULES`]. When true, nothing of it is stored.
    large: boolean
  end
end

--- Whether the pattern of an ignore or attributes line matches `path` relative to its file's directory. Matches the
--- whole path when `anchored` is true, and otherwise only the final name. As in git, an anchored pattern's literal
--- prefix before its first special character is compared directly, and only the remainder runs as a glob. This puts
--- the `**` of `a**/x` at the start of the glob, so it spans directories.
local function rule_matches(pattern: string, anchored: boolean, path: string, fold: boolean): boolean
  if not anchored then return GitGlob.matches(pattern, path:match("[^/]*$") or path, fold) end
  local plain = pattern:match("^[^*?%[\\]*") or ""
  local start = path:sub(1, #plain)
  if start ~= plain and not (fold and start:lower() == plain:lower()) then return false end
  if #plain == #pattern then return #path == #plain end
  return GitGlob.matches(pattern:sub(#plain + 1), path:sub(#plain + 1), fold)
end

GitRules.MAX_RULES = 1 << 20

--- One line of an ignore file.
local record IgnoreRule
  pattern: string
  --- A `!` line: it puts back what an earlier line excluded.
  negate: boolean
  --- A line that ended in `/`: it matches only directories.
  dir_only: boolean
  --- A line with a `/` before its end: matched against the path from
  --- `base`, not against the last part alone.
  anchored: boolean
  --- The directory of the file that holds it, from the top of the
  --- worktree: `""` or `src/lib/`.
  base: string
end

--- Appends the rules from `text` for paths under `base` to `into`.
local function parse_ignore(text: string, base: string, into: mut {IgnoreRule})
  if text:sub(1, 3) == "\xEF\xBB\xBF" then text = text:sub(4) end
  for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
    local line = raw:gsub("\r$", "")
    -- Strip trailing spaces, except the first if an unescaped backslash quotes it.
    local stop = #line
    while line:byte(stop) == 0x20 do stop = stop - 1 end
    if stop < #line then
      local slashes = 0
      while line:byte(stop - slashes) == 0x5C do slashes = slashes + 1 end
      line = line:sub(1, stop + slashes % 2)
    end
    if line ~= "" and line:sub(1, 1) ~= "#" then
      local negate = false
      if line:sub(1, 1) == "!" then
        negate = true
        line = line:sub(2)
      end
      local dir_only = false
      if line:sub(-1) == "/" then
        dir_only = true
        line = line:sub(1, -2)
      end
      local anchored = line:find("/", 1, true) ~= nil
      if line:sub(1, 1) == "/" then line = line:sub(2) end
      if line ~= "" then
        into[#into + 1] = { pattern = line, negate = negate, dir_only = dir_only, anchored = anchored, base = base }
      end
    end
  end
end

--- Returns whether `ignores` exclude `path` (from the top of the worktree). The last matching rule decides, checking
--- the nearest file first.
function GitRules.is_ignored(ignores: GitRules.Ignores, path: string, is_dir: boolean, fold: boolean): boolean
  local at: GitRules.Ignores? = ignores
  while at ~= nil do
    local rules = at.rules
    for i = #rules, 1, -1 do
      local r = rules[i]!
      if (is_dir or not r.dir_only) and path:sub(1, #r.base) == r.base then
        local rel = path:sub(#r.base + 1)
        if rule_matches(r.pattern, r.anchored, rel, fold) then return not r.negate end
      end
    end
    at = at.above
  end
  return false
end

--- One line of an attributes file: what it gives the paths its pattern
--- matches.
local record AttrRule
  pattern: string
  anchored: boolean
  --- The directory of the file that holds it, from the top of the worktree.
  base: string
  settings: {GitRules.AttrSetting}
end

--- The macro git defines itself.
local BINARY <const>: {GitRules.AttrSetting} = {
  { name = "diff", how = "unset", value = "" }, { name = "merge", how = "unset", value = "" },
  { name = "text", how = "unset", value = "" },
}

--- Returns the settings parsed from `words`, the part of the line after its pattern. A macro is kept as a setting
--- under its own name.
local function attr_settings(words: {string}): {GitRules.AttrSetting}
  local out: mut {GitRules.AttrSetting} = {}
  for _, word in ipairs(words) do
    local how, name, value = "set", word, ""
    if word:sub(1, 1) == "-" then
      how, name = "unset", word:sub(2)
    elseif word:sub(1, 1) == "!" then
      how, name = "unspecified", word:sub(2)
    else
      local n, v = word:match("^([^=]+)=(.*)$")
      if n ~= nil and v ~= nil then how, name, value = "value", n, v end
    end
    out[#out + 1] = { name = name, how = how, value = value }
  end
  return out
end

--- Parses an attributes file's `text` for paths under `base`; nil means the file does not exist. Macros are defined
--- only when `base` is empty. As in git, lines of 2048 bytes or more and patterns git refuses (ending in `/` or
--- negated) are skipped.
function GitRules.parse_attributes(text: string?, base: string): GitRules.AttrFile
  local rules: mut {AttrRule} = {}
  local macros: mut {string:{GitRules.AttrSetting}} = {}
  if text == nil then return { rules = rules, macros = macros, large = false } end
  if #text > GitRules.MAX_RULES then return { rules = rules, macros = macros, large = true } end
  if text:sub(1, 3) == "\xEF\xBB\xBF" then text = text:sub(4) end
  for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
    local line = raw:gsub("\r$", "")
    if #line >= 2048 then continue end
    line = line:gsub("^%s+", "")
    if line ~= "" and line:sub(1, 1) ~= "#" then
      local pattern, rest = line:match("^(%S+)%s*(.*)$")
      if pattern == nil then
        pattern = line
        rest = ""
      end
      if pattern:sub(1, 1) == '"' then
        local quoted, tail = line:match('^"([^"\\]*)"%s*(.*)$')
        pattern, rest = quoted, tail
      end
      local words: mut {string} = {}
      for word in (rest or ""):gmatch("%S+") do
        words[#words + 1] = word
      end
      if pattern ~= nil and #pattern > 6 and pattern:sub(1, 6) == "[attr]" then
        if base == "" then macros[pattern:sub(7)] = attr_settings(words) end
      elseif pattern ~= nil and pattern:sub(-1) ~= "/" and pattern:sub(1, 1) ~= "!" and #words > 0 then
        local anchored = pattern:find("/", 1, true) ~= nil
        if pattern:sub(1, 1) == "/" then pattern = pattern:sub(2) end
        local settings = attr_settings(words)
        rules[#rules + 1] = { pattern = pattern, anchored = anchored, base = base, settings = settings }
      end
    end
  end
  return { rules = rules, macros = macros, large = false }
end

--- Returns the attribute settings that `files` (lowest rank first) give `path`. For each attribute, the last matching
--- line that names it decides. A macro expands using its highest-rank definition, without overriding attributes set
--- by a later line. Each name is settled once, as in git, so macros that name each other take no more time than their
--- own words. Returns nil and a Failure if `deadline` passes.
function GitRules.attr_values(files: {GitRules.AttrFile}, path: string, fold: boolean,
                              deadline?: integer): ({string:GitRules.AttrSetting}) | (nil, Failure)
  local found: mut {string:GitRules.AttrSetting} = {}
  local function macro(name: string): {GitRules.AttrSetting}?
    for i = #files, 1, -1 do
      local own = files[i]!.macros[name]
      if own ~= nil then return own end
    end
    return if name == "binary" then BINARY else nil end
  end
  local function settle(settings: {GitRules.AttrSetting})
    -- The last is settled first, and what a macro stands for right after it.
    local waiting: mut {GitRules.AttrSetting} = table.move(settings, 1, #settings, 1, {})
    while #waiting > 0 do
      local setting = table.remove(waiting)!
      if found[setting.name] == nil then
        found[setting.name] = setting
        local inner = if setting.how == "set" then macro(setting.name) else nil end
        if inner ~= nil then table.move(inner, 1, #inner, #waiting + 1, waiting) end
      end
    end
  end
  for i = #files, 1, -1 do
    local rules = files[i]!.rules
    for k = #rules, 1, -1 do
      if deadline ~= nil and Clock.monotonic_ns() >= deadline then
        return nil, Failure.timeout("git: timed out", path)
      end
      local r = rules[k]!
      if path:sub(1, #r.base) == r.base then
        local rel = path:sub(#r.base + 1)
        if rule_matches(r.pattern, r.anchored, rel, fold) then settle(r.settings) end
      end
    end
  end
  return found
end

--- Returns `above` extended with the ignore rules from `text` (from `file`) for paths under `base`. Fails if the
--- combined ignore files exceed [`GitRules.MAX_RULES`].
function GitRules.more_ignores(above: GitRules.Ignores, text: string, base: string, file: string): (GitRules.Ignores) | (nil, Failure)
  local size = above.size + #text
  if size > GitRules.MAX_RULES then
    return nil, Failure.new("git: with this ignore file, ignore files for one directory exceed 1 MiB, the most " ..
        "this module reads", file)
  end
  local rules: mut {IgnoreRule} = {}
  parse_ignore(text, base, rules)
  return { rules = rules, above = above, size = size }
end

--- Returns `above` extended with the .gitignore rules of `dir` (`""`, `src/`) in worktree `top`.
function GitRules.ignores_of(top: string, dir: string, above: GitRules.Ignores): (GitRules.Ignores) | (nil, Failure)
  local name = dir .. ".gitignore"
  -- git reads no .gitignore that is a symbolic link (O_NOFOLLOW): its text would come from outside the tree.
  local st, _ = sys.lstat(top .. "/" .. name)
  if st == nil or st.kind ~= "file" then return above end
  local text, _ = GitFiles.read_beneath(top, name, GitRules.MAX_RULES + 1)
  if text == nil then return above end
  return GitRules.more_ignores(above, text, dir, name)
end

return GitRules
