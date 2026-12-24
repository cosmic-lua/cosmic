--- Finds the `TODO:` comments in one file's text, for [`internal.build.work`] to
--- index as it stages and [`internal.build.todos`] to list: apart from the verb, so
--- staging does not import it.
---
--- A TODO is a comment line whose text opens with `TODO:` after the
--- comment's own marker (`--`, `---`, `#`, `//`, `/*`, `*`, `;`), and
--- the lines under it that carry on the same paragraph: the same
--- indentation and marker, with text, up to a blank comment line, a
--- line that is not a comment, the end of a block comment (`*/`), or the
--- next TODO. A `*` line outside a block comment is a Markdown list's item,
--- which the next one does not carry on. In a script's leading
--- `#` header a line that opens a sentence after one that ended one ends
--- the TODO too: a header often runs its TODO straight into what the
--- script does, with no blank line. Elsewhere a TODO of several
--- sentences is kept whole. A `TODO:` anywhere else on a line -- in a
--- string, in prose, after code -- is not one, so a test can hold the
--- text of a TODO without being listed; one after code is a near miss
--- ([`todo_scan.misses`]), so the tree says to move it to a line of its
--- own. A patch record's TODOs are its note's and its replace block's,
--- never its find block's ([`internal.build.todo_record`]).

local String = require("cosmic.string")

local record todo_scan
  --- One TODO where it is written: its first line, its last, and its
  --- text, the paragraph's lines joined by single spaces.
  record Found
    line: integer
    last: integer
    text: string
  end
  --- A comment that opens with a near miss of the indexed spelling
  --- ([`todo_scan.misses`]): its line, and the opening as it is written
  --- (`TODO(perf):`, `TODO`, `FIXME:`), or [`todo_scan.AFTER_CODE`] for a
  --- `TODO:` written after code on its line.
  record Miss
    line: integer
    spelling: string
  end
  --- The spelling of a near miss that is a `TODO:` comment after code.
  AFTER_CODE: string
end

todo_scan.AFTER_CODE = "TODO: after code"

--- The comment markers a TODO may follow.
local markers: {string:boolean} = {
  ["--"] = true,
  ["---"] = true,
  ["#"] = true,
  ["##"] = true,
  ["//"] = true,
  ["///"] = true,
  ["/*"] = true,
  ["/**"] = true,
  ["*"] = true,
  [";"] = true,
  [";;"] = true,
}

--- A line read as a comment.
local record Comment
  indent: string
  marker: string
  --- The text with the space after the marker dropped.
  text: string
  --- Whether the line closes a block comment (`*/`), which ends a TODO.
  closes: boolean
end

--- The comment a line is, with its indentation and marker; nil for a line
--- that is not a comment on its own. A line alone cannot tell a comment
--- after code from a string, so a TODO there is not indexed but named as a
--- near miss ([`after_code`]); none is in the tree.
local function comment_of(line: string): Comment?
  local indent, marker, rest = line:match("^([ \t]*)([-#/*;]+)(.*)$")
  if indent == nil or marker == nil or rest == nil or markers[marker] ~= true then
    return nil
  end
  if rest ~= "" and not rest:match("^[ \t]") then
    return nil
  end
  local closes = rest:find("%*/[ \t]*$") ~= nil
  rest = rest:gsub("^[ \t]+", ""):gsub("[ \t]*%*/[ \t]*$", ""):gsub("[ \t]+$", "")
  return { indent = indent, marker = marker, text = rest, closes = closes }
end

--- The marker the lines that carry on a comment opened with `marker`
--- are written with: `*` for a block comment, whether or not it sits in
--- a column, else the opener's own.
local function continued(marker: string): string
  if marker:sub(1, 1) == "/" and marker:sub(2, 2) == "*" then
    return "*"
  end
  return marker
end

--- `source`'s lines, each without its line break or a `\r` before it.
function todo_scan.lines_of(source: string): {string}
  local lines: mut {string} = {}
  for line in String.lines(source) do
    lines[#lines + 1] = (line:gsub("\r$", ""))
  end
  if source:sub(-1) == "\n" then
    lines[#lines] = nil
  end
  return lines
end

--- The last line of a script's leading `#` header: a `#!` line and blank
--- lines may come first, then the run of comment lines written with `#`;
--- 0 where the file opens otherwise.
local function header_end(lines: {string}): integer
  local last = 0
  for index, line in ipairs(lines) do
    local comment = comment_of(line)
    if comment ~= nil and comment.marker:sub(1, 1) == "#" then
      last = index
    elseif not ((index == 1 and line:sub(1, 2) == "#!") or (last == 0 and line:match("^[ \t]*$") ~= nil)) then
      break
    end
  end
  return last
end

--- Whether the line at `index`, written with `*`, is an item of a Markdown
--- list and not a line of a block comment: no comment opened above it is
--- still open. A `/*` opens one only at a line's start or after a space or one of `;{`, so
--- a path such as `src/*` in prose does not.
local function is_bullet(lines: {string}, index: integer): boolean
  for at = index - 1, 1, -1 do
    local line = lines[at] or ""
    local opened = (" " .. line):match(".*[ \t;{]/%*(.*)$")
    if opened ~= nil then return opened:find("*/", 1, true) ~= nil end
    if line:find("*/", 1, true) ~= nil then return true end
  end
  return true
end

--- Every TODO in one file's text, in order.
function todo_scan.scan(source: string): {todo_scan.Found}
  local lines = todo_scan.lines_of(source)
  local header = header_end(lines)
  local found: mut {todo_scan.Found} = {}
  local index = 1
  while index <= #lines do
    local line = lines[index]
    local comment = if line ~= nil then comment_of(line) else nil end
    local text = if comment ~= nil then comment.text:match("^TODO:[ \t]*(.*)$") else nil end
    if comment == nil or text == nil then
      index = index + 1
    else
      local indent, marker = comment.indent, comment.marker
      local first = index
      local parts: mut {string} = { text }
      local previous: string = text
      local following = continued(marker)
      local closed = comment.closes or (marker == "*" and is_bullet(lines, index))
      index = index + 1
      while not closed and index <= #lines do
        local further_line = lines[index]
        local further = if further_line ~= nil then comment_of(further_line) else nil end
        if further == nil then break end
        local aligned = further.indent == indent or
          (following ~= marker and further.indent == indent .. " ")
        if not aligned or
            (further.marker ~= marker and further.marker ~= following) or
            further.text == "" or further.text:match("^TODO:") ~= nil or
            (index <= header and previous:match("%.$") ~= nil and further.text:match("^%u") ~= nil) then
          break
        end
        parts[#parts + 1] = further.text
        previous = further.text
        closed = further.closes
        index = index + 1
      end
      found[#found + 1] = {
        line = first,
        last = index - 1,
        text = table.concat(parts, " "),
      }
    end
  end
  return found
end

--- Whether the comment `comment` carries on the paragraph of `before`, the
--- line above it: the same indentation and marker, or a block comment's `*`
--- under its opener, with text, and not a sentence opened on a new line
--- after one that ended. Stricter than [`todo_scan.scan`]'s paragraph past
--- a header: a bare `TODO` that opens a sentence is a near miss, not prose.
local function carries_on(before: Comment?, comment: Comment): boolean
  if before == nil or before.text == "" or comment.text == "" then return false end
  local following = continued(before.marker)
  local aligned = comment.indent == before.indent or
    (following ~= before.marker and comment.indent == before.indent .. " ")
  local ended = before.text:match("%.$") ~= nil and comment.text:match("^%u") ~= nil
  return aligned and (comment.marker == before.marker or comment.marker == following) and not ended
end

--- Whether `line` holds a `TODO:` comment after code: a marker (`--`, `#`,
--- `//`, `/*`, `;`) with space around it, then `TODO:`, behind text that is
--- no comment, and outside a string as far as the line tells: an even
--- number of `"`, `'` and `` ` `` before it, and no `[[`.
local function after_code(line: string): boolean
  local at = line:find("[ \t][-#/;*]+[ \t]+TODO:")
  if at == nil or line:sub(1, at):match("^[ \t]*$") ~= nil then return false end
  local marker = line:sub(at + 1):match("^([-#/;*]+)")
  if marker == nil or markers[marker] ~= true or marker == "*" then return false end
  local before = line:sub(1, at)
  for _, quote in ipairs({ "\"", "'", "`" }) do
    local _, count = before:gsub(quote, "")
    if count % 2 == 1 then return false end
  end
  return before:find("[[", 1, true) == nil
end

--- The comments that open with a spelling a reader takes for a TODO's but
--- [`todo_scan.scan`] does not find, in order: a tag in parentheses
--- (`TODO(perf): ...`), `FIXME`, or a bare `TODO` and no colon on the first
--- line of a comment -- one that carries on another's paragraph is prose that
--- wrapped there ("... as the\n-- TODO there says"), and is none. A
--- `TODO:` after code on its line is one too ([`todo_scan.AFTER_CODE`]).
function todo_scan.misses(source: string): {todo_scan.Miss}
  local lines = todo_scan.lines_of(source)
  local found: mut {todo_scan.Miss} = {}
  local before: Comment? = nil
  for index, line in ipairs(lines) do
    local comment = comment_of(line)
    if comment ~= nil then
      local text = comment.text
      local spelling = text:match("^TODO%([^)]*%):?") or text:match("^FIXME%f[^%w_]:?")
      if spelling == nil and text:match("^TODO%f[^%w_:]") ~= nil and not carries_on(before, comment) then
        spelling = "TODO"
      end
      if spelling ~= nil then
        found[#found + 1] = { line = index, spelling = spelling }
      end
    elseif after_code(line) then
      found[#found + 1] = { line = index, spelling = todo_scan.AFTER_CODE }
    end
    before = comment
  end
  return found
end

return todo_scan
