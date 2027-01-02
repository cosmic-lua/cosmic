--- Git's config files, for [`cosmic.git`]: reads them with the files they include, and changes one in place.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local GitGlob = require("internal.cosmic.git_glob")
local GitLock = require("internal.cosmic.git_lock")
local type GitTypes = require("internal.cosmic.git_types")

local NS <const> = Clock.seconds(1)
--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")

--- The modes git uses for a writable file and for a directory or executable, before umask (so under 002 a group
--- shares them).
local FILE_MODE <const> = 0x1b6

local record GitConfig
  --- A config: every value of each `section.key` (or
  --- `section.subsection.key`), in the order read. Section and key
  --- names are lowercased, as git compares them; a subsection keeps its
  --- case.
  type Values = mut {string: mut {string}}

  --- Origin of a config text, used to resolve includes. Holds the file path (relative includes resolve from its
  --- directory), the repository's gitdir and HEAD branch (for `includeIf`), the current include depth, and the total
  --- files included during one open.
  record ConfigSource
    file: string
    gitdir?: string
    branch?: string
    depth: integer
    included: IncludeCount
  end

  --- How many files the includes of one open have read.
  record IncludeCount
    mut files: integer
  end
end

--- Parses a config value: strips quotes, unescapes characters, and removes comments. Matches git's parse_value since
--- 2.46: whitespace outside quotes is kept between words and trimmed at the start and end (before 2.46, git read each
--- whitespace byte as a space).
local function value_of(raw: string): string
  local out: mut {string} = {}
  local quoted = false
  local spaces, length = "", 0
  local function put(s: string)
    if spaces ~= "" and length > 0 then out[#out + 1] = spaces end
    spaces = ""
    out[#out + 1] = s
    length = length + #s
  end
  local i = 1
  while i <= #raw do
    local c = raw:sub(i, i)
    if c == "\"" then
      put("")
      quoted = not quoted
    elseif c == "\\" then
      local n = raw:sub(i + 1, i + 1)
      put(if n == "n" then "\n" elseif n == "t" then "\t" elseif n == "b" then "\b" else n end)
      i = i + 1
    elseif (c == "#" or c == ";") and not quoted then
      break
    elseif c:find("^%s") ~= nil and not quoted then
      spaces = spaces .. c
    else
      put(c)
    end
    i = i + 1
  end
  return table.concat(out)
end

--- Includes deeper than this are refused, as git refuses them.
local MAX_INCLUDE_DEPTH <const> = 10
--- The most files the includes of one open may read. git has no such
--- limit, but ten levels of twenty includes each would read 20^10.
local MAX_INCLUDED_FILES <const> = 1000

--- Splits `text` into logical lines as git reads it. Strips a leading UTF-8 BOM, converts CRLF to LF, and joins lines
--- ending with a backslash inside a value (past `=` and outside a comment). A trailing backslash anywhere else stays
--- so the line is refused.
local function config_lines(text: string): {string}
  if text:sub(1, 3) == "\xEF\xBB\xBF" then text = text:sub(4) end
  text = text:gsub("\r\n", "\n")
  local lines: mut {string} = {}
  local current: mut {string} = {}
  local quoted, comment, value = false, false, false
  local i = 1
  while i <= #text do
    local c = text:sub(i, i)
    if c == "\n" then
      lines[#lines + 1] = table.concat(current)
      current = {}
      quoted, comment, value = false, false, false
    elseif c == "\\" and not comment then
      local n = text:sub(i + 1, i + 1)
      if n == "\n" and value then
        i = i + 1
      elseif n == "\n" then
        current[#current + 1] = c
      else
        current[#current + 1] = c .. n
        i = i + 1
      end
    else
      if c == "\"" and not comment then quoted = not quoted end
      if (c == "#" or c == ";") and not quoted then comment = true end
      if c == "=" and not quoted and not comment then value = true end
      current[#current + 1] = c
    end
    i = i + 1
  end
  lines[#lines + 1] = table.concat(current)
  return lines
end

--- `path` with a leading `~/` read as HOME.
function GitConfig.expand_home(path: string): string
  if path:sub(1, 2) == "~/" then
    local home = Env.get("HOME")
    if home ~= nil then return home .. path:sub(2) end
  end
  return path
end

--- The path of the user's file `name` in git's own configuration directory, nil where the environment names none.
function GitConfig.user_file(name: string): string?
  local xdg, home = Env.get("XDG_CONFIG_HOME"), Env.get("HOME")
  if xdg ~= nil and xdg ~= "" then return xdg .. "/git/" .. name end
  return if home ~= nil then home .. "/.config/git/" .. name else nil end
end

--- Whether the `includeIf` condition `cond` holds for `from`.
local function include_holds(cond: string, from: GitConfig.ConfigSource): boolean
  local kind, pattern = cond:match("^([%w/]+):(.*)$")
  if kind == nil or pattern == nil then return false end
  if kind == "gitdir" or kind == "gitdir/i" then
    local gitdir = from.gitdir
    if gitdir == nil then return false end
    pattern = GitConfig.expand_home(pattern)
    if pattern:sub(1, 2) == "./" then
      pattern = Fs.dirname(from.file) .. pattern:sub(2)
    elseif pattern:sub(1, 1) ~= "/" then
      pattern = "**/" .. pattern
    end
    if pattern:sub(-1) == "/" then pattern = pattern .. "**" end
    return GitGlob.matches(pattern, gitdir, kind == "gitdir/i")
  elseif kind == "onbranch" then
    local branch = from.branch
    if branch == nil then return false end
    if pattern:sub(-1) == "/" then pattern = pattern .. "**" end
    return GitGlob.matches(pattern, branch, false)
  end
  return false
end

--- The most bytes read from a file when opening a repository (a config file or a file that names a directory).
local MOST_CONFIG <const> = 1024 * 1024

--- Reads the file at `path` while opening a repository. Returns nil and a Failure if `path` is not a regular file or
--- exceeds [`MOST_CONFIG`] bytes. Does not block on a FIFO or device that another repository may hold or name.
function GitConfig.opening_text(path: string): (string) | (nil, Failure)
  local fd, _, errno = sys.open(path, sys.O_RDONLY | sys.O_NONBLOCK)
  if fd == nil then return nil, Failure.system(errno, path) end
  local file <close> = Fs.from_fd(fd)
  local st, _, st_errno = sys.fstat(fd)
  if st == nil then return nil, Failure.system(st_errno, path) end
  if st.kind ~= "file" then return refuse("not a regular file", path) end
  local text, trouble = file:read(MOST_CONFIG + 1)
  if text == nil then return nil, trouble end
  if text == false then return "" end
  if #text > MOST_CONFIG then return refuse("larger than 1 MiB", path) end
  return text
end

--- A section header of a config file.
local record ConfigHeader
  --- `name` or `name.subsection`.
  section: string
  --- What follows the header on its line.
  rest: string
end

--- Returns the header at the start of `line`, or nil if there is none. A subsection may hold any character, including
--- "]".
local function config_header(line: string): ConfigHeader?
  local name, at = line:match("^%[%s*([%w%.%-]+)()")
  if name == nil or at == nil then return nil end
  local section = name:lower()
  local quoted = line:match('^%s+"()', at)
  if quoted ~= nil then
    local parts: mut {string} = {}
    at = quoted
    while true do
      local stop = line:find('["\\]', at)
      if stop == nil then return nil end
      parts[#parts + 1] = line:sub(at, stop - 1)
      if line:sub(stop, stop) == '"' then
        at = stop + 1
        break
      end
      parts[#parts + 1] = line:sub(stop + 1, stop + 1)
      at = stop + 2
    end
    section = section .. "." .. table.concat(parts)
  end
  local rest = line:match("^%s*%]%s*()", at)
  if rest == nil then return nil end
  return { section = section, rest = line:sub(rest) }
end

--- Reads the config text `text` into `into`, with the files it
--- includes read in place. Refuses an include deeper than git allows and
--- a line git refuses.
function GitConfig.parse(text: string, into: GitConfig.Values, from: GitConfig.ConfigSource): (true) | (nil, Failure)
  local section = ""
  for number, raw_line in ipairs(config_lines(text)) do
    local bad = Failure.at("git: bad config line, which git refuses too", number, nil, from.file)
    local line = raw_line:gsub("^%s+", "")
    while line:sub(1, 1) == "[" do
      local header = config_header(line)
      if header == nil then return nil, bad end
      section, line = header.section, header.rest
    end
    if line ~= "" and line:sub(1, 1) ~= "#" and line:sub(1, 1) ~= ";" then
      local key, rest = line:match("^(%a[%w%-]*)%s*(.*)$")
      if section == "" or key == nil or rest == nil or not (rest == "" or rest:find("^[=#;]") ~= nil) then
        return nil, bad
      else
        local value = "true"
        if rest:sub(1, 1) == "=" then value = value_of((rest:sub(2):gsub("^%s+", ""))) end
        local name = section .. "." .. key:lower()
        local list = into[name]
        if list == nil then
          into[name] = { value }
        else
          list[#list + 1] = value
        end
        local cond = section:match("^includeif%.(.*)$")
        if key:lower() == "path" and (section == "include" or (cond ~= nil and include_holds(cond, from))) then
          if from.depth >= MAX_INCLUDE_DEPTH then
            return refuse("config includes nest deeper than git allows", from.file)
          end
          local target = GitConfig.expand_home(value)
          if target:sub(1, 1) ~= "/" then target = Fs.dirname(from.file) .. "/" .. target end
          from.included.files = from.included.files + 1
          if from.included.files > MAX_INCLUDED_FILES then
            return refuse("config includes read more than " .. tostring(MAX_INCLUDED_FILES) .. " in all", from.file)
          end
          local included, _ = GitConfig.opening_text(target)
          if included ~= nil then
            local ok, trouble = GitConfig.parse(included, into, {
              file = target, gitdir = from.gitdir, branch = from.branch, depth = from.depth + 1,
              included = from.included })
            if not ok then return nil, trouble end
          end
        end
      end
    end
  end
  return true
end

--- The last value of `name`, or nil.
function GitConfig.get(c: GitConfig.Values, name: string): string?
  local list = c[name]
  if list == nil then return nil end
  return list[#list]
end

--- Rewrites `url` using `url.<base>.<key>` (`insteadof` or `pushinsteadof`) as git does. Replaces the longest
--- matching prefix (an empty value matches every URL) with `<base>`, or returns `url` unchanged if none matches. When
--- two bases match with equal length, the smaller `<base>` wins because the config does not preserve section order as
--- git does.
function GitConfig.rewrite_url(c: GitConfig.Values, url: string, key: string): string
  local best: string? = nil
  local best_base = ""
  local suffix = "." .. key
  for name, values in pairs(c) do
    if name:sub(1, 4) == "url." and name:sub(-#suffix) == suffix and #name > 4 + #suffix then
      local base = name:sub(5, -#suffix - 1)
      for _, prefix in ipairs(values) do
        if url:sub(1, #prefix) == prefix and (best == nil or #prefix > #best or
            (#prefix == #best and base < best_base)) then
          best, best_base = prefix, base
        end
      end
    end
  end
  if best == nil then return url end
  return best_base .. url:sub(#best + 1)
end

--- The first value of `name`, or nil: a remote fetches from its first url.
function GitConfig.first(c: GitConfig.Values, name: string): string?
  local list = c[name]
  if list == nil then return nil end
  return list[1]
end

function GitConfig.bool(c: GitConfig.Values, name: string, default: boolean): boolean
  local v = GitConfig.get(c, name)
  if v == nil then return default end
  v = v:lower()
  if v == "true" or v == "yes" or v == "on" then return true end
  if v == "false" or v == "no" or v == "off" or v == "" then return false end
  local n = math.tointeger(tonumber(v))
  if n ~= nil then return n ~= 0 end
  return default
end

--- Returns `value` quoted as a config file value, or nil if one line cannot hold it.
function GitConfig.quoted(value: string): string?
  if value:find("[%c]") ~= nil then return nil end
  return '"' .. value:gsub('[\\"]', "\\%0") .. '"'
end

--- Returns the config entry for branch `name` following `origin`'s branch of the same name. `name` must pass
--- [`GitNames.valid_ref`], so it holds no control character.
function GitConfig.upstream(name: string): string
  return "[branch " .. GitConfig.quoted(name)! .. "]\n\tremote = origin\n\tmerge = " .. GitConfig.quoted("refs/heads/" .. name)! .. "\n"
end

--- Replaces the config file at `path` with the result of `change`, under its lock and with its mode. `change`
--- receives the file's text ("" if there is no file), with its last line ended. A link stays a link to the changed
--- file.
function GitConfig.change(path: string, change: function(text: string): string): (true) | (nil, Failure)
  local real, _ = Fs.absolute(path)
  local link, _ = sys.lstat(path)
  if real == nil and link ~= nil then return refuse("a link to a file that is not there", path) end
  local file = real or path
  local taken, ltrouble = GitLock.take(file, "")
  if taken == nil then return nil, ltrouble end
  local lock <close> = taken
  local text, trouble = Fs.read(file)
  if text == nil then
    if trouble.errno ~= sys.ENOENT then return nil, trouble end
    text = ""
  end
  if text ~= "" and text:sub(-1) ~= "\n" then text = text .. "\n" end
  local old, _ = sys.stat(file)
  local mode = if old ~= nil then old.mode & 0x1FF else nil end
  local wrote, wtrouble = Fs.write(lock.file, change(text), mode or FILE_MODE)
  if not wrote then return nil, wtrouble end
  local new, _ = sys.lstat(lock.file)
  if mode ~= nil and new ~= nil and (new.mode & 0x1FF) ~= mode then
    local set, _, errno = sys.chmod(lock.file, mode)
    if not set then return nil, Failure.system(errno, lock.file) end
  end
  return lock:commit()
end

--- Returns the user's config file paths in the order git reads them, whether or not each exists.
local function user_config_files(): {string}
  local home = Env.get("HOME")
  local global_file = Env.get("GIT_CONFIG_GLOBAL")
  local files: mut {string} = {}
  for _, file in ipairs(if global_file ~= nil then { global_file } else {
      GitConfig.user_file("config") or "", (home and (home .. "/.gitconfig")) or "" } end) do
    if file ~= "" then files[#files + 1] = file end
  end
  return files
end

--- Reads the user's config for the repository at `gitdir` with HEAD at `branch`, or without a repository if both are
--- nil.
function GitConfig.user_config(included: GitConfig.IncludeCount, gitdir?: string, branch?: string): (GitConfig.Values) | (nil, Failure)
  local config: GitConfig.Values = {}
  for _, file in ipairs(user_config_files()) do
    local text, _ = GitConfig.opening_text(file)
    if text ~= nil then
      local ok, trouble = GitConfig.parse(text, config, { file = file, gitdir = gitdir, branch = branch, depth = 0, included = included })
      if not ok then return nil, trouble end
    end
  end
  return config
end

--- Returns config `text` with `key` in `section` set to `quoted`. Replaces the last line that sets `key`, or appends
--- a new section at the end. Always appends instead of replacing if any line ends with a backslash (line
--- continuation) or if the last setting shares a line with its section header.
function GitConfig.with_setting(text: string, section: string, key: string, quoted: string): string
  local lines: mut {string} = {}
  local within = false
  local at: integer? = nil
  for line in text:gmatch("[^\n]*\n") do
    lines[#lines + 1] = line
    local rest = line
    if line:find("^%s*%[") ~= nil then
      local named, after = line:match("^%s*%[%s*([%w.-]+)%s*%](.*)$")
      within = named ~= nil and named:lower() == section:lower()
      rest = after or ""
    end
    local set = rest:match("^%s*(%a[%w-]*)")
    if within and set ~= nil and set:lower() == key:lower() then
      at = if rest == line then #lines else nil end
    end
  end
  local setting = "\t" .. key .. " = " .. quoted .. "\n"
  if at ~= nil and lines[at] ~= nil and text:find("\\\r?\n") == nil then
    lines[at] = setting
    return table.concat(lines)
  end
  return text .. "[" .. section .. "]\n" .. setting
end

--- Returns the local zone's offset from UTC at `time` (Unix seconds), as git writes it (`+0000`, `-0800`). Uses `TZ`,
--- or the host's /etc/localtime when `TZ` is unset, as git does. Falls back to UTC if `local_zone` of cosmic.time
--- fails, such as for a zone the binary does not carry (where git would read the host's own file). The offset says
--- only where a commit was made, and its time is right either way.
local function local_offset(time: integer): string
  local Time = require("cosmic.time")
  local tz = Env.get("TZ")
  local zone, _ = Time.local_zone({ tz = tz, unset = tz == nil })
  if zone == nil then return "+0000" end
  local seconds = Time.civil(time * NS, zone).offset
  local sign = if seconds < 0 then "-" else "+" end
  seconds = math.abs(seconds)
  return string.format("%s%02d%02d", sign, seconds // 3600, (seconds % 3600) // 60)
end

--- Returns the `"author"` or `"committer"` identity for `role` from the environment or config `c`.
function GitConfig.identity(c: GitConfig.Values, role: string): (GitTypes.Person) | (nil, Failure)
  local upper = role:upper()
  local name = Env.get("GIT_" .. upper .. "_NAME") or GitConfig.get(c, "user.name")
  local email = Env.get("GIT_" .. upper .. "_EMAIL") or GitConfig.get(c, "user.email")
  if name == nil or email == nil or name == "" then
    return refuse("no " .. role .. " identity: run git config --global user.name \"Your Name\" and set user.email the same way")
  end
  local time = Clock.now_ns() // NS
  local tz = local_offset(time)
  local date = Env.get("GIT_" .. upper .. "_DATE")
  if date ~= nil then
    local secs, zone = date:match("^@?(%d+) ([%+%-]%d%d%d%d)$")
    if secs == nil or zone == nil then
      return refuse("GIT_" .. upper .. "_DATE must be \"<seconds> <+zone>\"")
    end
    time = math.tointeger(tonumber(secs)) or time
    tz = zone
  end
  return { name = name, email = email, time = time, tz = tz }
end

return GitConfig
