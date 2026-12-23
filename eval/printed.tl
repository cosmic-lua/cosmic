--- Where the text that an agent's tools printed for its model came from: each `cosmic` verb, reading files, git, a
--- refusal of the checker, or anything else. The sources of a snippet are read off its code, so a snippet with two
--- sources has its text split evenly between them: a share says where to look, and is not an exact count.

local record Printed
  --- The source of what the pinned release says, which a checkout builds with and which may be newer than its tree.
  PINNED: string
end

Printed.PINNED = "pinned release"

--- The verbs a command may name after `cosmic`: any other word after it is prose or a path.
local VERBS <const>: {string: boolean} = {
  build = true, check = true, docs = true, fix = true, help = true, json = true, sql = true, test = true, todos = true,
  uses = true,
}

--- The helpers of [`cosmic.agent.host`] that do what a verb or a command does, by the source they count as.
local HELPERS <const>: {string: string} = {
  check = "cosmic check", declaration = "cosmic docs", docs = "cosmic docs", modules = "cosmic docs", test = "cosmic test",
  unused = "cosmic uses", uses = "cosmic uses",
}

--- The programs of a command that print files or their names.
local READERS <const>: {string: boolean} = {
  awk = true, cat = true, diff = true, find = true, grep = true, head = true, less = true, ls = true, nl = true, rg = true,
  sed = true, tail = true, wc = true,
}

--- The names in `found`, sorted; "other" alone where there are none.
local function named(found: {string: boolean}): {string}
  local sources: mut {string} = {}
  for source in pairs(found) do
    sources[#sources + 1] = source
  end
  if #sources == 0 then return { "other" } end
  table.sort(sources)
  return sources
end

--- Adds the sources of the shell commands in `code` to `found`: a command's own text, or a snippet that quotes one.
local function add_commands(found: mut {string: boolean}, code: string)
  -- A program starts its command, or follows an operator.
  for word in ("\n" .. code):gmatch("[\"'%[%(|;&\n%s]%s*(%l+)%f[^%w_./-]") do
    if READERS[word] == true then found["files"] = true end
    if word == "git" then found["git"] = true end
  end
end

local function add_verbs(found: mut {string: boolean}, code: string)
  -- bin/cosmic-bootstrap, or the release it starts, whose name is cosmic- and a hash.
  for verb in code:gmatch("%f[%w_]cosmic%-[%w*]+[\"']?%s+(%l+)") do
    if verb == "docs" or verb == "help" or verb == "sql" then found[Printed.PINNED] = true end
  end
  for verb in code:gmatch("%f[%w_]cosmic%s+(%l+)") do
    if VERBS[verb] == true then found["cosmic " .. verb] = true end
  end
end

--- The sources of the shell command `command`, as [`Printed.sources`] says a snippet's.
function Printed.of_command(command: string): {string}
  local found: mut {string: boolean} = {}
  add_verbs(found, command)
  add_commands(found, command)
  return named(found)
end

--- The sources of the snippet `code`, sorted; "other" alone where it names none.
function Printed.sources(code: string): {string}
  local found: mut {string: boolean} = {}
  add_verbs(found, code)
  for name in code:gmatch("%f[%w_]Host%.([%l_]+)") do
    local source = HELPERS[name]
    if source ~= nil then
      found[source] = true
    elseif name:sub(1, 4) == "git_" then
      found["git"] = true
    end
  end
  if code:find("%f[%w_]Fs%.read%f[^%w_]") ~= nil or code:find("%f[%w_]Shell%.%l") ~= nil then
    found["files"] = true
  end
  if code:find("%f[%w_]Host%.bash%f[^%w_]") ~= nil then
    add_commands(found, code)
  end
  return named(found)
end

--- Adds the size in bytes of `text` to `into`, split evenly between `sources`.
function Printed.share(into: mut {string: integer}, sources: {string}, text: string)
  local share = #text // #sources
  for i, source in ipairs(sources) do
    -- The first takes what does not divide, so the shares add up to the text.
    into[source] = (into[source] or 0) + share + (if i == 1 then #text % #sources else 0 end)
  end
end

--- Adds the size in bytes of `text`, what the model was shown of one call of `tool` with `code`, to `into` by source.
function Printed.add(into: mut {string: integer}, tool: string, code: string, text: string)
  local sources: {string} = { tool }
  if tool == "run" then
    sources = if text:find("The checker refused the snippet", 1, true) == 1 then { "refusal" } else Printed.sources(code) end
  end
  Printed.share(into, sources, text)
end

return Printed
