--- Internal: what [`./internal/cosmic/volume_calls.tl`] asks of the files that it puts under a directory: those of a
--- [`cosmic.volume`] ([`./internal/cosmic/volume_files.tl`]), or those that a program serves
--- ([`./internal/cosmic/function_files.tl`]), or those of a disk at a socket ([`./internal/cosmic/remote_files.tl`]).
---
--- A path here is one within them: absolute, `/` for their root, with no empty part, `.`, `..` or slash at its end, and no
--- link above its last part. A refusal is one of [`cosmic.sys`]: why, and an errno.

local sys = require("cosmic.sys")

--- What is at a path.
local record Node
  id: integer
  --- Nil for a file that lost its name and is still open.
  path: string?
  --- A "fifo" is a stream, which an open connects to.
  kind: sys.Kind
  mode: integer
  size: integer
  modified: integer
  changed: integer
  target: string
  --- Whether what is appended goes to the file at each write. Set for served files alone.
  live?: boolean
end

--- An open file, as the owner of a lock.
local record Holder
  --- The file beside the database whose lock is this one's; -1 where it took none yet.
  mut lock: integer
end

--- How a file is opened.
local record Opening
  reads: boolean
  writes: boolean
  appends: boolean
  empties: boolean
  --- Whether a read of a stream waits for what comes, rather than fail with EAGAIN.
  waits: boolean
end

--- What a file was at one moment, for a watch to compare.
local record Mark
  --- Its path; "" once it has none.
  name: string
  --- What stands for its bytes and its mode, or for the names in a directory and the files there. Each change makes
  --- another of it.
  state: string
end

--- A second file that a rename moves.
local record Move
  from: string
  to: string
end

local interface Files
  --- What the names of the files that stand for locks begin with, beside the database; nil for one in memory, which
  --- nobody but this process has.
  locks: string?
  --- The file that holds the last commits; nil in memory.
  log: string?
  --- The database's own file, absolute and with no link on the way; nil for one in memory.
  source: string?
  --- The snapshot that these are the files of, which nothing changes; nil for those of today.
  snapshot: integer?
  --- The key that the volume's database is encrypted with; nil for one without, and for served files.
  mut key: string?
  --- Whether these stand for an encrypted volume that this program was given no key of.
  mut locked: boolean
  --- Whether these only stand for a directory that leads to a volume.
  mut placeholder: boolean
  --- Where the program that serves these files is asked, for another process that is to have them; nil for a volume's.
  served: string?
  --- Whether each file is read whole as it is opened and written whole at its close, so that no database can be one.
  mut whole?: boolean
  --- SQLite's lock levels of each database that is a file here, by descriptor, where `locks` is nil.
  database_locks: mut {integer: mut {integer: integer}}

  --- Called after each change of files that nobody but this process has. [`./internal/cosmic/volume_calls.tl`] sets it, for
  --- those who watch.
  mut told?: function()

  --- Returns a descriptor of the system that can be read after each change of these files, also one that another
  --- program makes. It never waits. Only files that another program serves have it.
  changes?: function(Files): (integer) | (nil, string, integer)
  --- The mark of each file in `ids`, all of one moment, and of what a directory holds where it is true there. One that
  --- cannot be watched is refused.
  marks: function(Files, ids: {integer: boolean}): ({integer: Mark}) | (nil, string, integer)
  --- What is at `path`, or nil and ENOENT.
  find: function(Files, path: string): (Node) | (nil, string, integer)
  --- The open file `id`, which may have lost its name; ENOENT where it is gone for good.
  held: function(Files, id: integer): (Node) | (nil, string, integer)
  stat: function(Files, node: Node): sys.Stat
  --- The names in the directory `path` and what each is.
  list: function(Files, path: string): (mut {string: sys.Kind}) | (nil, string, integer)
  --- Makes `path` a new, empty `kind`; EEXIST where something is there.
  make: function(Files, path: string, kind: sys.Kind, mode: integer, target?: string): (Node) | (nil, string, integer)
  --- Makes a file that takes the place of another once it is written, by a rename.
  make_temporary: function(Files, path: string, mode: integer): (Node) | (nil, string, integer)
  --- The number that `node` has while it is open, for each call that takes an `id`.
  open: function(Files, node: Node, how: Opening): (integer) | (nil, string, integer)
  --- A descriptor of the system for the stream `node`.
  connect: function(Files, node: Node, how: Opening): (integer) | (nil, string, integer)
  --- Counts a descriptor of the open file `id` more, or less where `by` is -1.
  count: function(Files, id: integer, by: integer): (true) | (false, string, integer)
  --- Hands on what was written to the open file `id`, where that waits for its close.
  settle: function(Files, id: integer): (true) | (false, string, integer)
  unlink: function(Files, path: string): (true) | (false, string, integer)
  rmdir: function(Files, path: string): (true) | (false, string, integer)
  remove_tree: function(Files, path: string): (true) | (false, string, integer)
  --- Moves `from` to `to`, in place of what is there unless `new`, and `also` in the same change: both or none. Served files
  --- have no `also`.
  rename: function(Files, from: string, to: string, new: boolean, also?: Move): (true) | (false, string, integer)
  --- Sets what is given of the file `id`: its permission bits, and its time of change in nanoseconds.
  set: function(Files, id: integer, mode: integer?, modified: integer?): (true) | (false, string, integer)
  --- At most `count` bytes of the file `id` from `at` on; "" at its end.
  read: function(Files, id: integer, at: integer, count: integer): (string) | (nil, string, integer)
  --- Copies the file `id`, a program, to the descriptor `to` of the system.
  copy: function(Files, id: integer, to: integer): (true) | (nil, string, integer)
  --- Writes `data` at `at`, or at the end where that is nil, and returns where it ends.
  write: function(Files, id: integer, at: integer?, data: string): (integer) | (nil, string, integer)
  --- Makes the file `id` `size` bytes long, with zeros where it grows.
  resize: function(Files, id: integer, size: integer): (true) | (false, string, integer)
  --- Whether `owner` gets the lock `how` of the file `id`, where nobody but this process has it.
  lock: function(Files, id: integer, owner: Holder, how: string): boolean
  --- Whether the descriptor `fd` gets SQLite's lock `level` on the database `id`, or goes down to it.
  lock_database: function(Files, id: integer, fd: integer, level: integer): boolean
  --- Whether any holds SQLite's lock RESERVED or above on the database `id`, where another process keeps the locks; nil
  --- where they are in `database_locks`.
  reserved?: function(Files, id: integer): boolean
  --- As `lock`, where another process keeps the locks: true if `owner` got it, false if another holds it, or nil, why and
  --- an errno if it cannot be had at all.
  try_lock?: function(Files, id: integer, owner: Holder, how: string): (boolean) | (nil, string, integer)
  --- Ends the connection of this process to the program that serves the files, which lets go of all it held there.
  disconnect?: function(Files)
end

local record MountedFiles
  type Node = Node
  type Mark = Mark
  type Holder = Holder
  type Opening = Opening
  type Move = Move
  type Files = Files
end

return MountedFiles
