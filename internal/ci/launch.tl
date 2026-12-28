--- How the driver was started, for the code that names the driver's own
--- path or runs a verb of cosmic's: `test`, `cache trim`, a resolver.
---
--- CI runs the driver as a program: internal/ci/stage.tl has the pinned release build cmd/ci in a copy of the driver's
--- directories, beside its main.tl. Such a program's path is its own, and it has no cosmic to run: its
--- [`Proc.relaunch`] starts the driver again. So the cosmic its verbs run on is the one the text beside it names
--- (`<program>.do`), the pinned release.
---
--- A test of internal/ci/ runs the driver the same way, built from the modules the test's own run compiled
--- ([`Fake.build`] of [`cosmic.fake`]) and placed in a copy of the driver's directories, and [`Fake.place`] writes
--- that text.
---
--- A person runs it from source (`bin/cosmic cmd/ci/main.tl`), and the check of the driver on the pinned release does too:
--- its path is the script, Lua's `arg[0]`, and the cosmic its verbs run on is the one that runs it, which
--- [`Proc.relaunch`] and [`Proc.executable`] name.
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")

local record Launch
end

--- The script of a source run; nil in any other process (a host
--- program, a test's worker), which has no `arg` table to index.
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

--- The cosmic a host program of the driver runs its verbs on: the path
--- the text beside the program names. Nil under a source run, and in a
--- process given no such text (a test's worker), where the caller runs
--- [`Proc.relaunch`] or [`Proc.executable`] as before.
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

--- The driver's own path: the script of a source run, or the path of a
--- host program of the driver ([`Launch.cosmic`] names its cosmic). Nil
--- in any other process.
function Launch.driver(): string?
  local path = script()
  if path ~= nil then return path end
  if Launch.cosmic() == nil then return nil end
  local self, _ = Proc.executable()
  return self
end

--- The project of the driver at `path`, its main of cmd/ci/.
function Launch.project(path: string): string
  return Fs.dirname(Fs.dirname(Fs.dirname(path)))
end

return Launch
