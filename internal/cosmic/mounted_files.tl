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
  --- false if it is a file of a service, and not of a disk ([`FileTree.Look`]). true if nil.
  on_disk?: boolean
end

--- An open file, as the owner of a lock.
local record Holder
  --- The file beside the database whose lock is this one's; -1 where it took none yet.
  mut lock: integer
end

local interface Files
  --- What the names of the files that stand for locks begin with, beside the database; nil for one in memory, which
  --- nobody but this process has.
  locks: string?
  --- The file that holds the last commits; nil in memory.
  log: string?
  --- What the names of the files of the system begin with that take SQLite's locks where `locks` is nil: each program that
  --- opens a database here has those too. "" where the locks are only those of [`lock_database`]; nil where no program has
  --- opened one yet ([`./internal/cosmic/volume_calls.tl`]).
  mut beside: string?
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
  mut served: string?
  --- Whether functions of this process answer for these files.
  here: boolean
  --- Whether a file here can be locked, and can be a database: one of a volume or of a served disk.
  takes_locks: boolean

  --- Each is called after a change of files that nobody but this process has, for those who watch. `names` are the paths whose
  --- name came or went, and `id` is the number of a file whose bytes or attributes changed.
  told: mut {function(names: {string}, id: integer?)}
  --- Makes a connection that tells of each change; nil for files that no other program serves as a disk.
  listen?: function(Files): (FileTree.News) | (nil, string, integer)

  --- The mark of each file in `ids`, all of one moment, and of what a directory holds where it is true there. One that
  --- cannot be watched is refused.
  marks: function(Files, ids: {integer: boolean}): ({integer: FileTree.Mark}) | (nil, string, integer)
  --- What is at `path`, or nil and ENOENT. After ENOENT, a last value says if the directory that `path` would be in is
  --- there; nil where that is not known.
  find: function(Files, path: string): (Node) | (nil, string, integer, boolean?)
  --- The open file `id`, which may have lost its name; ENOENT where it is gone for good.
  held: function(Files, id: integer): (Node) | (nil, string, integer)
  --- The path that the open file `id` has now, where `held` gives the one that it was opened by; nil where it does not.
  where?: function(Files, id: integer): (string) | (nil, string, integer)
  stat: function(Files, node: Node): sys.Stat
  --- Whether these are known to be one file and no directory, with no question to who serves it. nil where they never are.
  is_file?: function(Files): boolean
  --- The names in the directory `path` and what each is.
  list: function(Files, path: string): (mut {string: sys.Kind}) | (nil, string, integer)
  --- Makes `path` a new, empty `kind`; EEXIST where something is there.
  make: function(Files, path: string, kind: sys.Kind, mode: integer, target?: string): (Node) | (nil, string, integer)
  --- Makes a new, empty file at `path` and opens it, also for what its `mode` does not permit a later open; EEXIST where something
  --- is there. Returns its number as `open` does. A `draft` takes the place of another file once it is written, by a rename.
  open_new: function(Files, path: string, how: FileTree.How, mode: integer, draft: boolean): (integer) | (nil, string, integer)
  --- The number that `node` has while it is open, for each call that takes an `id`.
  open: function(Files, node: Node, how: FileTree.How): (integer) | (nil, string, integer)
  --- Opens what is at `path`, a file or a directory, as `open` does what `find` found: with no question before it. Where
  --- nothing is there, makes a file with the permission bits `makes`, if that is given and a program can make files here.
  --- ELOOP where a link is on the way or at `path`, which must be followed first. Nil where `find` is as fast.
  open_path?: function(Files, path: string, how: FileTree.How, makes?: integer): (integer, boolean) | (nil, string, integer)
  --- Returns all bytes of the file at `path`, or the first `most`, in as few waits as possible. Returns nil and ELOOP if a link
  --- is on the way or at `path`. The field is nil if an open and reads are as fast.
  whole?: function(Files, path: string, most: integer): (string) | (nil, string, integer)
  --- Makes a file with the bytes `data` and the permission bits `mode` at `path`, in the place of the file that is there, as a
  --- rename does. Returns only once the disk keeps it if `kept`. ELOOP if a link is on the way or at `path`, and EOPNOTSUPP
  --- if the other program does not do this, or not for so many bytes. The field is nil if single calls are as fast.
  store?: function(Files, path: string, mode: integer, data: string, kept: boolean): (true) | (false, string, integer)
  --- Has the directory at `path` open as the one that this program starts in, where to ask what is there would be a wait:
  --- the program is not ready for one yet.
  begin_in?: function(Files, path: string): integer
  --- Counts a descriptor of the open file `id` more, or less where `by` is -1.
  count: function(Files, id: integer, by: integer): (true) | (false, string, integer)
  --- The open file `id` as the program that serves it gives it. The field is nil for a volume.
  given?: function(Files, id: integer): FileTree.Open?
  --- Has the close of the open file `id` tell the program that serves it that what was written is a part. nil for a volume.
  cut?: function(Files, id: integer)
  --- Hands on what was written to the open file `id`, where that waits for its close.
  settle: function(Files, id: integer): (true) | (false, string, integer)
  unlink: function(Files, path: string): (true) | (false, string, integer)
  rmdir: function(Files, path: string): (true) | (false, string, integer)
  remove_tree: function(Files, path: string): (true) | (false, string, integer)
  --- Moves `from` to `to`, in place of what is there unless `new`.
  rename: function(Files, from: string, to: string, new: boolean): (true) | (false, string, integer)
  --- Sets what is given of the file `id`: its permission bits, and its time of change in nanoseconds. `path` is that of a
  --- [`Node`] which was found and not opened.
  set: function(Files, id: integer, mode: integer?, modified: integer?, path?: string): (true) | (false, string, integer)
  --- At most `count` bytes of the file `id` from `at` on; "" at its end.
  read: function(Files, id: integer, at: integer, count: integer): (string) | (nil, string, integer)
  --- Copies the file `node`, a program, to the descriptor `to` of the system.
  copy: function(Files, node: Node, to: integer): (true) | (nil, string, integer)
  --- Writes `data` at `at`, or at the end where that is nil, and returns where it ends.
  write: function(Files, id: integer, at: integer?, data: string): (integer) | (nil, string, integer)
  --- Makes the file `id` `size` bytes long, with zeros where it grows.
  resize: function(Files, id: integer, size: integer): (true) | (false, string, integer)
  --- The number in [`Node`] of the open file `id`.
  number_of: function(Files, id: integer): integer
  --- Whether `owner` gets the lock `how` of the open file `id`. This and the next three are for files with no `locks`.
  lock: function(Files, id: integer, owner: Holder, how: string): (boolean) | (nil, string, integer)
  --- Whether the descriptor `fd` gets SQLite's lock `level` on the database `id`, or goes down to it.
  lock_database: function(Files, id: integer, fd: integer, level: integer): (boolean) | (nil, string, integer)
  --- Says whether nobody else changes the bytes of the open file `id` that are read from now on, so that more can be read at
  --- once than is asked for. Nil where that is no faster.
  steady?: function(Files, id: integer, steady: boolean)
  --- Whether the descriptor `fd` gets a lock of the write-ahead log of the database `id`, or lets go of it if not `takes`:
  --- the one to write the log (`part` 0), or to write it back to the database (1).
  lock_log: function(Files, id: integer, fd: integer, part: integer, takes: boolean): (boolean) | (nil, string, integer)
  --- Whether some descriptor has SQLite's lock RESERVED or above on the database `id`.
  reserved: function(Files, id: integer): (boolean) | (nil, string, integer)
end

local record MountedFiles
  type Node = Node
  type Mark = FileTree.Mark
  type Holder = Holder
  type Opening = FileTree.How
  type Files = Files
end

return MountedFiles
