--- The numbers of what the shell runs beside itself and is no process of its own.
--- @computes

local record Jobs
  --- What `$!` adds to a job's place, and `$$` to that of a shell in this process. They are above every process id of Linux
  --- and macOS, so that a program which is told to end one ends nothing else.
  above: integer
  shells: integer
end

Jobs.above = 10000000
Jobs.shells = 20000000

return Jobs
