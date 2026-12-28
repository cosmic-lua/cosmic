--- Builds a key for the inputs a compile of one C file reads: the file, every header it could include, and the
--- compile command. [`internal.build.c`] stores its syntax-tree results under this key so a file whose inputs have
--- not changed is not compiled again.
---
--- The tree clang prints depends on the target and the preprocessed translation unit, which in turn depends on the
--- file's text, each included header's text, and the command's defines. The key covers the file and every header it
--- could include along any conditional branch. Headers in `dirs` and the file's own directory are resolved from the
--- text of each `#include` just as the compiler resolves them: a quoted name beside the including file first, then
--- each directory in order. Each found header is recorded by its byte hash and resolved path, so adding a header
--- earlier in the search order changes the key. Paths under the tree's root are named relative to the root. A header
--- found nowhere is the compiler's own, covered by the pinned zig install that the caller names, and is recorded by
--- its name.
---
--- An include through a macro resolves to every string the macro is defined as anywhere in the headers read or in the
--- command. A macro defined nowhere in them resolves to no header: only the compiler's own macros come from
--- elsewhere, and none of them is included. A `__has_include` of a name is keyed by where the name is found.
---
--- The key is nil, so that the file is compiled, when its includes cannot be read from text:
---
--- - an included macro defined as more than a string or another macro
--- - `include_next` or `import`
--- - a `__has_include` that is not of a literal name
--- - a digraph or a trigraph
--- - a comment between the `#` and the directive
--- - a header that cannot be read
--- - the date and time macros
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local String = require("cosmic.string")

local record inputs
  --- Information a run keeps for each header it has read. Shared by the keys of one run, which have the same `dirs`.
  record Reader
    --- The root of the tree. Keys omit this prefix from paths under it so checkouts at different paths produce the
    --- same key.
    root: string
    dirs: {string}
    --- Macros defined by the command, in the same form as [`Header.defines`].
    defined: {inputs.Define}
    held: mut {string: Header}
  end

  --- A macro defined as `text` with a `kind`: a string or name between `"` or `<>`, another macro (`alias`), or
  --- anything else (`other`). A file that includes through an `other` macro cannot be keyed.
  record Define
    name: string
    kind: string
    text: string
  end

  --- What one header says: the hash of its bytes, the places it could include, or why they cannot be known.
  record Header
    hash: string
    --- The paths of the headers it includes that are found, and the names of those that are not.
    found: {string}
    system: {string}
    --- The macros it includes through, and what it defines.
    macros: {string}
    defines: {inputs.Define}
    --- The names it asks `__has_include` about, as written: `<name>` or `"name"`.
    probes: {string}
    unreadable: boolean
  end

  --- A string a macro can expand to, and whether it was written with `"` or `<>`.
  record Target
    quoted: boolean
    text: string
  end

  --- A macro a header includes through, and the header.
  record Pending
    path: string
    macro: string
  end

  --- Returns a reader for headers in the tree at `root`, searched through `dirs` (absolute paths), for the compiler
  --- `command`. If `beside` is given (a reader for the same `dirs` and another command), the two readers share their
  --- cached headers, because a header's parsed result depends only on its text and `dirs`, regardless of what the
  --- command defines.
  reader: function(root: string, dirs: {string}, command: {string}, beside?: inputs.Reader): inputs.Reader
  --- Returns the key for compiling `file` (an absolute path) with `command` under `install` (the zig the compiler
  --- runs from), and the files the compile can read or that a `__has_include` probe finds. The list includes `file`,
  --- each by its path from the reader's root. Returns nil and an empty list if those files cannot be known.
  key: function(reader: inputs.Reader, file: string, command: {string}, install: string): string?, {string}
end

--- Parses a macro's `name` and `text` into a [`Define`].
local function definition(name: string, text: string): inputs.Define
  local trimmed = text:gsub("^%s+", "")
  local quoted = trimmed:match('^"([^"]*)"%s*$') or trimmed:match('^"([^"]*)"%s*//') or trimmed:match('^"([^"]*)"%s*/%*')
  if quoted ~= nil then
    return { name = name, kind = "string", text = quoted }
  end
  local angled = trimmed:match("^<([^>]*)>%s*$") or trimmed:match("^<([^>]*)>%s*//") or trimmed:match("^<([^>]*)>%s*/%*")
  if angled ~= nil then
    return { name = name, kind = "angle", text = angled }
  end
  local alias = trimmed:match("^([%a_][%w_]*)%s*$") or trimmed:match("^([%a_][%w_]*)%s*//") or trimmed:match("^([%a_][%w_]*)%s*/%*")
  if alias ~= nil then
    return { name = name, kind = "alias", text = alias }
  end
  return { name = name, kind = "other", text = trimmed }
end

function inputs.reader(root: string, dirs: {string}, command: {string}, beside?: inputs.Reader): inputs.Reader
  local defined: mut {inputs.Define} = {}
  for _, argument in ipairs(command) do
    local name, text = argument:match("^%-D([%a_][%w_]*)=(.*)$")
    if name ~= nil and text ~= nil then
      defined[#defined + 1] = definition(name, text)
    else
      local bare = argument:match("^%-D([%a_][%w_]*)$")
      if bare ~= nil then
        defined[#defined + 1] = { name = bare, kind = "other", text = "1" }
      end
    end
  end
  return { root = root, dirs = dirs, defined = defined, held = if beside ~= nil then beside.held else {} end }
end

--- Returns true if `text` contains constructs that make a file's includes unreadable from text, apart from the
--- directives [`header_of`] reads.
local function opaque(text: string): boolean
  return text:find("%:", 1, true) ~= nil or (text:find("??", 1, true) ~= nil and text:find("%?%?[=/'()!<>%-]") ~= nil) or
    text:find("__DATE__", 1, true) ~= nil or text:find("__TIME__", 1, true) ~= nil or
    text:find("__TIMESTAMP__", 1, true) ~= nil
end

--- Returns `path` formatted for a key: `./` followed by its path under the reader's root, or `path` unchanged if it
--- is outside the root.
local function keyed(reader: inputs.Reader, path: string): string
  if String.starts_with(path, reader.root .. "/") then return "." .. path:sub(#reader.root + 1) end
  return path
end

--- Returns true if the file or directory at `path` exists.
local function present(path: string): boolean
  local there_status, _ = Fs.status(path)
  local there = there_status ~= nil and there_status.exists
  return there == true
end

--- Returns the path that `name` resolves to when included from `from`, matching the compiler's search order. If
--- `quoted` is true, searches beside `from` first. Returns nil if no directory contains it.
local function resolved(reader: inputs.Reader, from: string, name: string, quoted: boolean): string?
  if name:sub(1, 1) == "/" then
    if present(name) then
      return name
    end
    return nil
  end
  if quoted then
    local beside = Fs.dirname(from) .. "/" .. name
    if present(beside) then
      return beside
    end
  end
  for _, dir in ipairs(reader.dirs) do
    local path = dir .. "/" .. name
    if present(path) then
      return path
    end
  end
  return nil
end

--- Returns true if the `#` at `at` in `text` is in a `//` comment line and therefore is not a directive. A line with
--- `*/` before the `#` is not treated as a `//` comment, because it can end a block comment with a directive after
--- it. A lone carriage return ends a line, as in clang.
local function commented(text: string, at: integer): boolean
  local start = at
  while start > 1 and text:find("^[\r\n]", start - 1) == nil do start = start - 1 end
  return text:find("^[ \t]*//", start) ~= nil and text:sub(start, at):find("*/", 1, true) == nil
end

--- Returns how many times `text` contains `word` as written.
local function count_of(text: string, word: string): integer
  local n, from = 0, 1
  while true do
    local at = text:find(word, from, true)
    if at == nil then
      return n
    end
    n = n + 1
    from = at + #word
  end
end

--- Returns a header marked as having unreadable includes.
local function unreadable_header(): inputs.Header
  return { hash = "", found = {}, system = {}, macros = {}, defines = {}, probes = {}, unreadable = true }
end

--- Reads and parses the header at `path` without using the cache.
local function read_header(reader: inputs.Reader, path: string): inputs.Header
  local text, _ = Fs.read(path)
  if text == nil or opaque(text) then
    return unreadable_header()
  end
  local found: mut {string} = {}
  local system: mut {string} = {}
  local macros: mut {string} = {}
  local defines: mut {inputs.Define} = {}
  local probes: mut {string} = {}
  -- A directive continued on the next line is one line.
  local joined = text
  if text:find("\\\n", 1, true) ~= nil or text:find("\\\r", 1, true) ~= nil then
    joined = text:gsub("\\\r?\n", "")
  end
  -- Scan each `#` except on `//` lines: either a directive, or text in a comment or string (which can only add to
  -- what is read or leave the file with no key).
  local from = 1
  while true do
    local hash = joined:find("#", from, true)
    if hash == nil then
      break
    end
    from = hash + 1
    local word, after = joined:match("^[ \t]*([%a_]*)()", from)
    if commented(joined, hash) then
      -- An include or define inside a comment is not an input to the compile.
    elseif word == "" then
      if joined:find("^[ \t]*/[/*]", from) ~= nil then
        return unreadable_header()
      end
    elseif word == "include_next" or word == "import" then
      return unreadable_header()
    elseif word == "include" then
      local line = joined:match("^[ \t]*([^\n]*)", after) or ""
      local name: string?
      local quoted = false
      local first = line:sub(1, 1)
      local through = false
      if first == '"' then
        name = line:match('^"([^"]*)"')
        quoted = true
      elseif first == "<" then
        name = line:match("^<([^>]*)>")
      else
        -- An include through a macro: record the macro's name, or nothing if the line is not a macro include (such as
        -- text in a comment).
        through = true
        local macro = line:match("^([%a_][%w_]*)")
        if macro ~= nil then
          if line:sub(#macro + 1, #macro + 1) == "(" then
            return unreadable_header()
          end
          macros[#macros + 1] = macro
        end
      end
      if not through then
        if name == nil or name == "" then
          return unreadable_header()
        end
        local at = resolved(reader, path, name, quoted)
        if at ~= nil then
          found[#found + 1] = at
        else
          system[#system + 1] = name
        end
      end
    elseif word == "define" then
      local name, rest = joined:match("^[ \t]+([%a_][%w_]*)([^\n]*)", after)
      if name ~= nil and rest ~= nil then
        if rest:sub(1, 1) == "(" then
          defines[#defines + 1] = { name = name, kind = "other", text = "" }
        else
          defines[#defines + 1] = definition(name, rest)
        end
      end
    end
  end
  if joined:find("__has_include", 1, true) ~= nil then
    -- Record literal names passed to `__has_include`, directly or through a wrapper macro; any other use is not read.
    -- Checking whether the compiler supports `__has_include` at all is fixed by the pinned compiler.
    local wrappers: mut {string: boolean} = { __has_include = true }
    local wrapper_defines = 0
    for wrapper in joined:gmatch("#%s*define%s+([%a_][%w_]*)%s*%(%s*[%a_][%w_]*%s*%)%s*__has_include%s*%(%s*[%a_][%w_]*%s*%)") do
      wrappers[wrapper] = true
      wrapper_defines = wrapper_defines + 1
    end
    local asked = 0
    for wrapper in pairs(wrappers) do
      for open, written in joined:gmatch("[^%w_]" .. wrapper .. "%s*%(%s*([<\"])([^>\"\n]*)[>\"]%s*%)") do
        probes[#probes + 1] = open .. (written or "")
        if wrapper == "__has_include" then
          asked = asked + 1
        end
      end
    end
    local tested = 0
    for _ in joined:gmatch("defined%s*%(?%s*__has_include%s*%)?") do
      tested = tested + 1
    end
    for _ in joined:gmatch("#%s*ifn?def%s+__has_include") do
      tested = tested + 1
    end
    if count_of(joined, "__has_include") ~= asked + wrapper_defines + tested then
      return unreadable_header()
    end
  end
  return { hash = Hash.hex_sha256(text), found = found, system = system, macros = macros, defines = defines,
    probes = probes, unreadable = false }
end

--- Returns the parsed header at `path`, reading it once and caching the result.
local function header_of(reader: inputs.Reader, path: string): inputs.Header
  local kept = reader.held[path]
  if kept ~= nil then
    return kept
  end
  local header = read_header(reader, path)
  reader.held[path] = header
  return header
end

--- Returns the target strings that macro `name` can expand to in `defines`, recording whether each was written with
--- `"` and following alias macros. Returns nil if any definition is neither a string nor an alias, or if the alias
--- chain is too long.
local function targets_of(defines: {string: {inputs.Define}}, name: string, depth: integer): {inputs.Target}?
  if depth > 8 then
    return nil
  end
  local out: mut {inputs.Target} = {}
  for _, d in ipairs(defines[name] or {}) do
    if d.kind == "string" or d.kind == "angle" then
      out[#out + 1] = { quoted = d.kind == "string", text = d.text }
    elseif d.kind == "alias" then
      local through = targets_of(defines, d.text, depth + 1)
      if through == nil then
        return nil
      end
      for _, t in ipairs(through) do
        out[#out + 1] = t
      end
    else
      return nil
    end
  end
  return out
end

--- Returns `path` with each directory that a `..` climbs out of removed. An included name can climb
--- (`../../internal.h`).
local function climbed(path: string): string
  while true do
    local shorter, count = path:gsub("/[^/]+/%.%./", "/", 1)
    if count == 0 then return path end
    path = shorter
  end
end

function inputs.key(reader: inputs.Reader, file: string, command: {string}, install: string): string?, {string}
  local entries: mut {string} = {}
  local seen: mut {string: boolean} = {}
  local stack: mut {string} = { file }
  seen[file] = true
  local defines: mut {string: mut {inputs.Define}} = {}
  local function define(d: inputs.Define)
    local list = defines[d.name] or {}
    defines[d.name] = list
    list[#list + 1] = d
  end
  for _, d in ipairs(reader.defined) do
    define(d)
  end
  -- The macros included through, by the file that includes through them.
  local pending: mut {inputs.Pending} = {}
  -- What the probes found.
  local probed: mut {string: boolean} = {}
  local pending_seen: mut {string: boolean} = {}
  while true do
    while #stack > 0 do
      local path = table.remove(stack) or file
      local header = header_of(reader, path)
      if header.unreadable then
        return nil, {}
      end
      entries[#entries + 1] = keyed(reader, path) .. "=" .. header.hash
      for _, name in ipairs(header.system) do
        if seen["<" .. name] == nil then
          seen["<" .. name] = true
          entries[#entries + 1] = "<" .. name
        end
      end
      for _, d in ipairs(header.defines) do
        define(d)
      end
      for _, written in ipairs(header.probes) do
        local at = resolved(reader, path, written:sub(2), written:sub(1, 1) == '"')
        if at ~= nil then probed[at] = true end
        local mark = "has " .. written .. "=" .. (if at ~= nil then keyed(reader, at) else "-" end)
        if seen[mark] == nil then
          seen[mark] = true
          entries[#entries + 1] = mark
        end
      end
      for _, macro in ipairs(header.macros) do
        local id = path .. "\0" .. macro
        if pending_seen[id] == nil then
          pending_seen[id] = true
          pending[#pending + 1] = { path = path, macro = macro }
        end
      end
      for _, next_path in ipairs(header.found) do
        if seen[next_path] == nil then
          seen[next_path] = true
          stack[#stack + 1] = next_path
        end
      end
    end
    -- Each macro include resolves to what the headers read so far define it as. Any definition read later is found in
    -- the next round.
    local grew = false
    local marks: mut {string} = {}
    for _, entry in ipairs(pending) do
      local from, macro = entry.path, entry.macro
      local targets = targets_of(defines, macro, 0)
      if targets == nil then
        return nil, {}
      end
      -- A macro defined nowhere (a word of a comment, a branch that is not taken) names no header.
      local mark = keyed(reader, from) .. " macro " .. macro .. "="
      for _, t in ipairs(targets) do
        local at = resolved(reader, from, t.text, t.quoted)
        mark = mark .. (if t.quoted then '"' else "<" end) .. t.text .. ">" .. (if at ~= nil then keyed(reader, at) else "-" end) .. ";"
        if at ~= nil and seen[at] == nil then
          seen[at] = true
          stack[#stack + 1] = at
          grew = true
        end
      end
      marks[#marks + 1] = mark
    end
    -- A newly found header can define macros that change what earlier macros expand to, so record marks only from a
    -- round that finds no new headers.
    if not grew then
      for _, mark in ipairs(marks) do
        entries[#entries + 1] = mark
      end
      break
    end
  end
  local read: mut {string} = {}
  for path in pairs(probed) do
    seen[path] = true
  end
  for path in pairs(seen) do
    -- A name of `<` is a header of the compiler's own, and one of `has` a probe.
    if path:sub(1, 1) == "/" then
      local plain = climbed(path)
      read[#read + 1] = if String.starts_with(plain, reader.root .. "/") then plain:sub(#reader.root + 2) else plain end
    end
  end
  table.sort(entries, function(a: string, b: string): boolean return a < b end)
  return Hash.hex_sha256("c inputs 3\0" .. install .. "\0" .. table.concat(command, "\0") .. "\0" ..
      table.concat(entries, "\0")), read
end

return inputs
