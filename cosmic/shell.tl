--- What `find`, `grep -n`, `sed -n 'A,Bp'` and `sort -V` do, as calls that return values: a convenience on the core
--- library, which holds the rest. No program runs, so a call needs no `x` grant, no fork and no parse of a command's
--- output:
---
---     local Shell = require("cosmic.shell")
---     local files = assert(Shell.find(".", ".tl"))
---     for _, hit in ipairs(assert(Shell.grep("TODO", files, { syntax = "plain" }))) do
---       print(hit.path .. ":" .. tostring(hit.line) .. ": " .. hit.text)
---     end
---
--- [`Shell.grep`] takes a Lua pattern ([`string.find`]), not a regular expression, unless `syntax` says otherwise. A
--- call that reads a file returns nil and a [`cosmic.failure`] where that fails; what it is given in a wrong shape (a
--- malformed pattern) is a failure too, so a caller tells the user rather than ending.
---
--- What one call of the core library does is there, not here: `cat` is [`Fs.read`], `test -e` is [`Fs.status`]'s
--- `exists`, `>` is [`Fs.write`], `sed -i` is [`Fs.read`], [`string.gsub`] or [`Regex.Pattern:replace`], and
--- [`Fs.write`], `sort` is [`table.sort`], `sqlite3` is [`Sqlite.open`] and `sha256sum` is [`Hash.hex_file`].
---
--- The calls hold no policy of their own: what a caller may read, write
--- or reach is its sandbox's to say ([`cosmic.sandbox`]).

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Regex = require("cosmic.regex")
local raw = require("internal.cosmic.text")

local record Shell
  --- How [`Shell.grep`] reads a pattern: `"lua"`, a Lua pattern ([`string.find`]); `"plain"`, text
  --- as it is, as `grep -F` does; `"regex"`, a regular expression of [`cosmic.regex`], as `grep -E` does.
  enum Syntax
    "lua"
    "plain"
    "regex"
  end

  --- What [`Shell.grep`] takes past its pattern and files.
  record GrepOptions
    --- How the pattern is read; `"lua"` where not given.
    syntax?: Shell.Syntax
    --- How many lines before and after each hit it gives too, as `grep -C` does; none where not given.
    context?: integer
  end

  --- A line [`Shell.grep`] found.
  record Hit
    --- The file, as the list given named it.
    path: string
    --- Its number, from 1.
    line: integer
    --- The line, without its newline (or a `\r` before one).
    text: string
    --- The lines just before it, as many as the context asked for and the file holds, first to last; none without
    --- context.
    before: {string}
    --- The lines just after it, as `before` holds those before.
    after: {string}
  end
end

--- Every regular file under `dir`, at any depth, as the command
--- `find` lists the files (`path` alone where `dir` is `"."`), sorted; only those
--- whose names end with `suffix` where given (`".tl"`).
function Shell.find(dir: string, suffix?: string): (mut {string}) | (nil, Failure)
  local found, why = Fs.walk(dir)
  if found == nil then return nil, why end
  local base = dir:gsub("/+$", "")
  local out: mut {string} = {}
  for _, path in ipairs(found) do
    if suffix == nil or suffix == "" or path:sub(-#suffix) == suffix then
      out[#out + 1] = if dir == "." then path elseif base == "" then "/" .. path else base .. "/" .. path end
    end
  end
  return out
end

--- The lines of `text`, each without its newline: a last line with no
--- newline is one too, and none follows a last newline. A `\r` before a
--- newline stays.
function Shell.split(text: string): mut {string}
  -- In C: a split in Lua took 5 ms a MiB, as long as wc -l takes to start and count.
  return raw.lines(text, false)
end

--- `line` without a `\r` at its end.
local function bare(line: string): string
  if line:byte(-1) == 13 then return line:sub(1, -2) end
  return line
end

--- The lines of the file `path`, without their newlines (or a `\r`
--- before one), as a loop of `IFS= read -r line` reads them: a last line with no
--- newline is one too. Only lines `first` to `last`, counted from 1, where given, as `sed -n 'FIRST,LASTp'`
--- prints them: none past the file's end. Unlike sed, a `first` below 1 or a `last` below `first` is a failure.
function Shell.lines(path: string, first?: integer, last?: integer): (mut {string}) | (nil, Failure)
  if first ~= nil and first < 1 then
    return nil, Failure.new("lines: first is " .. tostring(first) .. "; give 1 or more")
  end
  if last ~= nil and last < (first or 1) then
    return nil, Failure.new("lines: last is " .. tostring(last) .. ", before first (" .. tostring(first or 1) .. ")")
  end
  local text, why = Fs.read(path)
  if text == nil then return nil, why end
  local all = raw.lines(text, true)
  if first == nil and last == nil then return all end
  local out: mut {string} = {}
  for i = first or 1, math.min(last or #all, #all) do
    out[#out + 1] = all[i]!
  end
  return out
end

--- The lines of `text`, from the file `path`, that hold `needle`, plain text with no newline or `\r`, added to `out`:
--- one search of the whole text, as grep -F makes, not one a line, and the newlines between counted in C.
local function plain_hits(path: string, text: string, needle: string, out: mut {Shell.Hit})
  local line, start, from = 1, 1, 1
  local at = text:find(needle, 1, true)
  while at ~= nil do
    local passed, last = raw.newlines(text, from, at - 1)
    line = line + passed
    if last > 0 then start = last + 1 end
    local stop = (text:find("\n", at, true) or (#text + 1)) - 1
    local held = bare(text:sub(start, stop))
    out[#out + 1] = { path = path, line = line, text = held, before = {}, after = {} }
    line, start, from = line + 1, stop + 2, stop + 2
    at = text:find(needle, from, true)
  end
end

--- The lines of `lines` from `first` to `last`, where the file holds them.
local function span(lines: {string}, first: integer, last: integer): {string}
  local out: mut {string} = {}
  for i = math.max(first, 1), math.min(last, #lines) do
    out[#out + 1] = lines[i]!
  end
  return out
end

--- Each line of the files `paths` that holds `pattern`, as `grep -n` finds them: in the order of `paths`, then of
--- lines. The pattern is a Lua pattern, or as `opts.syntax` says: plain text, or a regular expression of
--- [`cosmic.regex`]. With `opts.context`, each hit holds that many lines before and after it, as `grep -C` gives
--- them. A malformed pattern is a failure.
---
---     for _, hit in ipairs(assert(Shell.grep("fn%(", files))) do print(hit.path, hit.line) end
---     local hits = assert(Shell.grep("TODO|FIXME", files, { syntax = "regex", context = 2 }))
function Shell.grep(pattern: string, paths: {string}, opts?: Shell.GrepOptions): (mut {Shell.Hit}) | (nil, Failure)
  local syntax: Shell.Syntax = "lua"
  local context = 0
  if opts ~= nil then
    syntax = opts.syntax or "lua"
    context = opts.context or 0
  end
  if context < 0 then
    return nil, Failure.new("grep: context is " .. tostring(context) .. "; give 0 or more")
  end
  local compiled: Regex.Pattern? = nil
  if syntax == "regex" then
    local made, why = Regex.compile(pattern)
    if made == nil then return nil, why end
    compiled = made
  end
  local exact = syntax == "plain"
  -- Where the pattern reads no line's ends (no ^, $, \A, \z or \Z; for Lua, no ^, $ or %f), a match in a line
  -- is one in the whole text at the same place: a file whose text has none has no hit, and one test says so. A Lua
  -- search backtracks, so a pattern whose items can match a newline (`.`, `%s`, `%c`, a complement such as `%S` or
  -- `[^x]`) would scan to the end of the text from each start, where the lines stop it: those test line by line.
  local local_lines = if compiled ~= nil
    then pattern:find("[%^%$]") == nil and pattern:find("\\[AzZ]") == nil
    else exact or (pattern:find("[%^%$%.\n]") == nil and pattern:find("%%[fsc%u]") == nil)
    end
  local function holds(text: string): boolean
    if compiled ~= nil then return compiled:test(text) end
    -- A malformed Lua pattern raises: the lines' guard below reports it.
    local ok, found = pcall(function(): boolean return text:find(pattern, 1, exact) ~= nil end)
    return not ok or found == true
  end
  local out: mut {Shell.Hit} = {}
  for _, path in ipairs(paths) do
    local text, why = Fs.read(path)
    if text == nil then return nil, why end
    if exact and context == 0 and pattern ~= "" and pattern:find("[\r\n]") == nil then
      plain_hits(path, text, pattern, out)
    elseif local_lines and not holds(text) then
      -- No line of a file holds what the whole of it lacks: nothing to cut into lines.
    else
      local lines = raw.lines(text, true)
      -- A malformed Lua pattern raises in find, once a line reaches the part that is malformed: one guard a file.
      local ok, trouble = pcall(function()
        for i, held in ipairs(lines) do
          local hit = if compiled ~= nil then compiled:test(held) else held:find(pattern, 1, exact) ~= nil end
          if hit then
            local before, after = span(lines, i - context, i - 1), span(lines, i + 1, i + context)
            out[#out + 1] = { path = path, line = i, text = held, before = before, after = after }
          end
        end
      end)
      if not ok then return nil, Failure.new(pattern .. ": " .. tostring(trouble)) end
    end
  end
  return out
end

--- Whether `a` comes before `b` as `sort -V` orders them: each run of digits compares as the number it writes
--- (`x.tl:56` before `x.tl:1082`, `v9` before `v10`), the rest by bytes; ties by the whole text.
local function version_less(a: string, b: string): boolean
  local i, j = 1, 1
  while i <= #a and j <= #b do
    local da, ea = a:find("^%d+", i)
    local db, eb = b:find("^%d+", j)
    if da ~= nil and ea ~= nil and db ~= nil and eb ~= nil then
      local na = a:sub(da, ea):match("^0*(%d-)$") or ""
      local nb = b:sub(db, eb):match("^0*(%d-)$") or ""
      if #na ~= #nb then return #na < #nb end
      if na ~= nb then return na < nb end
      i, j = ea + 1, eb + 1
    else
      local ca, cb = a:sub(i, i), b:sub(j, j)
      if ca ~= cb then
        -- A digit run against another byte: the byte order of the two bytes still decides.
        return ca < cb
      end
      i, j = i + 1, j + 1
    end
  end
  if (#a - i) ~= (#b - j) then return (#a - i) < (#b - j) end
  return a < b
end

--- A sorted copy of `list` as `sort -V` orders it: a run of digits compares as its number, so `path:line` texts
--- come in the order of their lines (`a.tl:9` before `a.tl:10`), where [`table.sort`] puts `a.tl:10` first. By the
--- key `by` gives each item where given; ties by the whole item.
function Shell.version_sort(list: {string}, by?: function(string): string): mut {string}
  local out: mut {string} = {}
  for _, v in ipairs(list) do
    out[#out + 1] = v
  end
  local keys: mut {string: string} = {}
  if by ~= nil then
    for _, v in ipairs(out) do
      keys[v] = by(v)
    end
  end
  table.sort(out, function(a: string, b: string): boolean
    local ka, kb = keys[a] or a, keys[b] or b
    if ka ~= kb then return version_less(ka, kb) end
    return a < b
  end)
  return out
end

return Shell
