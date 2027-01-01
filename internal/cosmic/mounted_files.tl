--- Internal: what [`./internal/cosmic/volume_calls.tl`] asks of the files that it puts under a directory: those of a
--- [`cosmic.volume`] ([`./internal/cosmic/volume_files.tl`]), or those that a program serves
--- ([`./internal/cosmic/served_files.tl`]).
---
--- A path here is one within them: absolute, `/` for their root, with no empty part, `.`, `..` or slash at its end, and no
--- link above its last part. A refusal is one of [`cosmic.sys`]: why, and an errno.

local FileTree = require("internal.cosmic.file_tree")
local sys = require("cosmic.sys")

--- What is at a path.
local record Node
  id: integer
  --- Nil for a file that lost its name and is still open.
  path: string?
  kind: sys.Kind
  mode: integer
  size: integer
  modified: integer
  changed: integer
  target: string
end

--- An open file, as the owner of a lock.
local record Holder
  --- The file beside the database whose lock is this one's; -1 where it took none yet.
  mut lock: integer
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
  --- SQLite's lock levels of each database that is a file here, by descriptor, where `locks` is nil.
  database_locks: mut {integer: mut {integer: integer}}

  --- Called after each change of files that nobody but this process has. [`./internal/cosmic/volume_calls.tl`] sets it, for
  --- those who watch.
  mut told?: function()

  --- Runs `work` with all its changes of these files in one transaction. If `work` returns why and an errno, undoes them and
  --- returns both. Nil for served files.
  batch?: function(Files, work: function(): (string, integer) | (nil)): (true) | (false, string, integer)
  --- The mark of each file in `ids`, all of one moment, and of what a directory holds where it is true there. One that
  --- cannot be watched is refused.
  marks: function(Files, ids: {integer: boolean}): ({integer: Mark}) | (nil, string, integer)
  --- What is at `path`, or nil and ENOENT. After ENOENT, a last value says if the directory that `path` would be in is
  --- there; nil where that is not known.
  find: function(Files, path: string): (Node) | (nil, string, integer, boolean?)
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
  open: function(Files, node: Node, how: FileTree.How): (integer) | (nil, string, integer)
  --- Opens what is at `path`, a file or a directory, as `open` does what `find` found: with no question before it. Nil
  --- where a path can have links, which must be followed first.
  open_path?: function(Files, path: string, how: FileTree.How): (integer, boolean) | (nil, string, integer)
  --- Has the directory at `path` open as the one that this program starts in, where to ask what is there would be a wait:
  --- the program is not ready for one yet.
  begin_in?: function(Files, path: string): integer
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
end

local record MountedFiles
  type Node = Node
  type Mark = Mark
  type Holder = Holder
  type Opening = FileTree.How
  type Move = Move
  type Files = Files
end

return MountedFiles
