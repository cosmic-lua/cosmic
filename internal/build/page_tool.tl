--- Manages the tool for cosmic's own tree in a web page, where cosmic runs as wasm (doc/design.md, "A fourth core")
--- and there is no zig. A clone made in the page has no tool yet, and [`bin/zig`] cannot boot one. The cosmic that
--- the page runs carries a complete database. A copy of it is placed where a boot writes the tree's tool
--- ([`internal.build.paths`]'s `tool`), as built from the tree, and runs the command.
---
--- From then on it works like any other tool. If it is older than the tree, it rebuilds itself
--- ([`internal.build.reboot`]) on the page's core, because only zig builds C. A database runs on any core of its
--- time, so the tool is copied again when the page has a different core than the one it was copied on.

local build_paths = require("internal.build.paths")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local log = require("internal.build.logger").log
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local tree = require("internal.build.tree")
local Wasm = require("internal.cosmic.wasm")

local record page_tool
end

--- Returns the name the page's host gives its core, or "" if the host does not provide one.
local function core(): string
  local named, _ = Fs.read("/dev/process/core")
  return named or ""
end

--- Returns true if `root` holds cosmic's own sources, checking the two files a tool is built from.
local function is_cosmic(root: string): boolean
  for _, file in ipairs({ "core/main.c", "cmd/cosmic/main.tl" }) do
    local status, _ = Fs.status(root .. "/" .. file)
    if status == nil or not status.exists or status.is_dir then return false end
  end
  return true
end

--- Copies the database at `own` to `tool` as the tool for `root`. Returns nil on success, or an error message if it
--- fails.
function page_tool.put(own: string, root: string, tool: string): string?
  local built, built_trouble = tree.built_from(root)
  if built == nil then return built_trouble end
  local database, read_trouble = Fs.read(own)
  if database == nil then return tostring(read_trouble) end
  local made, made_trouble = Fs.mkdirs(Fs.dirname(tool))
  if not made then return tostring(made_trouble) end
  local part = tool .. ".part"
  local written, write_trouble = Fs.write(part, database, 0x1ed)
  if not written then return tostring(write_trouble) end
  local db, open_trouble = Sqlite.open(part, { writable = true, create = false })
  if db == nil then return tostring(open_trouble) end
  local marked, mark_trouble = db:run("INSERT OR REPLACE INTO meta (key, value) VALUES ('built_from', ?1)",
    { { text = built } })
  local closed, close_trouble = db:close()
  if not marked then return tostring(mark_trouble) end
  if not closed then return tostring(close_trouble) end
  local moved, move_trouble = Fs.rename(part, tool)
  if not moved then return tostring(move_trouble) end
  return nil
end

--- In a page and in cosmic's own tree at `root`, replaces this process with the tree's own tool running `argv`,
--- placing the tool there first if it is missing. Returns nil to continue anywhere else or when this process is
--- already that tool. On failure, logs the reason and returns an exit code to return immediately.
function page_tool.enter(root: string, argv: {string}): integer?
  if not Wasm.here or not is_cosmic(root) then return nil end
  -- A host with no processes has no process to become the tool.
  local running, _ = Proc.executable()
  if running == nil then return nil end
  local own, own_trouble = tree.own_tool(root)
  if own == true then return nil end
  if own == nil then
    log:complain(own_trouble)
    return 5
  end
  local tool = build_paths.resolve(root).tool
  local beside, here = tool .. ".core", core()
  local status, status_trouble = Fs.status(tool)
  if status == nil then
    log:complain(tostring(status_trouble))
    return 5
  end
  local put_on, _ = Fs.read(beside)
  if not status.exists or put_on ~= here then
    local trouble = page_tool.put(running, root, tool)
    if trouble == nil then
      local noted, note_trouble = Fs.write(beside, here)
      if not noted then trouble = tostring(note_trouble) end
    end
    if trouble ~= nil then
      log:complain("the tool of " .. root .. ": " .. trouble)
      return 3
    end
  end
  local arguments: mut {string} = { tool }
  for _, argument in ipairs(argv) do
    arguments[#arguments + 1] = argument
  end
  log:complain(tostring(Proc.exec(arguments)))
  return 3
end

--- The environment variable that identifies the process started anew by a file run after its build
--- ([`page_tool.anew`]).
local ANEW = "COSMIC_RUN_BUILT"

--- In a page, replaces this process (a file run that has just built its program) with a new process using the same
--- command line `argv`, which finds that build and runs it. A WebAssembly program's memory only grows, so without
--- this the program keeps the memory the build used (about 30 MiB) for as long as it runs. Returns if not in a page,
--- if this process was already restarted this way, or if it cannot start; the caller then runs the program itself.
function page_tool.anew(argv: {string})
  if not Wasm.here or Env.get(ANEW) == tostring(Proc.pid()) then return end
  local running, _ = Proc.executable()
  if running == nil then return end
  local arguments: mut {string} = { running }
  for _, argument in ipairs(argv) do
    arguments[#arguments + 1] = argument
  end
  local environment = Env.all()
  environment[ANEW] = tostring(Proc.pid())
  local _ = Proc.exec(arguments, { env = environment })
end

--- Removes the environment variable set by [`page_tool.anew`] so the program about to run does not see it.
function page_tool.started()
  local _, _ = Env.set(ANEW)
end

return page_tool
