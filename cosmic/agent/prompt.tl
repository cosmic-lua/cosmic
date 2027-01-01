--- @public
--- Builds the system prompt for `cosmic agent`, structured like pi's: a role line, one line per tool, tool rules, and
--- project instructions (each AGENTS.md or CLAUDE.md from the root down to the working directory).
---
--- The prompt contains no machine-specific paths, only paths relative to the working directory, so sessions in other
--- directories can reuse the cached prompt. The working directory and MCP servers vary per session and go in a
--- separate block after it ([`Prompt.where`]). Code mode adds no section of its own: what a `run` snippet may do
--- lives in that tool's description, so a session that never runs code pays for little more than the tool itself.

local AgentMcp = require("cosmic.agent.mcp")
local Fs = require("cosmic.fs")
local Data = require("cosmic.agent.prompt_data")
local Text = require("cosmic.agent.prompt_text")
local WhereText = require("cosmic.agent.where_text")
local Json = require("cosmic.json")
local Tools = require("cosmic.agent.tools")

local record Prompt
  --- One file of project instructions.
  record Context
    --- The file's path.
    path: string
    --- What it holds.
    content: string
  end

  --- What a prompt includes besides the project's instructions.
  record Options
    --- Tools offered to the model, each with its line and rules. Defaults to [`Tools.all`], matching an agent.
    tools?: {Tools.Tool}
    --- Whether a snippet may run programs (Host.bash), matching the agent's `commands`. Defaults to false.
    commands?: boolean
    --- The cosmic.* modules a snippet may require, one per line, listed when run is offered. Defaults to
    --- [`Host.modules`] from this binary's docs; use "" for none.
    modules?: string
    --- Where a snippet loads code from, matching the agent's `modules` ([`Worker.Options`]). Defaults to
    --- [`Worker.MODULES`]. Without `cosmic`, the prompt lists no `cosmic.*` modules; with `.`, it says a snippet may
    --- require modules from the working directory; for a `NAME=MODULE`, it says a snippet has NAME without a require.
    loads?: {string}
    --- Branch prefix for the agent's GitHub forge (cosmic.agent.github) when a credential is set. When set, the
    --- prompt explains how a snippet pushes and opens a pull request. Nil when no GitHub credential is set.
    github?: string
    --- Whether a snippet can ask to have a path opened to the sandbox ([`Host.request_access`]).
    requests?: boolean
  end
end

--- Maximum size in bytes read from an instructions file.
local MOST_CONTEXT <const> = 1024 * 1024

--- Reads the instructions file `real` (the resolved path of `path` in `dir`) using [`Prompt.contexts`] rules. Returns
--- nil and a reason if the file is skipped.
local function instructions_at(path: string, real: string, dir: string): string?, string
  local link, _ = Fs.readlink(path)
  if link ~= nil then
    -- A repository can contain any symlink, and the agent reads this file outside the snippet sandbox.
    local tree, _ = Fs.absolute(dir)
    if tree == nil or not Fs.within(real, tree) then return nil, "it links out of its directory" end
    if real:lower():find("%.md$") == nil then
      return nil, "it links to a file that is not a .md file"
    end
  end
  local status, _ = Fs.status(real)
  local st = if status ~= nil then status.stat else nil end
  if st == nil or st.kind ~= "file" then return nil, "it is not a regular file" end
  local body, why = Fs.read(real, MOST_CONTEXT + 1)
  if body == nil then return nil, tostring(why) end
  if #body > MOST_CONTEXT then
    return nil, "it is larger than 1 MiB"
  end
  return body, ""
end

--- Returns the instructions files for `cwd`: in each directory from the root down to `cwd`, its AGENTS.md or, if
--- absent, its CLAUDE.md. Reads a regular file of at most 1 MiB. Follows a link only if it resolves to an `.md` file
--- inside its own directory, so a repository cannot expose a key, a `.env` or a `.git/config` to the model. If
--- `skipped` is given, calls it for each rejected file with the reason. Ignores a link to a file already included
--- without calling `skipped`.
function Prompt.contexts(cwd: string, skipped?: function(line: string)): {Prompt.Context}
  local dirs: mut {string} = {}
  local dir = cwd
  while true do
    table.insert(dirs, 1, dir)
    local up = Fs.dirname(dir)
    if up == dir or up == "" then break end
    dir = up
  end
  local out: mut {Prompt.Context} = {}
  local taken: mut {string: boolean} = {}
  for _, d in ipairs(dirs) do
    for _, name in ipairs({ "AGENTS.md", "CLAUDE.md" }) do
      local path = (if d == "/" then "" else d end) .. "/" .. name
      local real, _ = Fs.absolute(path)
      if real ~= nil then
        if taken[real] == true then break end
        local body, why = instructions_at(path, real, d)
        if body ~= nil then
          out[#out + 1] = { path = path, content = body }
          taken[real] = true
          break
        end
        if skipped ~= nil then skipped(path .. " is not read as instructions: " .. why) end
      end
    end
  end
  return out
end

--- Returns `path` relative to `cwd` when `path` is in `cwd` or an ancestor directory, prefixed with `../` for each
--- level up. Returns `path` unchanged otherwise.
local function seen_from(path: string, cwd: string): string
  local dir = Fs.dirname(path)
  local here, up = (cwd:gsub("(.)/+$", "%1")), ""
  while here ~= dir do
    local parent = Fs.dirname(here)
    if parent == here or parent == "" then return path end
    here, up = parent, up .. "../"
  end
  return up .. Fs.basename(path)
end

--- Returns the session-specific block that follows the cached system prompt. Includes `cwd` and each server in
--- `servers` (its name and purpose, which a snippet loads with `require("mcp.<name>")`). Keeping these out of the
--- system prompt lets sessions share the same cached prompt across directories and server sets.
function Prompt.where(cwd: string, servers?: {AgentMcp.Server}): string
  local named: mut {Data.Server} = {}
  for _, server in ipairs(servers or {}) do
    local about = server.description
    named[#named + 1] = { name = server.name, about = if about ~= nil then (about:gsub("%s+", " ")) else nil end }
  end
  return WhereText.render({ cwd = cwd, servers = if #named > 0 then named else nil end })
end

--- Builds the system prompt for `cwd` with `contexts` as the project instructions (each using its path relative to
--- `cwd`) and the tools from `options`.
-- The words are the text template prompt_text.tmpl (cosmic.template); this fills its record.
function Prompt.build(cwd: string, contexts: {Prompt.Context}, options?: Prompt.Options): string
  local offered = if options ~= nil and options.tools ~= nil then options.tools else Tools.all() end
  local instructions: mut {Data.Instructions} = {}
  for _, c in ipairs(contexts) do
    instructions[#instructions + 1] = { path = seen_from(c.path, cwd), content = c.content }
  end
  local for_model: mut {Tools.Tool} = {}
  local for_code: mut {Data.CodeTool} = {}
  for _, t in ipairs(offered) do
    if Tools.for_model(t) then for_model[#for_model + 1] = t end
    if Tools.for_code(t) then
      local input, _ = Json.encode(t.schema)
      for_code[#for_code + 1] = { name = t.name, about = (t.description:gsub("%s+", " ")), input = input or "{}" }
    end
  end
  local run = Tools.find(for_model, "run") ~= nil
  local given = if options ~= nil then options.loads else nil end
  local Worker = require("cosmic.agent.worker")
  local loads = given or Worker.MODULES
  local cosmic, tree = false, false
  local named: mut {Data.Named} = {}
  for _, word in ipairs(loads) do
    local name, module = Worker.named(word)
    if word == "cosmic" then
      cosmic = true
    elseif word == "." then
      tree = true
    elseif name ~= nil then
      named[#named + 1] = { name = name, module = module }
    end
  end
  local modules: string? = nil
  if run and cosmic then
    -- Read only where run is offered: the docs take a few tens of milliseconds to list.
    if options ~= nil and options.modules ~= nil then
      modules = options.modules
    else
      -- A binary without embedded docs (such as a test binary) raises when reading them; the prompt then lists no
      -- modules.
      local read, listed = pcall(require("cosmic.agent.host").modules)
      modules = if read then listed else nil end
    end
    if modules == "" or (modules ~= nil and modules:find("^host: modules: ") ~= nil) then
      modules = nil
    end
  end
  return Text.render({
    tools = if #for_model > 0 then for_model else nil end,
    code_tools = if #for_code > 0 and run then for_code else nil end,
    commands = run and options ~= nil and options.commands == true,
    run = run,
    tree = run and tree,
    named = if run and #named > 0 then named else nil end,
    cosmic = cosmic,
    instructions = if #instructions > 0 then instructions else nil end,
    modules = modules,
    github = if run and options ~= nil then options.github else nil end,
    requests = run and options ~= nil and options.requests == true,
  })
end

return Prompt
