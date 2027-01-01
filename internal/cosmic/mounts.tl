--- Internal: what code that hands a descriptor or a directory to C, or to a program, asks about a mounted
--- [`cosmic.volume`] without requiring that module. [`./internal/cosmic/volume_calls.tl`] sets this while one is mounted.

local type FileTree = require("internal.cosmic.file_tree")
local type page_policy = require("internal.cosmic.page_policy")
local sys = require("cosmic.sys")

--- What a program under a new root is to reach, and nothing else. The host of a page or an app holds it to this
--- ([`./internal/cosmic/reach.tl`]).
local record Reach
  --- Paths of the system with no link in them, as [`cosmic.sandbox`] has them. `d` is a database that it opens.
  paths: mut {page_policy.Path}
  --- Servers of files: a URL, a line end and the directory of its files that is mounted.
  mounts: mut {string}
end

--- Passed to a program at its start.
local record Handed
  --- The value of the variable [`Mounts.VARIABLE`].
  text: string
  --- The directory that the system starts it in, where that is not the one asked for; nil for that one.
  cwd?: string
  --- Why it cannot start in the directory asked for, which is in a volume that this program finds locked, for one.
  refused?: string
  --- What the program is to read from a pipe ([`Mounts.told`]), or nil where no volume of these is encrypted: the keys, 32 bytes for each, in the order in which the text names their volumes. They are in no variable, which every
  --- program of the user can look at and which is passed on.
  keys?: string
  --- Nil where the program is under no new root. It then reaches all that this one does.
  --- `programs` are the system's paths of what is started.
  reach?: function(programs: {string}): Reach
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
  --- Whether the path `cwd`, or this process's directory where that is nil, is in a volume or is served.
  within: function(cwd?: string): boolean
  --- Whether what is at `path` is a file that another program serves.
  elsewhere: function(path: string): boolean
  --- Returns all bytes of the file at `path`, or the first `most`. Returns nil and "" if the caller must open and read the file
  --- itself, and nil, why and an errno if the file cannot be read.
  whole: function(path: string, most: integer): (string) | (nil, string, integer)
  --- Makes a file with the bytes `data` and the permission bits `mode`, less the umask, at `path`, in the place of the file
  --- that is there: what a write of a temporary file and a rename do. Returns only once the disk keeps it if `kept`. Returns
  --- false and "" if the caller must do it by single calls, and false, why and an errno if it cannot be done.
  store: function(path: string, data: string, mode: integer, kept: boolean): (true) | (false, string, integer)
  --- What a program that is started in the directory `cwd`, or in this process's where that is nil, needs to have the
  --- same volumes at the same places.
  handed: function(cwd?: string): Handed
  --- The program at `path`, for one that starts in the directory `cwd`: a copy of it, or where a link of a volume leads
  --- out of it. Nil and "" for a path that is in no volume.
  program: function(path: string, cwd?: string): (Copied) | (nil, string, integer)
  --- The path by which a function of [`cosmic.sys`] finds `path`, one of [`first_name`], whatever was bound since.
  first: function(path: string): string
  --- The path of the absolute `path` that no bind changes: the system's own, but for one in a volume. It is told to the
  --- system itself, to `first`, and to other programs.
  first_name: function(path: string): string
  --- The paths by which a function of [`cosmic.sys`] finds each directory of the union at `path`; nil if there is none.
  union: function(path: string): {string}?
  --- Returns what [`cosmic.sys.lstat`] says of `path`, what a link there leads to ("" if it is no link), and if it is a disk's:
  --- false for a file of a service. Fails as lstat does.
  look: function(path: string): (sys.Stat, string, boolean) | (nil, string, integer)
  --- Returns what the descriptor `fd` is open to, as the program that serves it gives it. Returns nil if no other program or function gives it.
  given: function(fd: integer): FileTree.Open?
  --- Has the close of `fd` tell the program that serves it that what was written is a part.
  cut: function(fd: integer)
  --- Returns the path, for [`first`], of the file that has SQLite's locks for the database `fd`, which is in a volume. Returns
  --- nil for a volume that only this process has, and for a file of no volume.
  database_lock: function(fd: integer): string?
end

local record Mounts
  type Mounted = Mounted
  type Handed = Handed
  type Reach = Reach
  type Copied = Copied
  type Start = Start
  --- The variable of the environment that names the volumes a program is to mount as it starts.
  VARIABLE: string
  --- Nil while nothing is mounted.
  mut now?: Mounted
  --- What is called after each change of what is mounted or bound in this program.
  watchers: mut {function()}
  --- Whether this program makes the files of a `/net` itself ([`cosmic.net.srv`]). Its own connections, which can carry the
  --- networks of those files, then go through no `/net`, which can be its own.
  mut makes_net: boolean
end

Mounts.watchers = {}

Mounts.makes_net = false

Mounts.VARIABLE = "COSMIC_VOLUMES"

--- Says that other files are at some paths of this program.
function Mounts.tell()
  for _, told in ipairs(table.move(Mounts.watchers, 1, #Mounts.watchers, 1, {})) do
    told()
  end
end

--- Returns the path by which a function of [`cosmic.sys`] finds the system's own `path`, or another one of [`Mounts.first_name`].
function Mounts.first(path: string): string
  local mounted = Mounts.now
  return if mounted ~= nil then mounted.first(path) else path end
end

--- Returns the path of the absolute `path` that no bind changes ([`Mounted.first_name`]).
function Mounts.first_name(path: string): string
  local mounted = Mounts.now
  return if mounted ~= nil then mounted.first_name(path) else path end
end

--- What tells the pipe that is open as `fd` here, as `number` where that is given, from other files: nil where
--- `fd` is not open. A program below one of the system may have the variable but another file at the number.
function Mounts.told(fd: integer, number?: integer): string?
  -- It raises for the file of the program itself.
  local called, st = pcall(sys.fstat, fd)
  if not called or st == nil then return nil end
  return ("%d:%s:%d:%d"):format(number or fd, st.kind, st.dev, st.ino)
end

--- A pipe that holds `bytes`, few enough for every system's pipe, and then ends: its reading end.
function Mounts.pipe_of(bytes: string): (integer) | (nil, string)
  local ends, trouble = sys.pipe()
  if ends == nil then return nil, trouble end
  local wrote, why = sys.write(ends.writer, bytes)
  local _, _ = sys.close(ends.writer)
  if wrote == #bytes then return ends.reader end
  local _, _ = sys.close(ends.reader)
  return nil, why or "a pipe did not take them whole"
end

return Mounts
