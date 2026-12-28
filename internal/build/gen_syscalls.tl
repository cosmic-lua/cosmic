--- Generates the syscall table declaration from its header.
---
--- [`core/syscalls.h`] carries one annotation block per call, in the LuaCATS grammar, followed by the macro that
--- names it. This module turns those blocks into the Teal record the rest of the tree checks against, using each
--- block's prose as the doc comment `cosmic docs` shows. It refuses a call whose block is missing a slot, so a
--- binding cannot exist without its type.

local String = require("cosmic.string")
local AnalysisSchema = require("lang.analysis_schema")
local plural = require("lang.plural")

local record Parameter
  name: string
  kind: string
  optional: boolean
  description: string
end

local record Result
  kind: string
  name: string
  description: string
end

local record Call
  name: string
  mut summary: string
  --- Every prose line of the block, in order: the summary is the first.
  mut prose: mut {string}
  parameters: mut {Parameter}
  results: mut {Result}
  --- The header line of the macro that names it.
  mut line: integer
end

local record Field
  name: string
  kind: string
  description: string
  line: integer
end

local record Class
  mut name: string
  --- True if the class is a userdata (`@class Name: userdata`) rather than a table. For a userdata, its `fun(...)`
  --- fields are methods, and those named `__*` are metamethods.
  mut userdata: boolean
  mut summary: string
  mut prose: mut {string}
  fields: mut {Field}
  --- The header line of its `@class` tag.
  mut line: integer
end

--- One string an `@alias` admits (`---| "file" # a regular file`).
local record Member
  value: string
  description: string
end

--- A set of strings a header names (`@alias Name` and a `---|` line
--- per member), declared as a Teal enum, so a value outside it is a
--- compile error rather than a comparison that is never true.
local record Alias
  mut name: string
  mut prose: mut {string}
  members: mut {Member}
  --- The header line of its `@alias` tag.
  mut line: integer
end

--- Everything one read of the header found: its calls, its classes and
--- its aliases.
local record Declarations
  calls: {Call}
  classes: {Class}
  aliases: {Alias}
end

--- A module declaration target: the header path, the record name, and the opening doc comment.
local record Target
  header: string
  record_name: string
  summary: {string}
end

--- A header, and the import path its declaration goes by.
local record Derivation
  path: string
  target: Target
end

local record generator
  Target: Target
  Derivation: Derivation
  mut targets: {Derivation}
  Parameter: Parameter
  Result: Result
  Call: Call
  Field: Field
  Class: Class
  Member: Member
  Alias: Alias
  Declarations: Declarations

  --- What [`generator.prechecked`] finds before a boot.
  record Prechecked
    --- The first header's refusal, naming the header, or nil if none.
    refused: string?
    --- A line for each binding that takes a descriptor and has no case
    --- in core/artifact_fd_test.tl.
    notes: {string}
  end
end

--- Returns true if a binding's parameter, by its name or description, is a descriptor of this process: `fd`, `fds`,
--- `dirfd`, `sock`, `*_fd`, `*_fds`, a standard stream (`stdin`, `stdout`, `stderr`), or a parameter described as
--- "the descriptor", "the descriptors" or "the open descriptor". internal/build/c/rules.tl holds each such argument
--- to core/check.h's refusal of the artifact's retained descriptor.
local function named_descriptor(name: string, description: string): boolean
  local said = description:lower()
  return name == "fd" or name == "fds" or name == "dirfd" or name == "sock" or
    name:match("_fds?$") ~= nil or
    name == "stdin" or name == "stdout" or name == "stderr" or
    said:match("^the descriptors?[%s,;:]") ~= nil or said:match("^the descriptors?$") ~= nil or
    said:match("^the open descriptor") ~= nil
end

function generator.descriptor(parameter: Parameter): boolean
  return named_descriptor(parameter.name, parameter.description)
end

--- Returns true if `field` is a descriptor of this process, by the same words as [`generator.descriptor`]. A binding
--- that takes the class reads the descriptor from a table (core/check.h's `cosmic_argfd`), so
--- core/artifact_fd_test.tl walks each descriptor field. A method (a `fun(...)` field, read as `function(...)`) is
--- not one: it returns a descriptor and takes none.
function generator.descriptor_field(field: Field): boolean
  return not field.kind:match("^function%(") and named_descriptor(field.name, field.description)
end

--- Returns the return type of a fallible call whose `results` start with `boolean` or `T?`: the value alone, or the
--- failure and its reason. Splitting into two lists ensures a reason is never read as present when the call succeeds.
local function alternatives(results: {string}): string
  local first = results[1]!
  local failed: mut {string} = { if first == "boolean" then "false" else "nil" end }
  for i = 2, #results do
    failed[#failed + 1] = results[i]
  end
  local value = if first == "boolean" then "true" else first:sub(1, -2) end
  return "(" .. value .. ") | (" .. table.concat(failed, ", ") .. ")"
end

--- Converts a LuaCATS type in `text` to a Teal type. The two agree on everything this header uses except unions and
--- functions. Because a field's type is one word, `fun(self:Socket):boolean,string` has no spaces and becomes
--- `function(self: Socket): boolean, string`. A function that returns a value, a string and an integer is fallible
--- like a call and uses [`alternatives`]. A function with other alternatives writes them itself, such as
--- `fun(self:Lookup):(string,string,integer)|(nil)`.
local function teal_type(text: string): string
  if text:sub(1, 4) == "fun(" then
    local spaced = text:sub(4):gsub("([^,%(%)%s|]+)|nil", "%1?"):gsub(":", ": "):gsub(",", ", "):gsub("%)|%(", ") | (")
    local parameters, returned = spaced:match("^(%b()): (.*)$")
    local first = if returned ~= nil then returned:match("^([^,()]+), string, integer$") else nil end
    if parameters ~= nil and first ~= nil and (first == "boolean" or first:sub(-1) == "?") then
      return "function" .. parameters .. ": " .. alternatives({ first, "string", "integer" })
    end
    return "function" .. spaced
  end
  local parts: mut {string} = {}
  for piece in text:gmatch("[^|]+") do
    parts[#parts + 1] = piece
  end
  -- A type that may be nil is written with `?`, as the grammar has it.
  local first = parts[1]
  if #parts == 2 and parts[2] == "nil" and first ~= nil then
    return first .. "?"
  end
  return table.concat(parts, " | ")
end

--- Returns the annotation lines of a block `comment` starting on header line `first`, with the comment decoration
--- removed, and the header line number of each annotation line. Both tables are empty if `comment` is not an
--- annotation.
local function annotation_lines(comment: string, first: integer): {string}, {integer}
  local lines: mut {string} = {}
  local at: mut {integer} = {}
  local offset = 0
  for line in String.lines(comment) do
    local text = line:match("^%s*%*?%s?(.*)$") or line
    text = text:gsub("%s+$", "")
    if text:sub(1, 3) == "---" then
      lines[#lines + 1] = text:sub(4)
      at[#at + 1] = first + offset
    end
    offset = offset + 1
  end
  return lines, at
end

--- Returns `lines` without the blank lines at either end.
local function trimmed(lines: mut {string}): mut {string}
  local first, last = 1, #lines
  while first <= last and lines[first] == "" do
    first = first + 1
  end
  while last >= first and lines[last] == "" do
    last = last - 1
  end
  local kept: mut {string} = {}
  for i, line in ipairs(lines) do
    if i >= first and i <= last then
      kept[#kept + 1] = line
    end
  end
  return kept
end

--- What an annotation line opens: its `tag` (`param`, `return`, ...) and
--- the `rest` of the line after it.
local record Tag
  tag: string
  rest: string
end

--- Returns the tag that `line` opens, or nil if `line` opens no tag.
local function tagged(line: string): Tag?
  local tag, rest = line:match("^@(%a+)%s+(.*)$")
  if tag == nil or rest == nil then
    return nil
  end
  return { tag = tag, rest = rest }
end

local function parse_call(name: string, lines: {string}): Call?, string
  local call: Call = {
    name = name,
    summary = "",
    prose = {},
    parameters = {},
    results = {},
    line = 0,
  }
  for _, line in ipairs(lines) do
    local opened = tagged(line)
    local tag = if opened ~= nil then opened.tag else nil end
    local rest = if opened ~= nil then opened.rest else "" end

    if tag == "param" then
      local pname, kind, description = rest:match("^([%w_]+)(%??)%s+(.*)$")
      local optional = false
      if pname == nil or description == nil then
        return nil, name .. ": a @param line names no parameter"
      end
      if kind == "?" then
        optional = true
      end
      local ptype, pdescription = description:match("^(%S+)%s*(.*)$")
      if ptype == nil or pdescription == nil then
        return nil, name .. ": parameter '" .. pname .. "' has no type"
      end
      table.insert(call.parameters, {
        name = pname,
        kind = teal_type(ptype),
        optional = optional,
        description = pdescription,
      })
    elseif tag == "return" then
      local kind, rname, description = rest:match("^(%S+)%s+([%w_]+)%s*(.*)$")
      if kind == nil or rname == nil or description == nil then
        return nil, name .. ": a @return line has no type and name"
      end
      table.insert(call.results, {
        kind = teal_type(kind),
        name = rname,
        description = description,
      })
    elseif tag == nil then
      local text = line:gsub("^%s+", "")
      if call.summary == "" then
        call.summary = text
      end
      call.prose[#call.prose + 1] = text
    end
  end
  if call.summary == "" then
    return nil, name .. ": the block says nothing about what it does"
  end
  call.prose = trimmed(call.prose)
  local n = #call.results
  if n ~= 0 and n ~= 1 and n ~= 3 and n ~= 4 then
    return nil, name .. ": declares " .. tostring(n) .. " returns; a syscall is " ..
      "infallible (1), never returns (0), or fallible (3: value, string, " ..
      "integer, and optionally a fourth that a failure may leave out: T|nil)"
  end
  if n == 4 and assert(call.results[4], "four returns were counted").kind:sub(-1) ~= "?" then
    return nil, name .. ": a fallible syscall's fourth return, which only a failure may " ..
      "fill, must be T|nil"
  end
  if n >= 3 then
    local result_one = assert(call.results[1], "three returns were counted")
    local result_two = assert(call.results[2], "three returns were counted")
    local result_three = assert(call.results[3], "three returns were counted")
    local first = result_one.kind
    if first == "boolean?" then
      return nil, name .. ": a fallible syscall's first return is boolean, an " ..
        "effect that fails with false, or a value that fails with nil, " ..
        "never boolean|nil"
    end
    if first ~= "boolean" and first ~= "false" and first:sub(-1) ~= "?" then
      return nil, name .. ": a fallible syscall's first return is boolean, " ..
        "a value that fails with nil (T|nil), or false for a call that returns only when it fails"
    end
    if result_two.kind ~= "string" then
      return nil, name .. ": a fallible syscall's second return is the " ..
        "error, which must be string"
    end
    if result_three.kind ~= "integer" then
      return nil, name .. ": a fallible syscall's third return is the " ..
        "error code, which must be integer"
    end
  end
  return call, ""
end

local function parse_class(lines: {string}, at: {integer}): Class?, string
  local class: Class = { name = "", userdata = false, summary = "", prose = {}, fields = {},
    line = 0 }
  for index, line in ipairs(lines) do
    local opened = tagged(line)
    local tag = if opened ~= nil then opened.tag else nil end
    local rest = if opened ~= nil then opened.rest else "" end

    if tag == "class" then
      local name, parent = rest:match("^([%w_]+)(.-)%s*$")
      local is_userdata = parent ~= nil and parent:match("^%s*:%s*userdata$") ~= nil
      if name == nil or parent == nil or (parent ~= "" and not is_userdata) then
        return nil, "a class block names no class, or a parent other than userdata"
      end
      local class_line = assert(at[index], "annotation_lines kept a line for each line")
      class.name = name
      class.userdata = is_userdata
      class.line = class_line
    elseif tag == "field" then
      local fname, kind, description = rest:match("^([%w_]+)%s+(%S+)%s*(.*)$")
      if fname == nil or kind == nil or description == nil then
        return nil, "a @field line names no field"
      end
      local field_line = assert(at[index], "annotation_lines kept a line for each line")
      table.insert(class.fields, {
        name = fname,
        kind = teal_type(kind),
        description = description,
        line = field_line,
      })
    elseif tag == nil then
      local text = line:gsub("^%s+", "")
      if class.summary == "" then
        class.summary = text
      end
      class.prose[#class.prose + 1] = text
    end
  end
  if class.name == "" then
    return nil, "a class block names no class"
  end
  class.prose = trimmed(class.prose)
  if #class.fields == 0 then
    return nil, class.name .. ": the class has no fields"
  end
  return class, ""
end

local function parse_alias(lines: {string}, at: {integer}): Alias?, string
  local alias: Alias = { name = "", prose = {}, members = {}, line = 0 }
  for index, line in ipairs(lines) do
    local opened = tagged(line)
    local tag = if opened ~= nil then opened.tag else nil end
    local rest = if opened ~= nil then opened.rest else "" end

    if tag == "alias" then
      local name = rest:match("^([%w_]+)$")
      if name == nil then
        return nil, "an alias block names no alias, or gives it a type on its own line"
      end
      local alias_line = assert(at[index], "annotation_lines kept a line for each line")
      alias.name = name
      alias.line = alias_line
    elseif line:sub(1, 1) == "|" then
      local value, description = line:match('^|%s*"([%w_]+)"%s*(.*)$')
      if value == nil or description == nil then
        return nil, (if alias.name ~= "" then alias.name else "an alias" end) ..
          ": a member line is not `| \"word\" # what it means`"
      end
      local said = description:match("^#%s*(.*)$")
      if said == nil or said == "" then
        return nil, alias.name .. ": the member \"" .. value .. "\" says nothing about what it means"
      end
      for _, member in ipairs(alias.members) do
        if member.value == value then
          return nil, alias.name .. ": the member \"" .. value .. "\" is listed twice"
        end
      end
      alias.members[#alias.members + 1] = { value = value, description = said }
    elseif tag == nil then
      table.insert(alias.prose, (line:gsub("^%s+", "")))
    else
      return nil, (if alias.name ~= "" then alias.name else "an alias" end) .. ": an alias block takes no @" ..
        tag
    end
  end
  if alias.name == "" then
    return nil, "an alias block names no alias"
  end
  alias.prose = trimmed(alias.prose)
  if #alias.prose == 0 then
    return nil, alias.name .. ": the alias says nothing about what it is"
  end
  if #alias.members == 0 then
    return nil, alias.name .. ": the alias has no members"
  end
  return alias, ""
end

--- Returns true if the `COSMIC_CONSTANT` lines right after a `Constants` class block, starting at `at` in `header`,
--- name exactly the class's fields in order. core/syscalls.c builds the constants table from those lines, so a field
--- without a line would be declared and never set, and a line without a field would be set and never declared.
local function constants_follow(class: Class, header: string,
                                at: integer): boolean, string
  local named: mut {string} = {}
  local from = at
  while true do
    local line_end = header:find("\n", from, true)
    local line = header:sub(from, (line_end or (#header + 1)) - 1)
    local name = line:match("^%s*COSMIC_CONSTANT%(([%w_]+)%)%s*$")
    if name == nil and line:match("^%s*$") == nil then
      break
    end
    if name ~= nil then
      named[#named + 1] = name
    end
    if line_end == nil then
      break
    end
    from = line_end + 1
  end
  for index, field in ipairs(class.fields) do
    if named[index] ~= field.name then
      return false, "Constants: the field " .. field.name .. " has no " ..
        "COSMIC_CONSTANT(" .. field.name .. ") in its place after the block"
    end
  end
  local extra = named[#class.fields + 1]
  if extra ~= nil then
    return false, "Constants: COSMIC_CONSTANT(" .. extra .. ") names no field of the class"
  end
  return true, ""
end

--- Reads every annotated call, class and alias from `header`, the full text of core/syscalls.h. The lists travel
--- together in one record so this fallible read returns two values: the record, or nil and an error message if
--- reading fails.
function generator.read(header: string): Declarations?, string
  local calls: mut {Call} = {}
  local classes: mut {Class} = {}
  local aliases: mut {Alias} = {}
  -- The header line that `position` is on. Requested positions only grow, so newlines are counted from the last
  -- position in one pass instead of from the start each time.
  local counted_to, counted = 1, 0
  local function line_of(position: integer): integer
    if position < counted_to then counted_to, counted = 1, 0 end
    local _, newlines = header:sub(counted_to, position - 1):gsub("\n", "")
    counted_to, counted = position, counted + newlines
    return counted + 1
  end
  local at = 1
  while true do
    local from, to, comment = header:find("/%*(.-)%*/", at)
    if from == nil or to == nil or comment == nil then
      break
    end
    at = to + 1
    local lines, lines_at = annotation_lines(comment, line_of(from))
    if #lines > 0 then
      local tail = header:sub(at, at + 200)
      local name, arity_text =
        tail:match("^%s*COSMIC_SYSCALL%(([%w_]+)%s*,%s*(%d+)%s*%)")
      if name ~= nil then
        local call, trouble = parse_call(name, lines)
        if call == nil then
          return nil, trouble
        end
        call.line = line_of(header:find("COSMIC_SYSCALL", at, true) or at)
        local arity = tonumber(arity_text) or -1
        if #call.parameters ~= arity then
          return nil, name .. ": the header declares an arity of " .. tostring(arity) ..
            " in COSMIC_SYSCALL but the annotation has " ..
            plural.count(#call.parameters, "@param line")
        end
        calls[#calls + 1] = call
      else
        local has_class, has_alias = false, false
        for _, line in ipairs(lines) do
          if line:match("^@class%s") then
            has_class = true
          elseif line:match("^@alias%s") then
            has_alias = true
          end
        end
        if has_class and has_alias then
          return nil, "a block declares both a class and an alias"
        end
        if has_alias then
          local alias, trouble = parse_alias(lines, lines_at)
          if alias == nil then
            return nil, trouble
          end
          aliases[#aliases + 1] = alias
        elseif has_class then
          local class, trouble = parse_class(lines, lines_at)
          if class == nil then
            return nil, trouble
          end
          if class.name == "Constants" then
            local held, held_trouble = constants_follow(class, header, at)
            if not held then
              return nil, held_trouble
            end
          end
          classes[#classes + 1] = class
        end
      end
    end
  end
  if #calls == 0 then
    return nil, "the header declares no calls"
  end
  -- Both become types of one record, so a shared name would be declared twice.
  for _, alias in ipairs(aliases) do
    for _, class in ipairs(classes) do
      if class.name == alias.name then
        return nil, alias.name .. ": names both a class and an alias"
      end
    end
  end
  -- core/syscalls.c registers every COSMIC_CONSTANT in the header. Any COSMIC_CONSTANT outside the block after
  -- `Constants`, where [`constants_follow`] checks it against a field, would be set undeclared.
  local declared = 0
  for _, class in ipairs(classes) do
    if class.name == "Constants" then
      declared = declared + #class.fields
    end
  end
  local _, written = header:gsub("\n%s*COSMIC_CONSTANT%(", "")
  if written ~= declared then
    return nil, "Constants: the header writes " .. plural.count(written, "COSMIC_CONSTANT line") ..
      " for " .. plural.count(declared, "field") .. "; one stands outside the block after `Constants`"
  end
  return { calls = calls, classes = classes, aliases = aliases }, ""
end

--- Appends `lines` to `out` as a doc comment at `indent`, so `cosmic
--- docs` reads the header's own prose rather than a bare signature.
local function comment(out: mut {string}, indent: string, lines: {string})
  for _, line in ipairs(lines) do
    if line ~= "" or #lines > 1 then
      out[#out + 1] = indent .. (if line == "" then "---" else "--- " .. line end)
    end
  end
end

--- Returns the doc comment lines for `call`: its prose, followed by one line for each parameter and result with a
--- description.
local function call_comment(call: Call): {string}
  local lines: mut {string} = {}
  for _, line in ipairs(call.prose) do
    lines[#lines + 1] = line
  end
  for _, p in ipairs(call.parameters) do
    if p.description ~= "" then
      lines[#lines + 1] = "@param " .. p.name .. " " .. p.description
    end
  end
  for _, r in ipairs(call.results) do
    if r.description ~= "" then
      lines[#lines + 1] = "@return " .. r.name .. " " .. r.description
    end
  end
  return lines
end

local function signature(call: Call): string
  local parameters: mut {string} = {}
  for _, p in ipairs(call.parameters) do
    parameters[#parameters + 1] =
      p.name .. (if p.optional then "?" else "" end) .. ": " .. p.kind
  end
  local results: mut {string} = {}
  for _, r in ipairs(call.results) do
    results[#results + 1] = r.kind
  end
  local text = "function(" .. table.concat(parameters, ", ") .. ")"
  local first = results[1]
  if #results >= 3 and first ~= nil and first ~= "false" then
    text = text .. ": " .. alternatives(results)
  elseif #results > 0 then
    text = text .. ": " .. table.concat(results, ", ")
  else
    -- a call with no @return never returns (read rejects any other zero)
    text = text .. ": never"
  end
  return text
end

--- The public syscall table, [`cosmic.sys`].
local syscalls_target: Target = {
  header = "core/syscalls.h",
  record_name = "sys",
  summary = {
    "The syscall table: one C function per call, the same on Linux",
    "and on macOS.",
  },
}

--- The raw process table, [`internal.cosmic.process`], which only
--- cosmic's own tree requires.
local process_target: Target = {
  header = "core/process.h",
  record_name = "process",
  summary = {
    "The raw process table, which only cosmic's own tree requires.",
    "Derived from core/process.h.",
  },
}

--- The raw socket table, [`internal.cosmic.socket`], which only
--- cosmic's own tree requires.
local socket_target: Target = {
  header = "core/socket.h",
  record_name = "socket",
  summary = {
    "The raw socket table, which only cosmic's own tree requires.",
    "Derived from core/socket.h.",
  },
}

--- Every header used to derive a declaration, paired with its module import path.
generator.targets = {
  { path = "cosmic.sys", target = syscalls_target },
  { path = "internal.cosmic.process", target = process_target },
  { path = "internal.cosmic.socket", target = socket_target },
}

--- Returns the Teal declaration for `target` (defaulting to [`cosmic.sys`]) from `header`, the full text of the
--- target's header. Returns nil and an error message if reading `header` fails.
function generator.declaration(header: string, target?: Target): string?, string
  target = target or syscalls_target
  local found, trouble = generator.read(header)
  if found == nil then
    return nil, trouble
  end
  local calls, classes, aliases = found.calls, found.classes, found.aliases

  local out: mut {string} = {}
  for _, line in ipairs(target.summary) do
    out[#out + 1] = "--- " .. line
  end
  out[#out + 1] = AnalysisSchema.binding_tag()
  out[#out + 1] = ""
  out[#out + 1] = "-- Edit the header; this file is written by the build."
  out[#out + 1] = ""
  out[#out + 1] = "local record " .. target.record_name

  -- A class's field may name an alias, so every alias comes first.
  for _, alias in ipairs(aliases) do
    local lines: mut {string} = {}
    for _, line in ipairs(alias.prose) do
      lines[#lines + 1] = line
    end
    lines[#lines + 1] = ""
    for _, member in ipairs(alias.members) do
      lines[#lines + 1] = "- `\"" .. member.value .. "\"`: " .. member.description
    end
    comment(out, "  ", lines)
    out[#out + 1] = "  enum " .. alias.name
    for _, member in ipairs(alias.members) do
      out[#out + 1] = "    \"" .. member.value .. "\""
    end
    out[#out + 1] = "  end"
    out[#out + 1] = ""
  end

  for _, class in ipairs(classes) do
    if class.name ~= "Constants" then
      comment(out, "  ", class.prose)
      out[#out + 1] = "  record " .. class.name
      if class.userdata then out[#out + 1] = "    userdata" end
      for _, field in ipairs(class.fields) do
        comment(out, "    ", { field.description })
        local metamethod = class.userdata and field.name:sub(1, 2) == "__"
        -- A field that may be nil may be left out of a literal.
        local optional = not metamethod and field.kind:sub(-1) == "?" and field.kind:sub(1, 9) ~= "function("
        table.insert(out, "    " .. field.name ..
            (if optional then "?: " .. field.kind:sub(1, -2) else ": " .. field.kind end))
      end
      out[#out + 1] = "  end"
      out[#out + 1] = ""
    end
  end

  for index, call in ipairs(calls) do
    if index > 1 then
      out[#out + 1] = ""
    end
    comment(out, "  ", call_comment(call))
    table.insert(out, "  " .. call.name .. ": " .. signature(call))
  end

  for _, class in ipairs(classes) do
    if class.name == "Constants" then
      out[#out + 1] = ""
      for _, field in ipairs(class.fields) do
        comment(out, "  ", { field.description })
        out[#out + 1] = "  " .. field.name .. ": " .. field.kind
      end
    end
  end

  out[#out + 1] = "end"
  out[#out + 1] = ""
  out[#out + 1] = "return " .. target.record_name
  out[#out + 1] = ""
  out[#out + 1] = "-- Where each declaration above sits in " .. target.header .. ", which"
  out[#out + 1] = "-- `cosmic docs` shows in place of this file's own lines. See"
  out[#out + 1] = "-- `internal.build.derivation`'s `origin_lines`."
  for _, alias in ipairs(aliases) do
    table.insert(out, "-- line " .. alias.name .. " " .. tostring(alias.line))
  end
  for _, class in ipairs(classes) do
    local prefix = ""
    if class.name ~= "Constants" then
      table.insert(out, "-- line " .. class.name .. " " .. tostring(class.line))
      prefix = class.name .. "."
    end
    for _, field in ipairs(class.fields) do
      table.insert(out, "-- line " .. prefix .. field.name .. " " .. tostring(field.line))
    end
  end
  for _, call in ipairs(calls) do
    table.insert(out, "-- line " .. call.name .. " " .. tostring(call.line))
  end
  out[#out + 1] = ""
  return table.concat(out, "\n"), ""
end

--- Returns the keys of the table `name` declared in core/artifact_fd_test.tl's text (`fd_test`), one per line
--- (`  key = ...`), such as its `cases` and the `not_descriptors` it exempts.
local function fd_test_keys(fd_test: string, name: string): {string:boolean}
  local out: mut {string:boolean} = {}
  local block = ("\n" .. fd_test):match("\nlocal " .. name .. "[^\n]*= {\n(.-)\n}\n") or ""
  for key in ("\n" .. block):gmatch("\n  ([%w_]+) = ") do
    out[key] = true
  end
  return out
end

-- TODO: have this module write `mut` on the fields of a binding's table that a program writes (a stand-in's), once
-- a header's `@field` line can say which they are: it writes no `mut`, so a write to a stand-in's field (field_fixed) is
-- refused, and the `checked` markers of the files that use the bindings hold those findings.

--- Checks the binding headers before compiling so an annotation slip costs no zig build. `headers` maps each path in
--- [`generator.targets`] to its header text; missing headers are skipped. The returned `refused` holds the first
--- header's refusal, naming the header. When `fd_test` (the text of core/artifact_fd_test.tl; nil produces no notes)
--- is given, `notes` reports every binding that takes a descriptor ([`generator.descriptor`]) with no case, and every
--- class with a descriptor field ([`generator.descriptor_field`]) in neither `field_cases` nor `unread_classes`,
--- noting that its test fails until it has one.
function generator.prechecked(headers: {string:string}, fd_test?: string): generator.Prechecked
  local cases = if fd_test ~= nil then fd_test_keys(fd_test, "cases") else nil end
  local none: {string:boolean} = {}
  local exempt = if fd_test ~= nil then fd_test_keys(fd_test, "not_descriptors") else none end
  local classes = if fd_test ~= nil then fd_test_keys(fd_test, "field_cases") else none end
  local unread = if fd_test ~= nil then fd_test_keys(fd_test, "unread_classes") else none end
  local notes: mut {string} = {}
  if cases ~= nil and next(cases) == nil then
    notes[#notes + 1] = "core/artifact_fd_test.tl: no `cases` table read from it, so no binding is checked for " ..
      "a case of its own; that test still checks them"
    cases = nil
  end
  local fields_read = next(classes) ~= nil
  if cases ~= nil and not fields_read then
    notes[#notes + 1] = "core/artifact_fd_test.tl: no `field_cases` table read from it, so no class is checked " ..
      "for a case of its own; that test still checks them"
  end
  for _, derivation in ipairs(generator.targets) do
    local path = derivation.target.header
    local header = headers[path]
    if header ~= nil then
      local found, trouble = generator.read(header)
      if found == nil then
        return { refused = path .. ": " .. trouble, notes = notes }
      end
      for _, call in ipairs(found.calls) do
        if cases ~= nil and cases[call.name] == nil and exempt[call.name] == nil then
          for _, parameter in ipairs(call.parameters) do
            if generator.descriptor(parameter) then
              notes[#notes + 1] = path .. ": " .. call.name .. " takes a descriptor (" .. parameter.name ..
                ") and core/artifact_fd_test.tl's `cases` has no case for it; that test fails until it has one"
              break
            end
          end
        end
      end
      for _, class in ipairs(found.classes) do
        if fields_read and classes[class.name] == nil and unread[class.name] == nil then
          for _, field in ipairs(class.fields) do
            if generator.descriptor_field(field) then
              notes[#notes + 1] = path .. ": " .. class.name .. " has a descriptor field (" .. field.name ..
                ") and core/artifact_fd_test.tl's `field_cases` has no case for it; that test fails until it has one"
              break
            end
          end
        end
      end
    end
  end
  return { refused = nil, notes = notes }
end

return generator
