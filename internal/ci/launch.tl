--- Reports how the driver was started, for code that needs the driver's own path or runs a cosmic verb (`test`,
--- `cache trim`, or a resolver).
---
--- CI runs the driver as a program. internal/ci/stage.tl has the pinned release build cmd/ci in a copy of the
--- driver's directories, beside its main.tl. That program's path is its own, and it has no cosmic to run because
--- [`Proc.relaunch`] starts the driver again. Its verbs run the cosmic named in `<program>.do` beside it, which is
--- the pinned release.
---
--- A test of internal/ci/ runs the driver the same way. It builds the program from the modules compiled by the test's
--- own run ([`Fake.build`] in [`cosmic.fake`]), places it in a copy of the driver's directories, and uses
--- [`Fake.place`] to write `<program>.do`.
---
--- A person runs the driver from source (`bin/cosmic cmd/ci/main.tl`), as does the check of the driver on the pinned
--- release. In a source run, the driver's path is the script in Lua's `arg[0]`, and its verbs run the cosmic that
--- runs it, which [`Proc.relaunch`] and [`Proc.executable`] name.
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")

local record Launch
end

--- Returns the script path for a source run, or nil in any other process (a host program or a test's worker), which
--- has no `arg` table to index.
local function script(): string?
  local indexed, path = pcall(function(): string? return arg[0] end)
  if indexed and path is string then return path end
  return nil
end

--- What [`Launch.cosmic`] found, read once.
local record Found
  mut read: boolean
  mut cosmic?: string
end

local found: Found = { read = false }

--- Returns the path to the cosmic binary that a driver host program runs its verbs on, read from the `.do` file
--- beside the program. Returns nil in a source run or in a process without that file (such as a test's worker); in
--- those cases, the caller uses [`Proc.relaunch`] or [`Proc.executable`].
function Launch.cosmic(): string?
  if not found.read then
    found.read = true
    if script() == nil then
      local self, _ = Proc.executable()
      if self ~= nil then
        local named, _ = Fs.read(self .. ".do")
        if named ~= nil and named ~= "" then found.cosmic = named end
      end
    end
  end
  return found.cosmic
end

--- Returns the driver's own path: the script path in a source run, or the executable path in a driver host program
--- (whose cosmic is named by [`Launch.cosmic`]). Returns nil in any other process.
function Launch.driver(): string?
  local path = script()
  if path ~= nil then return path end
  if Launch.cosmic() == nil then return nil end
  local self, _ = Proc.executable()
  return self
end

--- Returns the project directory for the driver at `path` (its main under cmd/ci/).
function Launch.project(path: string): string
  return Fs.dirname(Fs.dirname(Fs.dirname(path)))
end

return Launch
