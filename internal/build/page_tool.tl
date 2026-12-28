--- The tool of cosmic's own tree in a web page, where cosmic runs as wasm (doc/design.md, "A fourth core") and there is
--- no zig: a clone made in the page has no tool yet, and [`bin/zig`] can boot none. The cosmic the page runs carries a
--- whole database, so a copy of it is put where a boot writes the tree's tool ([`internal.build.paths`]' `tool`), as
--- built from the tree, and runs the command. From there on it is a tool like another's: older than the tree, it
--- rebuilds itself ([`internal.build.reboot`]), on the core of the page, since only zig builds C. A database runs on any
--- core of its time, so the tool is put there again once the page has another core than it was put there on.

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

--- What the page's host names its core by; "" where it has no word of it.
local function core(): string
  local named, _ = Fs.read("/dev/process/core")
  return named or ""
end

--- Whether `root` holds cosmic's own sources, by the two a tool is built from.
local function is_cosmic(root: string): boolean
  for _, file in ipairs({ "core/main.c", "cmd/cosmic/main.tl" }) do
    local status, _ = Fs.status(root .. "/" .. file)
    if status == nil or not status.exists or status.is_dir then return false end
  end
  return true
end

--- Writes the database at `own` at `tool` too, as the tool of `root`. Nil when done, else why not.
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

--- In a page and in cosmic's own tree at `root`, replaces this process with the tree's own tool running `argv`, which it
--- first puts there where there is none. Nil to go on: anywhere else, and where this is that tool. An exit code to
--- return at once, having said why, where it cannot.
function page_tool.enter(root: string, argv: {string}): integer?
  if not Wasm.here or not is_cosmic(root) then return nil end
  -- A host with no processes has none to become the tool.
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

--- The variable that names the process a file run started anew after its build ([`page_tool.anew`]).
local ANEW = "COSMIC_RUN_BUILT"

--- In a page, replaces this process, a file run that has just built its program, with one of the same command line `argv`,
--- which finds that build and runs it. The memory of a WebAssembly program only grows: without this the program keeps what
--- the build took for as long as it runs, some 30 MiB. Returns where there is no page, where this process is already one
--- started so, and where it cannot start: the caller then runs the program itself.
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

--- Takes the word of [`page_tool.anew`] out of the environment, which the program that runs now would find there.
function page_tool.started()
  local _, _ = Env.set(ANEW)
end

return page_tool
