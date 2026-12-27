--- Internal: what code that hands a descriptor or a directory to C, or to a program, asks about a mounted
--- [`cosmic.volume`] without requiring that module. [`./internal/cosmic/volume_calls.tl`] sets this while one is mounted.

--- Passed to a program at its start.
local record Handed
  --- The value of the variable [`Mounts.VARIABLE`].
  text: string
  --- The directory that the system starts it in, where that is not the one asked for; nil for that one.
  cwd?: string
end

--- The mounted volumes.
local record Mounted
  --- Whether `fd` is a file of a volume, which only the functions of [`cosmic.sys`] can read or write.
  holds: function(fd: integer): boolean
  --- Whether two descriptors are one open file, as `dup` makes them.
  same: function(one: integer, other: integer): boolean
  --- What is left to read of the descriptor `fd`, which stays where it is in its file.
  rest: function(fd: integer): (string) | (nil, string)
  --- Whether the directory `cwd`, or this process's where that is nil, is in a volume.
  within: function(cwd?: string): boolean
  --- What a program that is started in the directory `cwd`, or in this process's where that is nil, needs to have the
  --- same volumes at the same places.
  handed: function(cwd?: string): Handed
end

local record Mounts
  type Mounted = Mounted
  type Handed = Handed
  --- The variable of the environment that names the volumes a program is to mount as it starts.
  VARIABLE: string
  --- Nil while nothing is mounted.
  mut now?: Mounted
end

Mounts.VARIABLE = "COSMIC_VOLUMES"

return Mounts
