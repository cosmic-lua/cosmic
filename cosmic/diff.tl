--- Line diffs of two texts, as hunks and as unified diff text, patches read and applied, and three-way merge.
---
---     local hunks = Diff.lines("a\nb\nc\n", "a\nB\nc\n")
---     -- one hunk: -1,3 +1,3, lines " a", "-b", "+B", " c"
---     local text = Diff.unified(hunks, { old_name = "a/f.txt", new_name = "b/f.txt" })
---     -- "--- a/f.txt\n+++ b/f.txt\n@@ -1,3 +1,3 @@\n a\n-b\n+B\n c\n"
---
--- The edit script is a shortest one (Myers, in linear space) unless the texts share too little to find it quickly.
--- After `opts.cost` passes (200 by default), a part of the work is split at the furthest point reached, as GNU diff
--- and git's xdiff do. That keeps unrelated texts of 20,000 mostly distinct lines to about 100 milliseconds, at the
--- cost of a few percent more changed lines than the shortest script.
---
--- A line is its bytes up to and including `\n`. A last line with no `\n` differs from the same line with one, and is
--- shown as `\ No newline at end of file`. A `\r` is part of a line.

local Failure = require("cosmic.failure")

local record Diff
  --- What a line of a hunk does.
  enum Op
    --- A line both texts hold.
    "context"
    --- A line only the new text holds.
    "add"
    --- A line only the old text holds.
    "del"
  end

  --- One line of a hunk.
  record Line
    --- What the line does.
    op: Op
    --- The line's bytes without its `\n`.
    text: string
    --- True for the last line of a text that does not end in `\n`.
    no_newline?: boolean
  end

  --- A run of changes with the lines around them. `old_start` and `new_start` count from 1. When a hunk holds no old
  --- (or new) lines, that start is the line before the hunk, as unified diff writes it.
  record Hunk
    --- The first old line the hunk covers.
    old_start: integer
    --- How many old lines it covers: its context and deleted lines.
    old_count: integer
    --- The first new line the hunk covers.
    new_start: integer
    --- How many new lines it covers: its context and added lines.
    new_count: integer
    --- Its lines in order.
    lines: {Line}
  end

  --- What [`Diff.lines`] takes.
  record Options
    --- Context lines around each change, 3 unless given. A hunk is split where more than twice this many lines
    --- stay the same.
    context?: integer
    --- Passes of the search before a part is split at the furthest point reached, 200 unless given. A larger
    --- number is nearer the shortest script and slower on texts that share little.
    cost?: integer
  end

  --- What [`Diff.unified`] takes.
  record Names
    --- The name after `---`, `a` unless given.
    old_name?: string
    --- The name after `+++`, `b` unless given.
    new_name?: string
  end
  --- How a file changes, as the patch names it.
  enum Kind
    --- The file is in place before and after.
    "modify"
    --- The file is new: the old side is `/dev/null`.
    "create"
    --- The file is deleted: the new side is `/dev/null`.
    "delete"
    --- The file moves, with or without edits (git's `rename from` and `rename to`).
    "rename"
    --- The file is copied, with or without edits (git's `copy from` and `copy to`).
    "copy"
  end

  --- The changes a patch makes to one path, as [`Diff.parse`] gives them.
  record Entry
    --- How the file changes.
    kind: Kind
    --- The name before, nil for a new file.
    old_name?: string
    --- The name after, nil for a deleted file.
    new_name?: string
    --- The mode before, as written (`100644`), when the patch gives one.
    old_mode?: string
    --- The mode after, as written, when the patch gives one.
    new_mode?: string
    --- The hunks, none for a pure rename or mode change.
    hunks: {Hunk}
  end

  --- What [`Diff.parse`] takes.
  record ParseOptions
    --- Leading path components to drop from each name, as `patch -p` does: 1 turns `a/f.txt` into `f.txt`. 0
    --- unless given.
    strip?: integer
  end

  --- What [`Diff.apply`] takes.
  record ApplyOptions
    --- Context lines at each end of a hunk that may differ, 0 unless given. At most 2, as in GNU patch.
    fuzz?: integer
    --- Undo the hunks instead of applying them.
    reverse?: boolean
  end

  --- A hunk [`Diff.apply`] placed.
  record Placed
    --- Which hunk, from 1.
    index: integer
    --- How many lines from where its header says it sits: positive is later in the text.
    offset: integer
    --- Context lines ignored at each end to match, 0 for an exact match.
    fuzz: integer
  end

  --- A hunk [`Diff.apply`] could not place.
  record Reject
    --- Which hunk, from 1.
    index: integer
    --- The hunk, as given (before any reversal).
    hunk: Hunk
    --- Why, in words.
    message: string
  end

  --- What [`Diff.apply`] returns.
  record Applied
    --- The new text, nil when any hunk was rejected: a file changes whole or not at all.
    text?: string
    --- The hunks it placed, in order.
    placed: {Placed}
    --- The hunks it could not place, in order.
    rejects: {Reject}
  end

  --- What [`Diff.merge`] returns.
  record Merged
    --- The merged text. A conflict is written between `<<<<<<<`, `=======` and `>>>>>>>` lines, as `diff3 -m` does.
    text: string
    --- How many conflicts the text holds; 0 is a clean merge.
    conflicts: integer
  end
end

--- A hunk being built.
local record Open
  mut old_start: integer
  mut old_count: integer
  mut new_start: integer
  mut new_count: integer
  lines: mut {Diff.Line}
end

--- A file being read by [`Diff.parse`].
local record Draft
  mut kind: Diff.Kind
  mut old_name: string?
  mut new_name: string?
  mut old_mode: string?
  mut new_mode: string?
  hunks: mut {Diff.Hunk}
end

local DEFAULT_CONTEXT <const> = 3
local DEFAULT_COST <const> = 200

--- Returns `text` as lines with their `\n` kept, and whether the last line has none.
local function split(text: string): ({string}, boolean)
  local out: mut {string} = {}
  local at = 1
  local n = #text
  while at <= n do
    local stop = text:find("\n", at, true)
    if stop == nil then
      out[#out + 1] = text:sub(at)
      return out, true
    end
    out[#out + 1] = text:sub(at, stop)
    at = stop + 1
  end
  return out, false
end

--- Assigns an integer to each line of `a` and `b`, equal for equal lines.
local function numbered(a: {string}, b: {string}): ({integer}, {integer})
  local seen: mut {string: integer} = {}
  local next_id = 0
  local function id(line: string): integer
    local known = seen[line]
    if known ~= nil then return known end
    next_id = next_id + 1
    seen[line] = next_id
    return next_id
  end
  local x: mut {integer} = {}
  local y: mut {integer} = {}
  for i, line in ipairs(a) do
    x[i] = id(line)
  end
  for j, line in ipairs(b) do
    y[j] = id(line)
  end
  return x, y
end

--- Marks lines removed from `x` in `removed` and lines added in `y` in `added`. Uses a work list instead of recursion
--- so badly split texts cannot exhaust the stack.
local function mark(x: {integer}, y: {integer}, cost: integer, removed: mut {integer: boolean},
                    added: mut {integer: boolean})
  local forward: mut {integer: integer} = {}
  local backward: mut {integer: integer} = {}
  for i = 1, #x + #y + 3 do
    forward[i] = 0
    backward[i] = 0
  end
  local parts: mut {{integer}} = { { 0, #x, 0, #y } }
  while #parts > 0 do
    local part = assert(table.remove(parts))
    local a0, a1, b0, b1 = part[1] or 0, part[2] or 0, part[3] or 0, part[4] or 0
    while a0 < a1 and b0 < b1 and x[a0 + 1] == y[b0 + 1] do
      a0, b0 = a0 + 1, b0 + 1
    end
    while a0 < a1 and b0 < b1 and x[a1] == y[b1] do
      a1, b1 = a1 - 1, b1 - 1
    end
    if a0 == a1 then
      for j = b0 + 1, b1 do
        added[j] = true
      end
    elseif b0 == b1 then
      for i = a0 + 1, a1 do
        removed[i] = true
      end
    else
      local n, m = a1 - a0, b1 - b0
      local delta = n - m
      local odd = delta % 2 ~= 0
      local reach = (n + m + 1) // 2
      local off = reach + 2
      forward[off + 1] = 0
      backward[off + 1] = 0
      local px, py = -1, -1
      local d = 0
      while d <= reach and px < 0 do
        if d > cost then
          -- Give up on the shortest script: split at the furthest point the forward search reached.
          local best = -1
          for k = -(d - 1), d - 1, 2 do
            local fx = forward[off + k] or 0
            if fx + (fx - k) > best and fx <= n and fx - k <= m and fx - k >= 0 then
              best = fx + (fx - k)
              px, py = fx, fx - k
            end
          end
          if px < 0 then px, py = 0, 0 end
          break
        end
        for k = -d, d, 2 do
          local fx: integer
          if k == -d or (k ~= d and (forward[off + k - 1] or 0) < (forward[off + k + 1] or 0)) then
            fx = forward[off + k + 1] or 0
          else
            fx = (forward[off + k - 1] or 0) + 1
          end
          local fy = fx - k
          local sx, sy = fx, fy
          while fx < n and fy < m and x[a0 + fx + 1] == y[b0 + fy + 1] do
            fx, fy = fx + 1, fy + 1
          end
          forward[off + k] = fx
          if odd then
            local rk = delta - k
            if rk >= -(d - 1) and rk <= d - 1 and (backward[off + rk] or 0) + fx >= n then
              px, py = sx, sy
              break
            end
          end
        end
        if px < 0 then
          for k = -d, d, 2 do
            local bx: integer
            if k == -d or (k ~= d and (backward[off + k - 1] or 0) < (backward[off + k + 1] or 0)) then
              bx = backward[off + k + 1] or 0
            else
              bx = (backward[off + k - 1] or 0) + 1
            end
            local by = bx - k
            while bx < n and by < m and x[a1 - bx] == y[b1 - by] do
              bx, by = bx + 1, by + 1
            end
            backward[off + k] = bx
            if not odd then
              local fk = delta - k
              if fk >= -d and fk <= d and (forward[off + fk] or 0) + bx >= n then
                px, py = n - bx, m - by
                break
              end
            end
          end
        end
        d = d + 1
      end
      if (px <= 0 and py <= 0) or (px >= n and py >= m) or px < 0 then
        -- No split that makes both halves smaller: the part is all change.
        for i = a0 + 1, a1 do
          removed[i] = true
        end
        for j = b0 + 1, b1 do
          added[j] = true
        end
      else
        parts[#parts + 1] = { a0, a0 + px, b0, b0 + py }
        parts[#parts + 1] = { a0 + px, a1, b0 + py, b1 }
      end
    end
  end
end

--- Returns the hunks that turn `old` into `new`, empty when they are equal. `opts` is [`Diff.Options`].
---
---     local hunks = Diff.lines("one\ntwo\n", "one\n2\n")
---     -- hunks[1].lines: " one", "-two", "+2"
---
--- `opts`: context lines and search cost. Returns the hunks in order of position.
function Diff.lines(old: string, new: string, opts?: Diff.Options): {Diff.Hunk}
  local context = (opts and opts.context) or DEFAULT_CONTEXT
  local cost = (opts and opts.cost) or DEFAULT_COST
  if context < 0 then error("diff: context is " .. tostring(context) .. ", below 0", 2) end
  if cost < 1 then error("diff: cost is " .. tostring(cost) .. ", below 1", 2) end
  local hunks: mut {Diff.Hunk} = {}
  if old == new then return hunks end
  local a, a_open = split(old)
  local b, b_open = split(new)
  -- More context than there are lines is the same as all of them, and `2 * context` cannot overflow.
  context = math.min(context, #a + #b)
  -- Lines keep their `\n`, so a last line with none differs from the same line with one.
  local x, y = numbered(a, b)
  -- A line missing from the other text is always a change, so search only lines present in both texts.
  local in_x: mut {integer: boolean} = {}
  local in_y: mut {integer: boolean} = {}
  for _, v in ipairs(x) do
    in_x[v] = true
  end
  for _, v in ipairs(y) do
    in_y[v] = true
  end
  local kept_x: mut {integer} = {}
  local at_x: mut {integer} = {}
  local removed: mut {integer: boolean} = {}
  for k, v in ipairs(x) do
    if in_y[v] == true then
      kept_x[#kept_x + 1] = v
      at_x[#at_x + 1] = k
    else
      removed[k] = true
    end
  end
  local kept_y: mut {integer} = {}
  local at_y: mut {integer} = {}
  local added: mut {integer: boolean} = {}
  for k, v in ipairs(y) do
    if in_x[v] == true then
      kept_y[#kept_y + 1] = v
      at_y[#at_y + 1] = k
    else
      added[k] = true
    end
  end
  local small_removed: mut {integer: boolean} = {}
  local small_added: mut {integer: boolean} = {}
  mark(kept_x, kept_y, cost, small_removed, small_added)
  for k, _ in pairs(small_removed) do
    removed[assert(at_x[k])] = true
  end
  for k, _ in pairs(small_added) do
    added[assert(at_y[k])] = true
  end
  -- Walk both texts in step: `i` and `j` are the next old and new line, `pending` the context seen since the
  -- last change.
  local i, j = 1, 1
  local current: Open? = nil
  local pending = 0
  local function line(op: Diff.Op, text: string, open: boolean): Diff.Line
    local piece = if open then text else text:sub(1, #text - 1) end
    return { op = op, text = piece, no_newline = if open then true else nil end }
  end
  local function take(h: Open, from: integer, upto: integer)
    for k = from, upto do
      local at = i - pending + k - 1
      local l = line("context", assert(a[at]), a_open and at == #a)
      h.lines[#h.lines + 1] = l
      h.old_count = h.old_count + 1
      h.new_count = h.new_count + 1
    end
  end
  local function close(h: Open)
    local old_start = if h.old_count == 0 then h.old_start - 1 else h.old_start end
    local new_start = if h.new_count == 0 then h.new_start - 1 else h.new_start end
    hunks[#hunks + 1] = { old_start = old_start, old_count = h.old_count, new_start = new_start,
      new_count = h.new_count, lines = h.lines }
  end
  -- Returns the hunk a change at `(i, j)` joins: the open one when at most twice `context` lines separate them, or a
  -- new one starting with the last `context` lines seen.
  local function changing(): Open
    local h = current
    if h ~= nil and pending <= 2 * context then
      take(h, 1, pending)
      pending = 0
      return h
    end
    if h ~= nil then
      take(h, 1, context)
      close(h)
    end
    local lead = math.min(pending, context)
    local opened: Open = { old_start = i - lead, old_count = 0, new_start = j - lead, new_count = 0, lines = {} }
    take(opened, pending - lead + 1, pending)
    current = opened
    pending = 0
    return opened
  end
  while i <= #a or j <= #b do
    if i <= #a and removed[i] == true then
      local h = changing()
      local l = line("del", assert(a[i]), a_open and i == #a)
      h.lines[#h.lines + 1] = l
      h.old_count = h.old_count + 1
      i = i + 1
    elseif j <= #b and added[j] == true then
      local h = changing()
      local l = line("add", assert(b[j]), b_open and j == #b)
      h.lines[#h.lines + 1] = l
      h.new_count = h.new_count + 1
      j = j + 1
    else
      pending = pending + 1
      i, j = i + 1, j + 1
    end
  end
  local last = current
  if last ~= nil then
    take(last, 1, math.min(pending, context))
    close(last)
  end
  return hunks
end

--- Formats a hunk header range: `start`, followed by `,count` unless `count` is 1.
local function range(start: integer, count: integer): string
  if count == 1 then return tostring(start) end
  return tostring(start) .. "," .. tostring(count)
end

--- Returns `hunks` as unified diff text: the `---` and `+++` lines, then each hunk under its `@@` header. Returns the
--- empty string when `hunks` is empty. `names` is [`Diff.Names`].
---
---     local text = Diff.unified(Diff.lines("a\n", "b\n"))
---     -- "--- a\n+++ b\n@@ -1 +1 @@\n-a\n+b\n"
function Diff.unified(hunks: {Diff.Hunk}, names?: Diff.Names): string
  if #hunks == 0 then return "" end
  local out: mut {string} = {
    "--- " .. ((names and names.old_name) or "a") .. "\n",
    "+++ " .. ((names and names.new_name) or "b") .. "\n",
  }
  for _, h in ipairs(hunks) do
    out[#out + 1] = "@@ -" .. range(h.old_start, h.old_count) .. " +" .. range(h.new_start, h.new_count) .. " @@\n"
    for _, l in ipairs(h.lines) do
      local sign = if l.op == "add" then "+" elseif l.op == "del" then "-" else " " end
      out[#out + 1] = sign .. l.text .. "\n"
      if l.no_newline == true then out[#out + 1] = "\\ No newline at end of file\n" end
    end
  end
  return table.concat(out)
end

--- Returns the hunks that undo `hunks`: added lines become deleted lines and the two ranges swap.
---
---     local back = Diff.reverse(Diff.lines("a\n", "b\n"))
---     -- one hunk: -1 +1, lines "-b", "+a"
---
--- `hunks` is what [`Diff.lines`] or [`Diff.parse`] returned. Returns the reversed hunks, in the
--- same order.
function Diff.reverse(hunks: {Diff.Hunk}): {Diff.Hunk}
  local out: mut {Diff.Hunk} = {}
  for _, h in ipairs(hunks) do
    local lines: mut {Diff.Line} = {}
    for _, l in ipairs(h.lines) do
      local op: Diff.Op = l.op
      if l.op == "add" then op = "del" elseif l.op == "del" then op = "add" end
      lines[#lines + 1] = { op = op, text = l.text, no_newline = l.no_newline }
    end
    out[#out + 1] = { old_start = h.new_start, old_count = h.new_count, new_start = h.old_start,
      new_count = h.old_count, lines = lines }
  end
  return out
end

--- What [`Diff.parse`] says of a name it cannot read.
local MALFORMED <const> = "a quoted file name is malformed: it has no closing quote, or an escape git does not write"

--- The byte each letter after a backslash stands for in a quoted name.
local QUOTED <const>: {string:string} = {
  a = "\a", b = "\b", t = "\t", n = "\n", v = "\v", f = "\f", r = "\r", ['"'] = '"', ["\\"] = "\\",
}

--- A name read out of its double quotes, and the text after them.
local record Unquoted
  name: string
  after: string
end

--- The name in a header line; nil for `/dev/null`.
local record HeaderName
  name?: string
end

--- The two names of a `diff --git` line, as they stand in it.
local record NamePair
  old: string
  new: string
end

--- Reads a git-quoted name at the start of `rest` (C escapes and three-digit octal bytes) and returns the name and
--- trailing text. Returns nil if the quotes are unclosed or contain an unknown escape or a zero byte.
local function unquoted(rest: string): Unquoted?
  local out: mut {string} = {}
  local at = 2
  while true do
    local special = rest:find('["\\]', at)
    if special == nil then return nil end
    out[#out + 1] = rest:sub(at, special - 1)
    if rest:sub(special, special) == '"' then
      return { name = table.concat(out), after = rest:sub(special + 1) }
    end
    local octal = rest:match("^[0-3][0-7][0-7]", special + 1)
    local byte = QUOTED[rest:sub(special + 1, special + 1)]
    if octal ~= nil then byte = string.char(math.tointeger(tonumber(octal, 8) or 0) or 0) end
    if byte == nil or byte == "\0" then return nil end
    out[#out + 1] = byte
    at = special + (if octal ~= nil then 4 else 2 end)
  end
end

--- Reads the file name from header text `rest` (in double quotes, or up to a tab) and drops `strip` leading path
--- components. Returns nil if the quotes are malformed.
local function patch_name(rest: string, strip: integer): HeaderName?
  local name = rest:match("^([^\t]*)") or rest
  if rest:sub(1, 1) == '"' then
    local read = unquoted(rest)
    if read == nil or not (read.after == "" or read.after:sub(1, 1) == "\t") then return nil end
    name = read.name
  elseif name == "/dev/null" then
    return {}
  end
  for _ = 1, strip do
    -- Slashes in a row are one.
    local _, cut = name:find("/+")
    if cut == nil then break end
    name = name:sub(cut + 1)
  end
  return { name = name }
end

--- Splits the two names in `rest` from a `diff --git` line. Returns nil if the boundary between them is ambiguous.
local function name_pair(rest: string): NamePair?
  if rest:sub(1, 1) == '"' then
    local read = unquoted(rest)
    if read == nil or read.after:sub(1, 1) ~= " " then return nil end
    return { old = rest:sub(1, #rest - #read.after), new = read.after:sub(2) }
  end
  -- git quotes a name that holds a quote, so the first quote starts the second name.
  local first, second = rest:match('^(.-) (".*)$')
  if first ~= nil and second ~= nil then return { old = first, new = second } end
  -- With no quotes and equal halves the middle space splits them, else the ---/+++ lines name the files.
  local half = (#rest - 1) // 2
  if #rest % 2 == 1 and half > 0 and rest:sub(half + 1, half + 1) == " " then
    return { old = rest:sub(1, half), new = rest:sub(half + 2) }
  end
  return nil
end

--- Parses the patch in `text` into one [`Diff.Entry`] per `---`/`+++` pair or `diff --git` header, in order. Reads
--- unified diff and git's extended headers (new and deleted files, renames, copies, modes). Skips text between files,
--- such as a commit message. Fails on a hunk that does not match its counts, a binary patch, or a file name with
--- malformed quotes. `opts` is [`Diff.ParseOptions`].
---
---     local files = assert(Diff.parse("--- a/f\n+++ b/f\n@@ -1 +1 @@\n-x\n+y\n", { strip = 1 }))
---     -- files[1].new_name == "f", files[1].hunks[1].lines: "-x", "+y"
---
--- `opts`: path components to drop.
function Diff.parse(text: string, opts?: Diff.ParseOptions): ({Diff.Entry}) | (nil, Failure)
  local strip = (opts and opts.strip) or 0
  if strip < 0 then error("diff: strip is " .. tostring(strip) .. ", below 0", 2) end
  local lines = split(text)
  local drafts: mut {Draft} = {}
  local current: Draft? = nil
  local at = 1
  local function start(): Draft
    local d: Draft = { kind = "modify", old_name = nil, new_name = nil, old_mode = nil, new_mode = nil, hunks = {} }
    drafts[#drafts + 1] = d
    current = d
    return d
  end
  local function bare(i: integer): string
    local l = assert(lines[i])
    if l:sub(-1) == "\n" then return l:sub(1, -2) end
    return l
  end
  -- A header line without its `\r`, for a patch written with CRLF line ends; a hunk line keeps its `\r`.
  local function head(i: integer): string
    local l = bare(i)
    if l:sub(-1) == "\r" then return l:sub(1, -2) end
    return l
  end
  local function count(n: string?): integer
    if n == nil or n == "" then return 1 end
    return math.tointeger(n) or 0
  end
  while at <= #lines do
    local line = head(at)
    if line:sub(1, 11) == "diff --git " then
      local d = start()
      local rest = line:sub(12)
      local pair = name_pair(rest)
      if pair ~= nil then
        local old, new = patch_name(pair.old, strip), patch_name(pair.new, strip)
        if old == nil or new == nil then return nil, Failure.at(MALFORMED, at) end
        d.old_name, d.new_name = old.name, new.name
      elseif rest:sub(1, 1) == '"' then
        return nil, Failure.at(MALFORMED, at)
      end
      at = at + 1
    elseif line:sub(1, 4) == "--- " and at < #lines and head(at + 1):sub(1, 4) == "+++ " then
      local d = current
      if d == nil or #d.hunks > 0 then d = start() end
      local old_read, new_read = patch_name(line:sub(5), strip), patch_name(head(at + 1):sub(5), strip)
      if old_read == nil then return nil, Failure.at(MALFORMED, at) end
      if new_read == nil then return nil, Failure.at(MALFORMED, at + 1) end
      local old, new = old_read.name, new_read.name
      d.old_name, d.new_name = old, new
      if old == nil and new ~= nil then
        d.kind = "create"
      elseif new == nil and old ~= nil then
        d.kind = "delete"
      end
      at = at + 2
    elseif line:sub(1, 3) == "@@ " then
      local d = current
      if d == nil then return nil, Failure.at("a hunk comes before any file", at) end
      local a, b, c, e = line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
      if a == nil then return nil, Failure.at("a hunk header is not `@@ -a,b +c,d @@`", at) end
      if (line:match("^@@ [^@]*") or ""):find(("%d"):rep(16)) ~= nil then
        return nil, Failure.at("a hunk header holds a number past any text's end", at)
      end
      local old_start, old_count = math.tointeger(a) or 0, count(b)
      local new_start, new_count = math.tointeger(c) or 0, count(e)
      local want_old, want_new = old_count, new_count
      local header_at = at
      local hlines: mut {Diff.Line} = {}
      at = at + 1
      while want_old > 0 or want_new > 0 do
        if at > #lines then
          return nil, Failure.at("the hunk ends before its counts do", header_at)
        end
        local l = bare(at)
        local sigil = l:sub(1, 1)
        local op: Diff.Op
        if sigil == " " or l == "" then
          op = "context"
          want_old, want_new = want_old - 1, want_new - 1
        elseif sigil == "-" then
          op = "del"
          want_old = want_old - 1
        elseif sigil == "+" then
          op = "add"
          want_new = want_new - 1
        else
          return nil, Failure.at("a hunk line must start with a space, `-` or `+`", at)
        end
        if want_old < 0 or want_new < 0 then
          return nil, Failure.at("the hunk holds more lines than its counts", at)
        end
        at = at + 1
        local open = false
        while at <= #lines and bare(at):sub(1, 1) == "\\" do
          open = true
          at = at + 1
        end
        local made: Diff.Line = { op = op, text = l:sub(2), no_newline = if open then true else nil end }
        hlines[#hlines + 1] = made
      end
      d.hunks[#d.hunks + 1] = { old_start = old_start, old_count = old_count, new_start = new_start,
        new_count = new_count, lines = hlines }
      -- A line that looks like part of the hunk after its counted lines means the header counts are wrong.
      if at <= #lines then
        local next_line = head(at)
        local sigil = next_line:sub(1, 1)
        local starts_file = next_line:sub(1, 4) == "--- " and at < #lines and head(at + 1):sub(1, 4) == "+++ "
        if (sigil == " " or sigil == "+" or sigil == "-") and not starts_file and next_line ~= "-- " then
          return nil, Failure.at("the hunk holds more lines than its counts", at)
        end
      end
    elseif line:sub(1, 13) == "Binary files " or line == "GIT binary patch" then
      return nil, Failure.at("a binary patch is not supported", at)
    else
      local d = current
      if d ~= nil and #d.hunks == 0 then
        local v = line:match("^new file mode (%d+)$")
        if v ~= nil then
          d.kind, d.new_mode, d.old_name = "create", v, nil
        end
        v = line:match("^deleted file mode (%d+)$")
        if v ~= nil then
          d.kind, d.old_mode, d.new_name = "delete", v, nil
        end
        v = line:match("^old mode (%d+)$")
        if v ~= nil then d.old_mode = v end
        v = line:match("^new mode (%d+)$")
        if v ~= nil then d.new_mode = v end
        -- Git writes these names without `a/` or `b/`, so drop one fewer component.
        local keep = math.max(strip - 1, 0)
        for _, key in ipairs({ "rename from", "rename to", "copy from", "copy to" }) do
          local name = line:match("^" .. key .. " (.+)$")
          if name ~= nil then
            local read = patch_name(name, keep)
            if read == nil then return nil, Failure.at(MALFORMED, at) end
            d.kind = if key:sub(1, 1) == "r" then "rename" else "copy" end
            if key:sub(-4) == "from" then
              d.old_name = read.name
            else
              d.new_name = read.name
            end
          end
        end
      end
      at = at + 1
    end
  end
  local files: mut {Diff.Entry} = {}
  for _, d in ipairs(drafts) do
    local file: Diff.Entry = { kind = d.kind, old_name = d.old_name, new_name = d.new_name, old_mode = d.old_mode,
      new_mode = d.new_mode, hunks = d.hunks }
    files[#files + 1] = file
  end
  return files
end

--- Returns a hunk's old and new lines with their `\n`, and the counts of leading and trailing context lines.
local function sides(h: Diff.Hunk): ({string}, {string}, integer, integer)
  local olds: mut {string} = {}
  local news: mut {string} = {}
  local lead, trail = 0, 0
  local changed = false
  for _, l in ipairs(h.lines) do
    local text = if l.no_newline == true then l.text else l.text .. "\n" end
    if l.op ~= "add" then olds[#olds + 1] = text end
    if l.op ~= "del" then news[#news + 1] = text end
    if l.op == "context" then
      if changed then trail = trail + 1 else lead = lead + 1 end
    else
      changed = true
      trail = 0
    end
  end
  if not changed then return olds, news, lead, 0 end
  return olds, news, lead, trail
end

--- How far from its expected position every hunk is searched.
local NEAR <const> = 100

--- Maximum line checks [`Diff.apply`] does before limiting searches to [`NEAR`] lines; each line tried or compared
--- counts as 1. A hunk that fits nowhere is tried at every line, so many such hunks would take hunks times lines.
local MAX_SEARCH <const> = 2000000

--- What is left of [`MAX_SEARCH`].
local record Search
  mut left: integer
end

--- Returns whether the lines after the first `at` in `lines` match `want` from `from` to `upto`, subtracting each
--- compared line from `search`.
local function matches(lines: {string}, at: integer, want: {string}, from: integer, upto: integer,
                       search: Search): boolean
  for k = from, upto do
    search.left = search.left - 1
    if lines[at + k - from + 1] ~= want[k] then return false end
  end
  return true
end

--- A placement [`Diff.apply`] found: the lines `at + 1` to `at + count` become `news`.
local record Spot
  at: integer
  count: integer
  news: {string}
end

--- Applies `hunks` to `old` and returns the result or the rejected hunks. Searches for each hunk at its header
--- position, then at growing distances from there, but only after the last placed hunk. If `opts.fuzz` allows,
--- retries with up to that many context lines ignored at each end. A file changes whole or not at all: any reject
--- leaves `text` nil. Matching is exact, so a line without a final newline differs from one with it. `opts` is
--- [`Diff.ApplyOptions`].
---
--- One call tries and compares at most 2,000,000 lines across all hunks and fuzz levels, so unplaceable hunks take
--- bounded time. After that limit, searches stay within 100 lines of the expected position, and any reject message
--- notes this.
---
---     local result = Diff.apply("a\nb\nc\n", Diff.lines("a\nb\nc\n", "a\nB\nc\n"))
---     -- result.text == "a\nB\nc\n"; result.placed[1].offset == 0
---
--- `hunks` is what [`Diff.lines`] or [`Diff.parse`] returned, in order of position. Returns the new text, or what was
--- placed and what was not.
function Diff.apply(old: string, hunks: {Diff.Hunk}, opts?: Diff.ApplyOptions): Diff.Applied
  local max_fuzz = (opts and opts.fuzz) or 0
  if max_fuzz < 0 then error("diff: fuzz is " .. tostring(max_fuzz) .. ", below 0", 2) end
  local use = if opts ~= nil and opts.reverse == true then Diff.reverse(hunks) else hunks end
  local lines = split(old)
  local placed: mut {Diff.Placed} = {}
  local rejects: mut {Diff.Reject} = {}
  local spots: mut {Spot} = {}
  -- Lines before `floor` are taken by a hunk already placed; `shift` is how far the last hunk sat from its header.
  local floor, shift = 0, 0
  local search: Search = { left = MAX_SEARCH }
  for index, h in ipairs(use) do
    local olds, news, lead, trail = sides(h)
    local found: Spot? = nil
    local cut = false
    local found_offset, found_fuzz = 0, 0
    local fuzz = 0
    while found == nil and fuzz <= max_fuzz do
      local cut_lead, cut_trail = math.min(fuzz, lead), math.min(fuzz, trail)
      local from, upto = 1 + cut_lead, #olds - cut_trail
      local header = (if h.old_count > 0 then h.old_start - 1 else h.old_start end) + cut_lead
      local want = header + shift
      -- As GNU patch does: a hunk with less context before its change than after it sits at the start of the text,
      -- and one with less after than before sits at the end.
      local at_start = lead - cut_lead < trail - cut_trail
      local at_end = trail - cut_trail < lead - cut_lead
      local width = upto - from + 1
      local reach = #lines + #olds + 1
      local k = 0
      while found == nil and k <= reach do
        if k > NEAR and search.left <= 0 then
          cut = true
          break
        end
        search.left = search.left - 1
        for _, sign in ipairs({ 1, -1 }) do
          local at = want + sign * k
          if found == nil and (k > 0 or sign == 1) and at >= floor and at + width <= #lines and
              (width > 0 or k == 0) and (not at_start or at == cut_lead) and
              (not at_end or at + width + cut_trail == #lines) and matches(lines, at, olds, from, upto, search) then
            local replacement: mut {string} = {}
            for n = 1 + cut_lead, #news - cut_trail do
              replacement[#replacement + 1] = assert(news[n])
            end
            found = { at = at, count = width, news = replacement }
            found_offset = at - header
            found_fuzz = fuzz
          end
        end
        k = k + 1
      end
      fuzz = fuzz + 1
    end
    if found == nil then
      rejects[#rejects + 1] = { index = index, hunk = assert(hunks[index]),
        message = "hunk " .. tostring(index) .. " does not match the text near line " .. tostring(h.old_start) ..
          (if cut then "; the search was cut short, so it may match far from there" else "" end) }
    else
      spots[#spots + 1] = found
      placed[#placed + 1] = { index = index, offset = found_offset, fuzz = found_fuzz }
      floor = found.at + found.count
      shift = found_offset
    end
  end
  if #rejects > 0 then return { placed = placed, rejects = rejects } end
  local out: mut {string} = {}
  local done = 0
  for _, spot in ipairs(spots) do
    for n = done + 1, spot.at do
      out[#out + 1] = assert(lines[n])
    end
    for _, piece in ipairs(spot.news) do
      out[#out + 1] = piece
    end
    done = spot.at + spot.count
  end
  for n = done + 1, #lines do
    out[#out + 1] = assert(lines[n])
  end
  return { text = table.concat(out), placed = placed, rejects = rejects }
end

--- A run of base lines `[from, to)` replaced by `lines`.
local record Change
  from: integer
  to: integer
  lines: mut {string}
end

--- Returns the hunk line as it appears in the text.
local function raw(line: Diff.Line): string
  if line.no_newline == true then return line.text end
  return line.text .. "\n"
end

--- A change that may still move. Its lines span `first` to `last` in `lines`, so shifting by one line moves an
--- element from one end to the other regardless of length.
local record Moving
  mut from: integer
  mut to: integer
  lines: mut {integer: string}
  mut first: integer
  mut last: integer
end

--- Moves `c` up over lines of `base` matching its end, no further than line `least`. Only pure additions or pure
--- removals move, since shifting them does not change the resulting text. Other changes stay in place.
local function raise(base: {string}, c: Moving, least: integer)
  local adds, removes = c.last >= c.first, c.to > c.from
  if adds and removes then return end
  while c.from > least do
    local line = assert(base[c.from - 1])
    if line ~= (if adds then c.lines[c.last] else base[c.to - 1] end) then return end
    if adds then
      c.first, c.last = c.first - 1, c.last - 1
      c.lines[c.first] = line
    end
    c.from, c.to = c.from - 1, c.to - 1
  end
end

--- Moves `c` down as [`raise`] moves it up, no further than before line `most`.
local function lower(base: {string}, c: Moving, most: integer)
  local adds, removes = c.last >= c.first, c.to > c.from
  if adds and removes then return end
  while c.to < most do
    local line = assert(base[c.to])
    if line ~= (if adds then c.lines[c.first] else base[c.from] end) then return end
    if adds then
      c.first, c.last = c.first + 1, c.last + 1
      c.lines[c.last] = line
    end
    c.from, c.to = c.from + 1, c.to + 1
  end
end

--- Combines `before` and `after` (which begins where `before` ends) into one change, copying the shorter into the
--- longer.
local function joined(before: Moving, after: Moving): Moving
  if before.last - before.first < after.last - after.first then
    for i = before.last, before.first, -1 do
      after.first = after.first - 1
      after.lines[after.first] = assert(before.lines[i])
    end
    after.from = before.from
    return after
  end
  for i = after.first, after.last do
    before.last = before.last + 1
    before.lines[before.last] = assert(after.lines[i])
  end
  before.to = after.to
  return before
end

--- Returns the changes that turn `base` into `side`, in order. When a change could sit at several places (such as
--- adding or removing one of two equal lines), a diff's choice depends on surrounding lines. Each change moves up as
--- far as it can, joining any change it meets, then down as far as it can, as git does. That places an identical edit
--- from both sides at the same spot unless surrounding changes hold them apart.
local function changes(base: string, lines: {string}, side: string): {Change}
  local found: mut {Moving} = {}
  for _, h in ipairs(Diff.lines(base, side, { context = 0 })) do
    local added: mut {integer: string} = {}
    local count = 0
    for _, l in ipairs(h.lines) do
      if l.op == "add" then
        count = count + 1
        added[count] = raw(l)
      end
    end
    local from = if h.old_count == 0 then h.old_start + 1 else h.old_start end
    found[#found + 1] = { from = from, to = from + h.old_count, lines = added, first = 1, last = count }
  end
  local moved: mut {Moving} = {}
  for i, change in ipairs(found) do
    local c = change
    while true do
      local before = moved[#moved]
      raise(lines, c, if before == nil then 1 else before.to end)
      if before == nil or c.from > before.to then break end
      table.remove(moved)
      c = joined(before, c)
    end
    local after = found[i + 1]
    lower(lines, c, if after == nil then #lines + 1 else after.from end)
    moved[#moved + 1] = c
  end
  local out: mut {Change} = {}
  for _, c in ipairs(moved) do
    local kept: mut {string} = {}
    for i = c.first, c.last do
      kept[#kept + 1] = assert(c.lines[i])
    end
    out[#out + 1] = { from = c.from, to = c.to, lines = kept }
  end
  return out
end

--- Returns whether `c` ends in a line with no `\n`, so nothing may be written right after it.
local function unended(c: Change): boolean
  local last = c.lines[#c.lines]
  return last ~= nil and last:sub(-1) ~= "\n"
end

--- Whether two changes touch the same base lines, begin at the same point, or meet where the first is unended.
local function overlap(a: Change, b: Change): boolean
  return a.from == b.from or (a.from < b.to and b.from < a.to) or (a.to == b.from and unended(a)) or
    (b.to == a.from and unended(b))
end

--- Appends `base[from, to)` to `out`.
local function copy(out: mut {string}, base: {string}, from: integer, to: integer)
  for k = from, to - 1 do
    local line = assert(base[k])
    out[#out + 1] = line
  end
end

--- Returns the lines of `base[from, to)` after applying `group`.
local function render(base: {string}, group: {Change}, from: integer, to: integer): {string}
  local out: mut {string} = {}
  local at = from
  for _, c in ipairs(group) do
    copy(out, base, at, c.from)
    for _, line in ipairs(c.lines) do
      out[#out + 1] = line
    end
    at = c.to
  end
  copy(out, base, at, to)
  return out
end

--- Appends `lines` to `out`, ending the last with `\n` so that a marker may follow.
local function append_ended(out: mut {string}, lines: {string})
  for _, line in ipairs(lines) do
    out[#out + 1] = line
  end
  local last = lines[#lines]
  if last ~= nil and last:sub(-1) ~= "\n" then
    table.remove(out)
    out[#out + 1] = last .. "\n"
  end
end

--- Merges `ours` and `theirs`, two changes to `base`. Keeps a change made by only one side, and keeps an identical
--- change made by both sides once. A region both sides change differently is a conflict, written as `diff3 -m` does.
--- Two changes that only touch (one ends on the line where the other starts) are not a conflict.
---
---     local merged = Diff.merge("1\n2\n3\n", "1\ntwo\n3\n", "1\ndeux\n3\n")
---     -- "1\n<<<<<<< ours\ntwo\n=======\ndeux\n>>>>>>> theirs\n3\n", with one conflict
---
--- Returns the text and the number of conflicts.
function Diff.merge(base: string, ours: string, theirs: string): Diff.Merged
  local lines, _ = split(base)
  local mine, yours = changes(base, lines, ours), changes(base, lines, theirs)
  local open, close = "<<<<<<< ours\n", ">>>>>>> theirs\n"
  local out: mut {string} = {}
  local at, i, j, conflicts = 1, 1, 1, 0
  while i <= #mine or j <= #yours do
    local a, b = mine[i], yours[j]
    if a ~= nil and (b == nil or (a.from <= b.from and not overlap(a, b))) then
      copy(out, lines, at, a.from)
      for _, line in ipairs(a.lines) do
        out[#out + 1] = line
      end
      at, i = a.to, i + 1
    elseif b ~= nil and (a == nil or not overlap(a, b)) then
      copy(out, lines, at, b.from)
      for _, line in ipairs(b.lines) do
        out[#out + 1] = line
      end
      at, j = b.to, j + 1
    else
      local first, last = assert(a), assert(b)
      local from, to = math.min(first.from, last.from), math.max(first.to, last.to)
      local mine_group: mut {Change} = { first }
      local yours_group: mut {Change} = { last }
      i, j = i + 1, j + 1
      local grew = true
      while grew do
        grew = false
        local next_a, next_b = mine[i], yours[j]
        if next_a ~= nil and next_a.from < to then
          mine_group[#mine_group + 1] = next_a
          to, i, grew = math.max(to, next_a.to), i + 1, true
        end
        if next_b ~= nil and next_b.from < to then
          yours_group[#yours_group + 1] = next_b
          to, j, grew = math.max(to, next_b.to), j + 1, true
        end
      end
      copy(out, lines, at, from)
      local left, right = render(lines, mine_group, from, to), render(lines, yours_group, from, to)
      local left_text, right_text = table.concat(left), table.concat(right)
      if left_text == right_text then
        for _, line in ipairs(left) do
          out[#out + 1] = line
        end
      else
        conflicts = conflicts + 1
        out[#out + 1] = open
        append_ended(out, left)
        out[#out + 1] = "=======\n"
        append_ended(out, right)
        out[#out + 1] = close
      end
      at = to
    end
  end
  copy(out, lines, at, #lines + 1)
  return { text = table.concat(out), conflicts = conflicts }
end

return Diff
