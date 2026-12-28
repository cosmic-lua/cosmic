--- Internal: what code that hands a descriptor or a directory to C, or to a program, asks about a mounted
--- [`cosmic.volume`] without requiring that module. [`./internal/cosmic/volume_calls.tl`] sets this while one is mounted.

--- Passed to a program at its start.
local record Handed
  --- The value of the variable [`Mounts.VARIABLE`].
  text: string
  --- The directory that the system starts it in, where that is not the one asked for; nil for that one.
  cwd?: string
end

--- How a core starts a portable program without its launcher.
local record Start
  --- The core.
  path: string
  --- The words ahead of the program's own.
  words: {string}
  --- What to add to the program's environment.
  env: {string:string}
end

--- A program that is in a volume, as the system can start it.
local record Copied
  --- Its path outside every volume.
  path: string
  --- A descriptor that locks the copy. The program is to have it too, so that the copy stays while the program runs, also
  --- where its parent was killed.
  lock?: integer
  --- Removes the copy that was made for it, once the program has ended. Nil where none was made.
  remove?: function(): (true) | (nil, string)
  --- How this process's own core starts it, where it is a program of that core. The system then runs no new file, which
  --- macOS takes 0.1 s to check.
  core?: Start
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
  --- The program at `path`, for one that starts in the directory `cwd`: a copy of it, or where a link of a volume leads
  --- out of it. Nil and "" for a path that is in no volume.
  program: function(path: string, cwd?: string): (Copied) | (nil, string, integer)
end

local record Mounts
  type Mounted = Mounted
  type Handed = Handed
  type Copied = Copied
  type Start = Start
  --- The variable of the environment that names the volumes a program is to mount as it starts.
  VARIABLE: string
  --- Nil while nothing is mounted.
  mut now?: Mounted
end

Mounts.VARIABLE = "COSMIC_VOLUMES"

return Mounts
