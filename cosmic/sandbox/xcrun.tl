--- How macOS's xcrun shims (/usr/bin's git, python3, make, clang, ...) find the tool they run: which developer
--- directory is chosen, and the tool and SDK in it. A sandboxed start runs that tool in the shim's place
--- ([`Sandbox.xcrun_start`]). The rules are Apple's; testdata/xcrun holds what a Mac's own commands answered.
---
--- @tree

local sys = require("cosmic.sys")

local record Xcrun
  --- What an xcrun shim starts as under a policy ([`Xcrun.start`]).
  record Start
    --- The developer directory's tool the shim runs, by its real path.
    tool: string
    --- The SDKROOT xcrun would set for it; nil where the environment names
    --- one already or the developer directory holds no macOS SDK.
    sdkroot?: string
    --- When the start is a script whose `#!` interpreter is a shim (named directly or found by /usr/bin/env), this
    --- holds what the tool's argv starts with ahead of the script's arguments. It matches how the kernel and env
    --- would run the shim: the interpreter as the `#!` line names it (or the name, for env), the line's words, and
    --- the script as given. Nil for the shim itself, whose argv is kept.
    argv?: {string}
  end
end

--- The link `xcode-select -s` makes to the developer directory it chose.
local CHOSEN <const> = "/var/db/xcode_select_link"

--- The library a shim loads from its developer directory.
local LIBRARY <const> = "/usr/lib/libxcrun.dylib"

--- The developer directories Apple's tools look for, in order, where no one ran `xcode-select -s`: Xcode's, then the
--- Command Line Tools'. One counts only if it holds [`LIBRARY`], so an Xcode.app left without its tools is passed over.
local DEFAULTS <const>: {string} = { "/Applications/Xcode.app/Contents/Developer", "/Library/Developer/CommandLineTools" }

--- Returns the developer directory where xcrun finds tools: `env`'s DEVELOPER_DIR as given, else the real path of
--- the one xcode-select chose (/var/db/xcode_select_link), else of Xcode's in /Applications, else of the Command
--- Line Tools'. Returns nil if DEVELOPER_DIR is not an absolute path, or if none of these exists. With no
--- DEVELOPER_DIR this is the real path of what `xcode-select -p` answers, without starting it. A link that leads
--- nowhere counts as none, as it does there (seen on a macOS 15 runner, 2026-12-31).
function Xcrun.developer_dir(env?: {string:string}): string?
  local developer = if env ~= nil then env["DEVELOPER_DIR"] else nil end
  if developer ~= nil then
    if developer:sub(1, 1) == "/" then return developer end
    return nil
  end
  local chosen, _ = sys.realpath(CHOSEN)
  if chosen ~= nil then return chosen end
  for _, at in ipairs(DEFAULTS) do
    local library, _ = sys.realpath(at .. LIBRARY)
    if library ~= nil then
      local real, _ = sys.realpath(at)
      return real
    end
  end
  return nil
end

--- Returns whether `real` (a real path) and every directory above it are owned by root and not writable by group or
--- others. This identifies files only root could have placed, like the Command Line Tools.
local function root_held(real: string): boolean
  local at = real
  while true do
    local found, _ = sys.stat(at)
    if found == nil or found.uid ~= 0 or (found.mode & 18) ~= 0 then return false end
    if at == "/" then return true end
    at = at:match("^(.*)/[^/]*$") or "/"
    if at == "" then at = "/" end
  end
end

--- Returns the real path of the tool that the xcrun shim `name` runs, searched in [`Xcrun.developer_dir`]'s usr/bin
--- and then its default toolchain's usr/bin. The file must be a program anyone can execute. Returns nil if no such tool
--- is found.
function Xcrun.tool(name: string, env?: {string:string}): string?
  local developer = Xcrun.developer_dir(env)
  if developer == nil then return nil end
  for _, at in ipairs({ developer .. "/usr/bin/" .. name,
      developer .. "/Toolchains/XcodeDefault.xctoolchain/usr/bin/" .. name }) do
    local real, _ = sys.realpath(at)
    if real ~= nil then
      local found, _ = sys.stat(real)
      if found ~= nil and found.kind == "file" and (found.mode & 73) == 73 then return real end
    end
  end
  return nil
end

--- Returns what the xcrun shim at `real` needs in its place ([`Xcrun.Start`]), or nil if no tool in `env`'s
--- developer directory can stand for it.
function Xcrun.start(real: string, env?: {string:string}): Xcrun.Start?
  local tool = Xcrun.tool(assert(real:match("[^/]+$")), env)
  if tool == nil then return nil end
  if env ~= nil and env["DEVELOPER_DIR"] ~= nil and not root_held(tool) then return nil end
  if env ~= nil and env["SDKROOT"] ~= nil then return { tool = tool } end
  local developer = assert(Xcrun.developer_dir(env), "Xcrun.tool found a developer directory")
  for _, sdk in ipairs({ developer .. "/SDKs/MacOSX.sdk",
      developer .. "/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk" }) do
    local found, _ = sys.realpath(sdk)
    if found ~= nil then return { tool = tool, sdkroot = found } end
  end
  return { tool = tool }
end

return Xcrun
