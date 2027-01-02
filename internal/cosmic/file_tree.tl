--- Internal: files that a program serves, as [`./internal/cosmic/served_files.tl`] and
--- [`./internal/cosmic/ninep_server.tl`] have them. In the program that serves them, its functions answer
--- ([`cosmic.directory`]). In another program, a connection does ([`./internal/cosmic/ninep_client.tl`]).
---
--- A path here is absolute within the tree, `/` for its root, with no empty part, `.`, `..` or slash at its end. A refusal
--- is one of [`cosmic.sys`]: why, and an errno, 0 where only the words count. Each call may wait, and other tasks run
--- meanwhile.

local sys = require("cosmic.sys")

--- What is at a path.
local record Look
  kind: Kind
  --- The permission bits.
  mode: integer
  --- The bytes of an open file; 0 of one that is not open.
  size: integer
  --- Whether an open file changes only by the writes of who has it open. Any other can hold more at each read, and a read
  --- of it can wait.
  steady: boolean
  --- Whether all that is written goes after what is there, however the file is opened. false if nil.
  grows?: boolean
  --- When it changed last, in nanoseconds since 1970; nil for now.
  modified?: integer
  --- When its name, mode or bytes changed last, in the same unit; nil where that is `modified`.
  changed?: integer
  --- A number that no other file of the tree has; nil for one that its path stands for.
  id?: integer
  --- What a link leads to.
  target?: string
  --- Whether an open file has lost its name. false if nil.
  nameless?: boolean
  --- Whether a read never waits and gives all that is there, as on a disk, though others can change the file at any time.
  --- false if nil.
  on_disk?: boolean
  --- Whether a change of it is not told ([`Disk.counted`]), where the disk tells of others.
  untold?: boolean
end

local enum Kind
  "dir"
  "file"
  "link"
end

--- How a file is opened.
local record How
  reads: boolean
  writes: boolean
  appends: boolean
  empties: boolean
end

--- What a file was at one moment, for a watch to compare.
local record Mark
  --- Its path; "" once it has none.
  name: string
  --- What stands for its bytes and its mode, or for the names in a directory and the files there. Each change makes
  --- another of it.
  state: string
end

--- How far a change goes: to the bytes and the attributes of a file, to a name with all that is below it, or to the names in a
--- folder and the files there.
local enum Extent
  "file"
  "name"
  "folder"
end

--- What changed on a disk.
local record Change
  path: string
  what: Extent
end

--- What another program tells of a disk's changes.
local interface News
  --- The descriptor to wait on.
  fd: integer
  --- Whether the disk changed since the last call. Waits for nothing.
  take: function(News): (boolean) | (nil, string, integer)
  close: function(News)
end

--- An open file or directory.
local interface Open
  is_dir: boolean
  look: function(Open): (Look) | (nil, string, integer)
  --- At most `count` bytes from `at` on; "" at the end.
  read: function(Open, at: integer, count: integer): (string) | (nil, string, integer)
  --- Says that a read at `at` came, before the `read` for it, which can have to wait for others. nil where nobody has to know.
  asked?: function(Open, at: integer)
  --- Writes `data` at `at`, or at the end where the file was opened to append.
  write: function(Open, at: integer, data: string): (true) | (false, string, integer)
  resize: function(Open, size: integer): (true) | (false, string, integer)
  --- Has the program that serves the file take what was written.
  sync: function(Open): (true) | (false, string, integer)
  --- Closes the file. What was written and not taken yet is lost unless `keeps`.
  close: function(Open, keeps: boolean): (true) | (false, string, integer)
  --- Sets what is given: the permission bits, and when it changed last. nil where neither can be set.
  set?: function(Open, mode: integer?, modified: integer?): (true) | (false, string, integer)
  --- The path that the file has now, which another program can change; ENOENT once it has none. nil where a path stands
  --- for a file.
  where?: function(Open): (string) | (nil, string, integer)
  --- The same file with its locks; nil for one that cannot be locked.
  mut locks?: Lockable
end

--- An open file of a disk. Its locks go with its close. A call for one returns false if another open file has a lock that is in the
--- way.
local interface Lockable is Open
  --- The number of the file, as [`Look`] has it.
  number: integer
  --- Takes the lock that a flock is: "shared" or "exclusive", or "unlock" to let go of it.
  lock: function(Lockable, how: string): (boolean) | (nil, string, integer)
  --- Goes to SQLite's lock level `level`, up or down.
  lock_database: function(Lockable, level: integer): (boolean) | (nil, string, integer)
  --- Takes the lock to write the write-ahead log of the database (`part` 0), or to write it back to the database (1), or
  --- lets go of it if not `takes`.
  lock_log: function(Lockable, part: integer, takes: boolean): (boolean) | (nil, string, integer)
  --- Whether the database is locked at SQLite's level RESERVED or above.
  reserved: function(Lockable): (boolean) | (nil, string, integer)
end

local interface Tree
  --- After ENOENT, a last value says if the directory that `path` would be in is there; nil where that is not known.
  look: function(Tree, path: string): (Look) | (nil, string, integer, boolean?)
  --- The names in the directory at `path`, and what each is.
  list: function(Tree, path: string): ({string: Kind}) | (nil, string, integer)
  open: function(Tree, path: string, how: How): (Open) | (nil, string, integer)
  --- Makes a directory.
  make: function(Tree, path: string): (true) | (false, string, integer)
  --- Takes away the file or the directory at `path`.
  remove: function(Tree, path: string): (true) | (false, string, integer)
  --- Gives what is at `from` the path `to`. EXDEV where no file moves to that directory.
  rename: function(Tree, from: string, to: string): (true) | (false, string, integer)
  --- The same tree with all that a disk does; nil for one that is no disk.
  mut disk?: Disk
end

--- What a remove takes away: a file or a link, an empty directory, or whatever is there with all in it.
local enum Removal
  "file"
  "dir"
  "tree"
end

--- What [`Disk.fetch`] got.
local record Fetched
  look: Look
  --- All of the bytes; nil if the file is given open.
  data?: string
  open?: Open
end

--- The files of a disk. A link is given as it is: no call here follows one, and nothing is at a path through one.
local interface Disk is Tree
  --- Opens the file at `path` as `how` says. If nothing is there, makes it with the permission bits `mode`. If `new`,
  --- refuses a file that is there.
  create: function(Disk, path: string, how: How, mode: integer, new: boolean): (Open) | (nil, string, integer)
  make_directory: function(Disk, path: string, mode: integer): (true) | (false, string, integer)
  link: function(Disk, path: string, target: string): (true) | (false, string, integer)
  take_away: function(Disk, path: string, what: Removal): (true) | (false, string, integer)
  --- Makes a file with the bytes `data` and the permission bits `mode` at `path`, in the place of the file that is there, as
  --- a rename does: nobody finds it half written. ELOOP if a link is there. If `kept`, returns only once the disk keeps it;
  --- where that fails, the new file is there already.
  store: function(Disk, path: string, mode: integer, data: string, kept: boolean): (true) | (false, string, integer)
  --- As `rename`, but EEXIST if something is at `to`.
  rename_new: function(Disk, from: string, to: string): (true) | (false, string, integer)
  --- As [`Open.set`], for what is at `path`.
  set: function(Disk, path: string, mode: integer?, modified: integer?): (true) | (false, string, integer)
  --- The path that the file with the number `id` of [`Look`] has now; ENOENT where it has none. nil in a program that asks
  --- another one.
  path_of?: function(Disk, id: integer): (string) | (nil, string, integer)
  --- The mark of each file in `ids`, by its number in [`Look`], all of one moment, and of what a directory holds where it is
  --- true there.
  marks: function(Disk, ids: {integer: boolean}): ({integer: Mark}) | (nil, string, integer)
  --- Waits until the disk has had another count of changes than `seen`, and returns that and what changed since; nil and EINTR if the
  --- calling task is cancelled, or nil and EOPNOTSUPP if the system tells it of none. Without a last value, all can have changed. Each change is told after the last answer that did
  --- not have it. nil in a program that asks another one, and for a disk that does not tell.
  counted?: function(Disk, seen: integer): (integer, {Change}?) | (nil, integer)
  --- Returns all bytes of the file at `path`, or the first `most`, as an open, reads to the end and a close do, but with fewer
  --- waits. The field is nil in the program that serves the disk.
  whole?: function(Disk, path: string, most: integer): (string) | (nil, string, integer)
  --- Calls `told` in the calling task for each change, until the connection to the server ends, and returns the errno of that.
  --- The first call comes once the server tells of changes from then on. nil instead of a list says that all can have changed.
  --- EOPNOTSUPP is for a server that tells of none. The field is nil in the program that serves the disk.
  hear?: function(Disk, told: function(what: {Change}?)): integer
  --- Opens what is at `path` to be read, and reads all of it if it is a file of a disk with at most `most` bytes, in as few waits as
  --- possible. Any other file is given open, and nothing of it is read. The field is nil in the program that serves the disk.
  fetch?: function(Disk, path: string, most: integer): (Fetched) | (nil, string, integer)
  --- As [`FileTree.News`] says; nil in the program that serves the disk.
  listen?: function(Disk): (News) | (nil, string, integer)
end

--- Its number on each system.
local EFBIG <const> = 27

--- The most bytes that any [`FileTree.Bytes`] grows to.
local MOST <const> = 1 << 30

--- The bytes of a file that is written whole, as they change.
local class Bytes
  mut text: string
  --- What was written after `text`, not yet put with it, and the size of both.
  mut more: mut {string}
  mut size: integer
  --- The most bytes that it grows to.
  most: integer

  function whole(self): string
    if #self.more > 0 then
      self.text = self.text .. table.concat(self.more)
      self.more = {}
    end
    return self.text
  end

  --- At most `count` bytes from `at` on; "" at the end.
  function read(self, at: integer, count: integer): string
    local text = self:whole()
    -- `sub` would copy all of it.
    return if at == 0 and count >= #text then text elseif at >= #text then "" else text:sub(at + 1, at + math.min(count, #text - at)) end
  end

  --- Whether `count` bytes at `at` end within `most`.
  function takes(self, at: integer, count: integer): boolean
    return at <= self.most - count
  end

  --- Puts `data` at `at`, with zeros up to there. Refuses what would end after `most`.
  function write(self, at: integer, data: string): (true) | (false, string, integer)
    if data == "" then return true end
    if not self:takes(at, #data) then return false, sys.errno_message(EFBIG), EFBIG end
    if at == self.size then
      self.more[#self.more + 1] = data
      self.size = at + #data
      return true
    end
    local text = self:whole()
    self.text = text:sub(1, at) .. ("\0"):rep(at - #text) .. data .. text:sub(at + #data + 1)
    self.size = #self.text
    return true
  end

  --- Cuts the bytes to `size`, or adds zeros up to there. Refuses to grow past `most`.
  function resize(self, size: integer): (true) | (false, string, integer)
    if size > self.size and not self:takes(0, size) then
      return false, sys.errno_message(EFBIG), EFBIG
    end
    local text = self:whole()
    self.text = text:sub(1, size) .. ("\0"):rep(size - #text)
    self.size = size
    return true
  end
end

--- An open directory, which only says what it is.
local class OpenDirectory is Open
  is_dir: boolean
  its_look: Look

  function look(self): (Look) | (nil, string, integer)
    return self.its_look
  end

  function read(self, _: integer, _: integer): (string) | (nil, string, integer)
    return nil, sys.errno_message(sys.EISDIR), sys.EISDIR
  end

  function write(self, _: integer, _: string): (true) | (false, string, integer)
    return false, sys.errno_message(sys.EISDIR), sys.EISDIR
  end

  function resize(self, _: integer): (true) | (false, string, integer)
    return false, sys.errno_message(sys.EISDIR), sys.EISDIR
  end

  function sync(self): (true) | (false, string, integer)
    return true
  end

  function close(self, _: boolean): (true) | (false, string, integer)
    return true
  end
end

local record FileTree
  type Bytes = Bytes
  type Kind = Kind
  type Look = Look
  type Mark = Mark
  type Fetched = Fetched
  type Extent = Extent
  type Change = Change
  type News = News
  type How = How
  type Open = Open
  type Lockable = Lockable
  type Tree = Tree
  type Disk = Disk
  type Removal = Removal
end

--- An open directory, of which `look` is known.
function FileTree.directory(look: Look): Open
  local open: OpenDirectory = { is_dir = true, its_look = look, set = nil, asked = nil, where = nil, locks = nil }
  return open
end

--- The bytes `text`, for a file that starts with them. It grows to `most` bytes at most: 1 GiB if `most` is nil or
--- more.
function FileTree.bytes(text: string, most?: integer): Bytes
  return { text = text, more = {}, size = #text, most = math.min(most or MOST, MOST) }
end

--- Whether `name` can be the name of a file in a directory.
function FileTree.is_name(name: string): boolean
  return name ~= "" and name ~= "." and name ~= ".." and #name <= 255 and name:find("[/\0]") == nil
end

--- The directory that has `path`.
function FileTree.parent_of(path: string): string
  local parent = path:match("^(.*)/[^/]*$") or ""
  return if parent == "" then "/" else parent end
end

--- The name of `path` in its directory, "" for the root.
function FileTree.name_of(path: string): string
  return path:match("([^/]*)$") or ""
end

--- The time `seconds` and `ns` since 1970 in nanoseconds. One before 1677 or after 2262 is the nearest that they count, as
--- on a disk of macOS.
function FileTree.time(seconds: integer, ns: integer): integer
  if seconds >= math.maxinteger // 1000000000 then return math.maxinteger end
  if seconds <= math.mininteger // 1000000000 + 1 then return math.mininteger end
  return seconds * 1000000000 + math.min(math.max(ns, 0), 999999999)
end

--- A number for the file at `path`, the same in every program.
function FileTree.number_of(path: string): integer
  local number = 1
  for i = 1, #path do
    number = (number * 257 + path:byte(i)!) % 0x1fffffffffffff
  end
  return number
end

return FileTree
