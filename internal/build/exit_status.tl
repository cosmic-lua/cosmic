--- Maps a program's return value to an exit code, matching how the core decides it for a built program
--- (`cosmic_tostatus`, internal/build/exit_status_test.tl). Used by runs that return from Teal instead of through the
--- core: a file run (cmd/cosmic/dispatch.tl), `-e` (cmd/cosmic/eval.tl), and `--standalone`
--- (internal/build/standalone.tl). `-e` prints a returned table or [`Json.null`] as JSON before calling this module.

local log = require("internal.build.logger").log

local record exit_status
  --- Exit code when the tree or a required module does not compile (refused by the checker or fails to parse). A
  --- failing test is 1, and a failed write or lost file is 5.
  mut uncompiled: integer
end

exit_status.uncompiled = 4

--- Returns the exit status for `value`, matching `cosmic_tostatus`. Returns 0 for nil, or the integer itself if
--- `value` is a number or numeric string (" 3 ", "0x3", "3.0") representing a whole number from 0 to 255. Returns nil
--- for anything else (such as a boolean, other text, a table, 1.5, -1, or 256).
function exit_status.status(value: any): integer?
  if value == nil then
    return 0
  end
  local whole: integer? = nil
  if value is number or value is string then
    local number = tonumber(value)
    whole = if number ~= nil then math.tointeger(number) else nil end
  end
  if whole == nil or whole < 0 or whole > 255 then
    return nil
  end
  return whole
end

--- Returns [`exit_status.status`] for `value`. If `value` is not a valid exit status, prints an error to stderr
--- naming `what` (a file name or `-e`) and returns 2.
function exit_status.of(what: string, value: any): integer
  local status = exit_status.status(value)
  if status == nil then
    log:complain(what .. " returned " ..
        (if value is string then string.format("%q", value) else tostring(value) end) ..
        ", not an exit status 0-255")
    return 2
  end
  return status
end

return exit_status
