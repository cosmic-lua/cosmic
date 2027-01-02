--- Internal: the names of signals, for the shell's `kill` and `trap` and for the files `ctl` of programs.

local sys = require("cosmic.sys")

local record signals
  --- The number here of each name, which has no SIG before it.
  numbers: {string: integer}
end

-- Linux and macOS number some of them differently.
local linux <const> = sys.SIGUSR1 == 10
signals.numbers = {
  HUP = 1, INT = 2, QUIT = 3, ILL = 4, TRAP = 5, ABRT = 6, FPE = 8, KILL = 9, SEGV = 11, PIPE = 13, ALRM = 14, TERM = 15,
  USR1 = sys.SIGUSR1, USR2 = sys.SIGUSR2, CHLD = if linux then 17 else 20 end, CONT = if linux then 18 else 19 end,
  STOP = if linux then 19 else 17 end, TSTP = if linux then 20 else 18 end, TTIN = 21, TTOU = 22, WINCH = 28,
}

--- Returns the number of the signal `word`, a name with or without SIG, or a number from 0 to 64. Nil for anything else.
function signals.number(word: string): integer?
  local number = math.tointeger(tonumber(word))
  if number ~= nil then return if number >= 0 and number <= 64 then number else nil end end
  return signals.numbers[(word:upper():gsub("^SIG", ""))]
end

return signals
