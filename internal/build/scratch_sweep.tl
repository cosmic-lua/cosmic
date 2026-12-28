--- Removes scratch directories left in the temporary directory by earlier `cosmic test` runs.
---
--- A worker removes a test's scratch directory ([`internal.build.test_key`]'s `scratch`) when it finishes, unless the
--- test fails. A failed test's directory stays for inspection. A stopped run leaves the scratch directories of the
--- tests it was running. Without this sweep, those directories accumulate: a container that ran many suites held 1428
--- of them (many 166 MB each) when its disk filled.
---
--- A pass runs at the start of each `cosmic test` that holds its checkout's rebuild lock. It removes an entry in the
--- temporary directory only if all of these hold:
---
--- - Its name matches a scratch directory: `cosmic-test-`, then padding `_`s, then mkdtemp's six letters and digits.
--- - It is a directory (not a link) owned by the current user.
--- - It was last modified over a day ago. Its modification time is when the worker created it, not its last use, so
---   this holds only while no worker runs for a day. A test's limit is 10 s by default. A run given a much longer
---   `--timeout`, or a host suspended for a day, can lose a directory it still uses.
---
--- So a failed test's directory is kept for a day, and a later run removes it. A removal never follows a link
--- ([`Fs.remove_tree`]). A pass stops starting removals after five seconds. The next run continues.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record scratch_sweep
  --- The result of a sweep pass.
  record Report
    --- The number of scratch directories removed.
    mut removed: integer
    --- Errors encountered during the pass, one line each.
    troubles: mut {string}
  end
  --- The minimum age of a scratch directory before a pass removes it: one day, in seconds.
  kept_s: integer
end

scratch_sweep.kept_s = 24 * 3600

--- The maximum duration a pass spends starting removals.
local budget_ns <const> = Clock.seconds(5)

--- Returns true if `name` is a scratch directory name.
function scratch_sweep.named(name: string): boolean
  return name:find("^cosmic%-test%-_*%w%w%w%w%w%w$") ~= nil
end
local named = scratch_sweep.named

--- Removes scratch directories in `base` left by earlier runs, as the module doc describes. Starts no removal after
--- `budget` nanoseconds. `base` defaults to the temporary directory, `now` defaults to the current time in seconds,
--- and `budget` defaults to five seconds.
function scratch_sweep.prune(base?: string, now?: integer, budget?: integer): scratch_sweep.Report
  local report: scratch_sweep.Report = { removed = 0, troubles = {} }
  local dir = base or Fs.temp_dir()
  now = now or (Clock.now_ns() // 1000000000)
  local names, list_why = Fs.list(dir)
  if names == nil then
    report.troubles[1] = tostring(list_why)
    return report
  end
  local uid = sys.getuid()
  local started_ns = Clock.monotonic_ns()
  for _, name in ipairs(names) do
    if Clock.monotonic_ns() - started_ns >= (budget or budget_ns) then break end
    if named(name) then
      local path = (dir:gsub("/+$", "")) .. "/" .. name
      local st, _ = sys.lstat(path)
      if st ~= nil and st.kind == "dir" and st.uid == uid and now - st.mtime > scratch_sweep.kept_s then
        local gone, why = Fs.remove_tree(path)
        if gone then
          report.removed = report.removed + 1
        else
          local said = path .. ": " .. tostring(why)
          report.troubles[#report.troubles + 1] = said
        end
      end
    end
  end
  return report
end

return scratch_sweep
