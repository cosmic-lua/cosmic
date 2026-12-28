--- Non-Teal files whose links `cosmic fix` checks (Markdown, Zig, and C in cosmic's own tree), along with their
--- comment blocks and declared names. These are read from the text alone, as [`internal.cosmic.link_text`] reads Teal
--- files.
---
--- `cosmic fix` walks a tree using `skip` and `checked` and checks each file ([`internal.build.links`]). The build's
--- stage walks the same files and stores what `found` extracts from each, keyed by its text's hash
--- ([`internal.build.work`]). The projection then indexes those links just like a module's
--- ([`internal.build.link_index`]).

local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local c_tokens = require("internal.build.c_tokens")
local link_text = require("internal.cosmic.link_text")

local record link_files
end

--- Returns the link-checking file kind of `path` by its extension: "teal", "c", "zig" or "markdown", or nil for any
--- other file.
function link_files.kind_of(path: string): string?
  if String.ends_with(path, ".tl") or String.ends_with(path, ".lua") then return "teal" end
  if String.ends_with(path, ".c") or String.ends_with(path, ".h") then return "c" end
  if String.ends_with(path, ".zig") then return "zig" end
  if String.ends_with(path, ".md") then return "markdown" end
  return nil
end

--- Directories skipped at any depth when walking for links: build output, upstream sources, and patch records,
--- including inside nested trees (such as a project or checkout).
local never: {string: boolean} = { ["o"] = true, ["vendor"] = true, ["patch"] = true }

--- Returns a predicate that reports whether a link-checking walk of `dir` skips an entry (given its path relative to
--- `dir`). It skips:
---
--- - directories in `never`
--- - the shell scripts under `bin/`
--- - hidden entries except `.claude/skills/`, which holds Markdown skills
--- - any directory that is its own checkout (contains `.git`), such as a nested worktree
--- - a project's `static/` and a program's `cmd/<name>/static/`, which are carried verbatim ([`cosmic.layout`]'s
---   `static`) and are not tree sources
---
--- Each directory is checked once, and the result applies to every entry beneath it.
function link_files.skipper(dir: string): function(string): boolean
  -- Maps a directory path to whether the walk skips everything in it.
  local closed: mut {string: boolean} = {}
  local function passes(path: string): boolean
    local parent, name = path:match("^(.*)/([^/]*)$")
    if parent == nil or name == nil then
      return never[path] == true or path == "bin" or path == "static" or
        (path:sub(1, 1) == "." and path ~= ".claude")
    end
    if never[name] == true or name:sub(1, 1) == "." or (parent == ".claude" and name ~= "skills") or
        (name == "static" and parent:match("^cmd/[^/]+$") ~= nil) then
      return true
    end
    local known = closed[parent]
    if known == nil then
      known = passes(parent)
      if not known then
        local there_status, _ = Fs.status(dir .. "/" .. parent .. "/.git")
        known = there_status ~= nil and there_status.exists == true
      end
      closed[parent] = known
    end
    return known
  end
  return passes
end

--- Returns the sorted paths, relative to `dir`, of every file under `dir` found by walking with
--- [`link_files.skipper`]. Returns nil and an error message if walking fails.
function link_files.walk(dir: string): {string}?, string
  local skip = link_files.skipper(dir)
  local files, trouble = Fs.walk(dir, { skip = function(entry: string): boolean
    return skip(entry)
  end })
  if files == nil then return nil, tostring(trouble) end
  table.sort(files)
  return files, ""
end

--- Returns the kind of `file` (a path relative to the tree root) if it is checked as a non-Teal file, or nil
--- otherwise. Markdown and Zig are checked in any tree; C is checked when `own` is true (cosmic's own tree) except
--- under `.claude/`.
function link_files.checked(file: string, own: boolean): string?
  local kind = link_files.kind_of(file)
  if kind == "markdown" or kind == "zig" then
    return kind
  end
  if kind == "c" and own and file:sub(1, 8) ~= ".claude/" then
    return kind
  end
  return nil
end

--- Returns the lines of `body`, split at each line break.
local function split_lines(body: string): {string}
  local out: mut {string} = {}
  for line in String.lines(body) do
    out[#out + 1] = line
  end
  return out
end

--- Returns the lines of a C or Zig comment `text` and the starting byte offset of each line in `text`. Strips `//`
--- (and any `/` or `!`) or `/* */` and each line's leading `*`. For a block-comment line without `*`, strips the
--- leading whitespace up to the first line's text (which starts past `/*` at byte `column`), so its indent is
--- measured relative to the first line rather than the file.
local function slash_comment(text: string, column: integer): {string}, {integer}
  if text:sub(1, 2) == "/*" then
    local body = text:sub(3):gsub("%*/$", "")
    local raw = split_lines(body)
    local out: mut {string} = {}
    local head = raw[1]
    if head ~= nil then out[1] = head end
    local starts: mut {integer} = { 3 }
    local at = 3
    for index = 2, #raw do
      local before = assert(raw[index - 1], "index is within the lines")
      local written = assert(raw[index], "index is within the lines")
      at = at + #before + 1
      local marker = written:match("^[ \t]*%*") or
        written:match("^" .. ("[ \t]?"):rep(column + 1)) or ""
      local line = written:sub(#marker + 1)
      out[#out + 1] = line
      starts[#starts + 1] = at + #marker
    end
    return out, starts
  end
  local marker = assert(text:match("^//[/!]?"), "a comment that is not /* begins with //")
  return { text:sub(#marker + 1) }, { #marker + 1 }
end

--- Returns `comment` with each line's `starts` counted from the file byte where `comment`'s text (`raw`, the comment
--- as written) begins.
local function placed(comment: link_text.Comment, raw_at: integer, at: {integer}): link_text.Comment
  local starts: mut {integer} = {}
  for index, offset in ipairs(at) do
    starts[index] = if raw_at > 0 then raw_at + offset - 1 else 0 end
  end
  comment.starts = starts
  return comment
end

--- Returns every `//` comment in Zig `source` with its line number. Skips string literals, character literals, and
--- multiline string lines (which follow `\`).
local function zig_comments(source: string): mut {link_text.Comment}
  local out: mut {link_text.Comment} = {}
  local number = 0
  local line_start = 1
  for line in String.lines(source) do
    number = number + 1
    local this_start = line_start
    line_start = line_start + #line + 1
    local j = 1
    while j <= #line do
      local c = line:sub(j, j)
      if c == "\"" or c == "'" then
        j = j + 1
        while j <= #line and line:sub(j, j) ~= c do
          j = j + (if line:sub(j, j) == "\\" then 2 else 1 end)
        end
        j = j + 1
      elseif line:sub(j, j + 1) == "\\\\" or line:sub(j, j + 1) == "//" then
        if line:sub(j, j + 1) == "//" then
          local lines, at = slash_comment(line:sub(j), j)
          out[#out + 1] = placed({ line = number, lines = lines, doc = false }, this_start + j - 1, at)
        end
        break
      else
        j = j + 1
      end
    end
  end
  return out
end

--- Returns the comment blocks of `source` for a Markdown, C or Zig file of `kind` ([`link_files.kind_of`]). A
--- Markdown file is returned as one block covering the whole file.
function link_files.blocks(kind: string, source: string): {link_text.Block}
  if kind == "markdown" then
    return { { line = 1, text = source, starts = link_text.line_starts(source) } }
  end
  local comments: mut {link_text.Comment} = {}
  if kind == "c" then
    local line_starts = link_text.line_starts(source)
    for _, comment in ipairs(c_tokens.comments(source)) do
      local line_start = line_starts[comment.line] or 1
      local raw_at = source:find(comment.text, line_start, true) or 0
      local lines, at = slash_comment(comment.text, if raw_at > 0 then raw_at - line_start + 1 else 1 end)
      table.insert(comments, placed({ line = comment.line, lines = lines, doc = false }, raw_at, at))
    end
  elseif kind == "zig" then
    comments = zig_comments(source)
  end
  return link_text.blocks_of(comments)
end

--- Returns the file-scope declarations found in the lines of C `source`: defined or declared functions (`name (`, as
--- [`internal.build.c.layout`] formats them), macros, and struct, union, enum and typedef names.
-- TODO: resolve a C name through what the file includes too, and by
-- its declarations rather than its lines, once internal.build.c.tree's
-- declarations can be had without compiling the file ([`c.check`]
-- compiles only the checked files, and only in cosmic's own tree).
local function declared_c(source: string): link_text.Declared
  local out: link_text.Declared = { names = {}, aliases = {} }
  for line in String.lines(source) do
    local fn_name = line:match("^[%a_][%w_ %*]-([%a_][%w_]*) %(")
    if fn_name ~= nil then out.names[fn_name] = true end
    local macro = line:match("^%s*#%s*define%s+([%a_][%w_]*)")
    if macro ~= nil then out.names[macro] = true end
    for tag in line:gmatch("%f[%w_]struct%s+([%a_][%w_]*)") do
      out.names[tag] = true
    end
    for tag in line:gmatch("%f[%w_]union%s+([%a_][%w_]*)") do
      out.names[tag] = true
    end
    for tag in line:gmatch("%f[%w_]enum%s+([%a_][%w_]*)") do
      out.names[tag] = true
    end
    local typedef = line:match("^typedef%s.-([%a_][%w_]*)%s*;") or
      line:match("^}%s*([%a_][%w_]*)%s*;")
    if typedef ~= nil then out.names[typedef] = true end
  end
  return out
end

--- Returns the `fn`, `const` and `var` names declared at any depth in the lines of Zig `source`.
local function declared_zig(source: string): link_text.Declared
  local out: link_text.Declared = { names = {}, aliases = {} }
  for _, word in ipairs({ "fn", "const", "var" }) do
    for declared in source:gmatch("%f[%w_]" .. word .. "%s+([%a_][%w_]*)") do
      out.names[declared] = true
    end
  end
  return out
end

--- Returns the names Zig `source` declares at top level (a `fn`, `const` or `var` at the start of a line, optionally
--- preceded by `pub` or `export`) and not also inside a block.
local function module_level_zig(source: string): {string: boolean}
  local top: mut {string: boolean} = {}
  local inner: mut {string: boolean} = {}
  for line in String.lines(source) do
    for _, word in ipairs({ "fn", "const", "var" }) do
      local declared = line:match("^[%a ]-%f[%w_]" .. word .. "%s+([%a_][%w_]*)")
      if declared ~= nil then
        if line:match("^%s") ~= nil then inner[declared] = true else top[declared] = true end
      end
    end
  end
  local out: mut {string: boolean} = {}
  for name in pairs(top) do
    if inner[name] ~= true then out[name] = true end
  end
  return out
end

--- Returns the declarations of `source` for a Markdown, C or Zig file of `kind`, as the first step of resolution.
--- Markdown files declare nothing. C files are read at file scope only, so all declarations are top-level. Every line
--- sees all declarations in the file because scopes are not tracked here.
function link_files.declarations(kind: string, source: string): link_text.Declarations
  local declared: link_text.Declared = { names = {}, aliases = {} }
  local module_level: {string: boolean} = {}
  if kind == "c" then
    declared = declared_c(source)
    module_level = declared.names
  elseif kind == "zig" then
    declared = declared_zig(source)
    module_level = module_level_zig(source)
  end
  return { at = function(_: integer): link_text.Declared return declared end, module_level = module_level }
end

--- Returns the links in `source` for a Markdown, C or Zig file of `kind`, in the same form as `link_text.found`.
--- Includes every link except definitions (whose targets are carried by reference links), with each column set to the
--- file column of its `[`. Names are never treated as module aliases because only Teal requires modules.
function link_files.found(kind: string, source: string): {link_text.Found}
  local out: mut {link_text.Found} = {}
  if not link_text.may_link(source) then
    return out
  end
  local names: {string: boolean}? = nil
  local line_starts = link_text.line_starts(source)
  for _, block in ipairs(link_files.blocks(kind, source)) do
    local starts = block.starts or {}
    for _, link in ipairs(link_text.parse(block.text)) do
      if link.form ~= "definition" then
        local line = block.line + link.line - 1
        -- A line of the block that is not one stretch of the file keeps
        -- the column of its text.
        local start = starts[link.line] or 0
        local line_start = line_starts[line]
        if start > 0 and line_start ~= nil then
          link.column = start - line_start + link.column
        end
        link.line = line
        local own = false
        local named = link_text.name_of(link.target)
        if named ~= nil then
          local declared = names or link_files.declarations(kind, source).at(1).names
          names = declared
          own = declared[(named:gsub(":", "."))] == true
        end
        out[#out + 1] = { link = link, doc = false, own = own, alias = "" }
      end
    end
  end
  return out
end

return link_files
