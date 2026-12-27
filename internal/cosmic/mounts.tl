--- Internal: what code that hands a descriptor or a directory to C, or to a program, asks about a mounted
--- [`cosmic.volume`] without requiring that module. [`./internal/cosmic/volume_calls.tl`] sets this while one is mounted.

--- Passed to a program at its start.
local record Handed
  --- The value of the variable [`Mounts.VARIABLE`].
  text: string
  --- The directory that the system starts it in, where that is not the one asked for; nil for that one.
  cwd?: string
end

--- A program that is in a volume, as the system can start it.
local record Copied
  --- The copy's path.
  path: string
  --- The directory that was made for the copy, to be removed once the program has ended.
  directory: string
end

--- The mounted volumes.
local record Mounted
  --- Whether `fd` is a file of a volume, which only the functions of [`cosmic.sys`] can read or write.
  holds: function(fd: integer): boolean
  --- Whether two descriptors are one open file, as `dup` makes them.
  same: function(one: integer, other: integer): boolean
  --- What is left to read of the descriptor `fd`, which stays where it is in its file.
  rest: function(fd: integer): (string) | (nil, string)
  --- Whether the path `cwd`, or this process's directory where that is nil, is in a volume.
  within: function(cwd?: string): boolean
  --- What a program that is started in the directory `cwd`, or in this process's where that is nil, needs to have the
  --- same volumes at the same places.
  handed: function(cwd?: string): Handed
  --- A copy, outside every volume, of the program at `path`, for one that starts in the directory `cwd`. Nil and "" for a
  --- path that is in no volume.
  program: function(path: string, cwd?: string): (Copied) | (nil, string, integer)
end

local record Mounts
  type Mounted = Mounted
  type Handed = Handed
  type Copied = Copied
  --- The variable of the environment that names the volumes a program is to mount as it starts.
  VARIABLE: string
  --- Nil while nothing is mounted.
  mut now?: Mounted
end

Mounts.VARIABLE = "COSMIC_VOLUMES"

return Mounts
