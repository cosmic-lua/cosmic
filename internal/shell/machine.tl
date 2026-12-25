--- What the machine under the shell is, and what it cannot do.

local Env = require("cosmic.env")
local process = require("internal.cosmic.process")
local sys = require("cosmic.sys")

local record Machine
end

local named, _ = sys.uname()
local in_wasm <const> = named ~= nil and named.sysname == "wasi"
local served <const> = if in_wasm then Env.get("COSMIC_SHELL_PAGE") or "" else "" end

--- Whether the shell runs as WebAssembly, where a file has no owner, and its directory no links that last.
function Machine.in_wasm(): boolean
  return in_wasm
end

--- Whether a web page itself runs this shell, as its terminal. One that a program there started is not such a shell.
function Machine.in_page(): boolean
  return served ~= ""
end

--- The names of the programs the page runs, with a space between two.
function Machine.page_programs(): string
  return served
end

--- Has a write that nothing reads fail, where it would end this process, which holds every command that runs.
function Machine.outlive_readers()
  if not in_wasm then local _, _, _ = process.ignore_sigpipe() end
end

--- The longest wait for a word from a named pipe before the shell looks again whether its writers left; nil where that
--- wakes the one that waits. On macOS it does not: only a read says so.
function Machine.pipe_wait(): integer?
  return if named ~= nil and named.sysname == "Darwin" then 50000000 else nil end
end

--- The process that started this one; 0 where there is none to name.
function Machine.parent(): integer
  return if in_wasm then 0 else sys.getppid() end
end

--- The mask that takes permissions from new files.
function Machine.umask(): integer
  if in_wasm then return 18 end
  local mask = sys.umask(0)
  local _ = sys.umask(mask)
  return mask
end

return Machine
