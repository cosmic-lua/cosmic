--- Internal: files that functions of a program say ([`cosmic.directory`]), as [`./internal/cosmic/volume_calls.tl`] and
--- [`./internal/cosmic/disk_server.tl`] have them.
---
--- One function answers each question: "find" what is at a path, "list" a directory, "read", "write" or "append" to a
--- file, "make", "remove" or "rename" a name, and "follow" a stream. It answers "ok" and what was asked for, or "no", why
--- and an errno.
---
--- A file is read whole as it is opened, so that all its reads are of one moment, and written whole once its last
--- descriptor is closed. A file that takes each append has each write at once.

local MountedFiles = require("internal.cosmic.mounted_files")
local type Stream = require("cosmic.stream")
local sys = require("cosmic.sys")

local type Node = MountedFiles.Node

--- The bits of a mode that let anybody read, and write.
local READS <const>, WRITES <const> = 0x124, 0x92

local EIO <const>, ENXIO <const> = 5, 6

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- Who asks: the value of each variable that the files want.
local type Asker = {string: string}

--- The answer to one question: its fields, and for "follow" the function that writes the stream.
local type Answer = function(verb: string, path: string, data: string, asker: Asker): ({string}, function(Stream.Writer)?)

--- A new file that has no place among the others until a rename gives its bytes to one of them.
local record Draft
  path: string
  mode: integer
  mut text: string
end

--- An open file or directory.
local class Handle
  node: Node
  draft?: Draft
  reads: boolean
  --- Whether each write goes to the function at once, to be appended.
  live: boolean
  --- Who opened it, for the functions that take what it wrote.
  asker: Asker
  --- Why such a write was refused. The close fails too, as who wrote may not have looked: the pump of a program's output
  --- does not.
  mut lost?: {why: string, errno: integer}
  mut text: string
  --- What was written after `text`, not yet put with it.
  mut more: mut {string}
  mut size: integer
  --- Whether the function is still to have what was written.
  mut unsent: boolean
  mut users: integer

  function whole(self): string
    if #self.more > 0 then
      self.text = self.text .. table.concat(self.more)
      self.more = {}
    end
    return self.text
  end
end

--- What all who ask share: the drafts, and the open files.
local record Shared
  drafts: mut {string: Draft}
  handles: mut {integer: Handle}
  mut last: integer
end

--- A number for the file at `path`, the same in every program.
local function number_of(path: string): integer
  local number = 1
  for i = 1, #path do
    number = (number * 257 + path:byte(i)!) % 0x1fffffffffffff
  end
  return number
end

local class FunctionFiles is MountedFiles.Files
  --- The number every [`sys.Stat`] of a file here has as its device.
  device: integer
  answer: Answer
  --- Who asks through these.
  asker: Asker
  shared: Shared
  --- What opens a stream for this program itself; nil where no other can serve it.
  mut opens?: function(path: string): (integer) | (nil, string, integer)

  --- The same files, for another who asks.
  function for_asker(self, asker: Asker): FunctionFiles
    return {
      device = self.device, answer = self.answer, asker = asker, shared = self.shared, opens = self.opens,
      served = self.served, whole = true, locks = nil, log = nil, source = nil, snapshot = nil, key = nil, locked = false,
      placeholder = false, database_locks = {}, told = nil, reserved = nil, changes = nil,
    }
  end

  --- What the function says, without the "ok".
  function ask(self, verb: string, path: string, data?: string, asker?: Asker): ({string}) | (nil, string, integer)
    local reply = self.answer(verb, path, data or "", asker or self.asker)
    if reply[1] == "ok" then return table.move(reply, 2, #reply, 1, {}) end
    return nil, reply[2] or "refused", math.tointeger(tonumber(reply[3])) or EIO
  end

  --- Writes the stream at `path` to `reader` until it ends: for one that another program opened.
  function stream(self, path: string, reader: Stream.Writer): (true) | (nil, string, integer)
    local reply, follow = self.answer("follow", path, "", self.asker)
    if reply[1] ~= "ok" or follow == nil then
      return nil, reply[2] or "refused", math.tointeger(tonumber(reply[3])) or EIO
    end
    follow(reader)
    return true
  end

  function find(self, path: string): (Node) | (nil, string, integer)
    local at = (assert(sys.clock_gettime(sys.CLOCK_REALTIME)))
    local draft = self.shared.drafts[path]
    if draft ~= nil then
      return { id = number_of(path), path = path, kind = "file", mode = draft.mode, size = #draft.text, modified = at, changed = at, target = "" }
    end
    local said, why, errno = self:ask("find", path)
    if said == nil then return nil, why, errno end
    local kind = said[1]
    return {
      id = number_of(path),
      path = path,
      kind = if kind == "dir" then "dir" elseif kind == "fifo" then "fifo" else "file" end,
      mode = math.tointeger(tonumber(said[2])) or 0,
      size = 0,
      modified = at,
      changed = at,
      target = "",
      live = said[3] == "live",
    }
  end

  function held(self, id: integer): (Node) | (nil, string, integer)
    local handle = self.shared.handles[id]
    if handle == nil then return nil, refused(sys.ENOENT) end
    return { ...handle.node, size = handle.size }
  end

  function stat(self, node: Node): sys.Stat
    local kind_bits = if node.kind == "dir" then 0x4000 elseif node.kind == "fifo" then 0x1000 else 0x8000 end
    local seconds, ns = node.modified // 1000000000, node.modified % 1000000000
    return {
      size = node.size,
      mode = kind_bits | node.mode,
      kind = node.kind,
      mtime = seconds,
      mtime_ns = ns,
      atime = seconds,
      atime_ns = ns,
      ctime = seconds,
      ctime_ns = ns,
      ino = node.id,
      dev = self.device,
      nlink = 1,
      uid = sys.geteuid(),
      gid = sys.getegid(),
    }
  end

  function list(self, path: string): (mut {string: sys.Kind}) | (nil, string, integer)
    local said, why, errno = self:ask("list", path)
    if said == nil then return nil, why, errno end
    local names: mut {string: sys.Kind} = {}
    for i = 1, #said - 1, 2 do
      local name, kind = said[i]!, said[i + 1]
      names[name] = if kind == "dir" then "dir" elseif kind == "fifo" then "fifo" else "file" end
    end
    return names
  end

  function make(self, path: string, kind: sys.Kind, mode: integer, target?: string): (Node) | (nil, string, integer)
    local there, why, errno = self:find(path)
    if there ~= nil then return nil, refused(sys.EEXIST) end
    if errno ~= sys.ENOENT then return nil, why, errno end
    local said, make_why, make_errno = self:ask("make", path, kind .. " " .. tostring(mode) .. " " .. (target or ""))
    if said == nil then
      -- A function that makes nothing says which files there are.
      if make_errno == sys.ENOSYS then
        return nil, refused(if kind == "file" then sys.ENOENT else sys.EPERM end)
      end
      return nil, make_why, make_errno
    end
    return self:find(path)
  end

  function make_temporary(self, path: string, mode: integer): (Node) | (nil, string, integer)
    if self.shared.drafts[path] ~= nil then return nil, refused(sys.EEXIST) end
    self.shared.drafts[path] = { path = path, mode = mode, text = "" }
    return self:find(path)
  end

  function open(self, node: Node, how: MountedFiles.Opening): (integer) | (nil, string, integer)
    local path = node.path or "/"
    local draft = self.shared.drafts[path]
    local text = if draft ~= nil then draft.text else "" end
    local live = false
    if node.kind == "file" and draft == nil then
      if (how.reads and (node.mode & READS) == 0) or (how.writes and (node.mode & WRITES) == 0) then
        return nil, refused(sys.EACCES)
      end
      live = node.live == true and how.writes and how.appends and not how.empties
      if not how.empties and (node.mode & READS) ~= 0 and (how.reads or (how.writes and not live)) then
        local said, why, errno = self:ask("read", path)
        if said == nil then return nil, why, errno end
        text = said[1] or ""
      end
    end
    if how.empties then text = "" end
    local shared = self.shared
    shared.last = shared.last + 1
    shared.handles[shared.last] = {
      node = node,
      draft = draft,
      reads = how.reads,
      live = live,
      asker = self.asker,
      lost = nil,
      text = text,
      more = {},
      size = #text,
      unsent = how.empties and how.writes,
      users = 0,
    }
    return shared.last
  end

  function connect(self, node: Node, how: MountedFiles.Opening): (integer) | (nil, string, integer)
    if how.writes then return nil, refused(sys.EACCES) end
    local opens = self.opens
    if opens == nil then return nil, refused(ENXIO) end
    if how.waits then
      return nil, "this program serves the stream, and cannot stand still to read it: open it with sys.O_NONBLOCK", 0
    end
    return opens(node.path or "/")
  end

  function settle(self, id: integer): (true) | (false, string, integer)
    local handle = self.shared.handles[id]
    if handle == nil or not handle.unsent then return true end
    handle.unsent = false
    local draft = handle.draft
    if draft ~= nil then
      draft.text = handle:whole()
      return true
    end
    local said, why, errno = self:ask("write", handle.node.path or "/", handle:whole(), handle.asker)
    if said == nil then return false, why, errno end
    return true
  end

  function count(self, id: integer, by: integer): (true) | (false, string, integer)
    local handle = self.shared.handles[id]
    if handle == nil then return true end
    handle.users = handle.users + by
    if handle.users > 0 then return true end
    local done, why, errno = self:settle(id)
    self.shared.handles[id] = nil
    if not done then return false, why, errno end
    local lost = handle.lost
    if lost ~= nil then return false, lost.why, lost.errno end
    return true
  end

  function read(self, id: integer, at: integer, count: integer): (string) | (nil, string, integer)
    local handle = self.shared.handles[id]
    if handle == nil then return nil, refused(sys.EBADF) end
    return handle:whole():sub(at + 1, at + count)
  end

  function copy(self, _: integer, _: integer): (true) | (nil, string, integer)
    -- No file here is a program.
    return nil, refused(sys.EACCES)
  end

  function write(self, id: integer, at: integer?, data: string): (integer) | (nil, string, integer)
    local handle = self.shared.handles[id]
    if handle == nil then return nil, refused(sys.EBADF) end
    if handle.live then
      local said, why, errno = self:ask("append", handle.node.path or "/", data, handle.asker)
      if said == nil then
        handle.lost = { why = why, errno = errno }
        return nil, why, errno
      end
      if handle.reads then handle.more[#handle.more + 1] = data end
      handle.size = handle.size + #data
      return handle.size
    end
    local start = at or handle.size
    handle.unsent = true
    if start == handle.size then
      handle.more[#handle.more + 1] = data
      handle.size = start + #data
      return handle.size
    end
    local text = handle:whole()
    handle.text = text:sub(1, start) .. ("\0"):rep(start - #text) .. data .. text:sub(start + #data + 1)
    handle.size = #handle.text
    return start + #data
  end

  function resize(self, id: integer, size: integer): (true) | (false, string, integer)
    local handle = self.shared.handles[id]
    if handle == nil then return false, refused(sys.EBADF) end
    if handle.live then return false, refused(sys.EINVAL) end
    local text = handle:whole()
    handle.text = text:sub(1, size) .. ("\0"):rep(size - #text)
    handle.size = size
    handle.unsent = true
    return true
  end

  function marks(self, _: {integer: boolean}): ({integer: MountedFiles.Mark}) | (nil, string, integer)
    return nil, refused(sys.EOPNOTSUPP)
  end

  --- Asks the function to remove `path`. One that removes nothing refuses.
  function remove(self, path: string): (true) | (false, string, integer)
    local there, why, errno = self:find(path)
    if there == nil then return false, why, errno end
    local said, remove_why, remove_errno = self:ask("remove", path)
    if said ~= nil then return true end
    if remove_errno == sys.ENOSYS then return false, refused(sys.EPERM) end
    return false, remove_why, remove_errno
  end

  function unlink(self, path: string): (true) | (false, string, integer)
    if self.shared.drafts[path] ~= nil then
      self.shared.drafts[path] = nil
      return true
    end
    return self:remove(path)
  end

  function rmdir(self, path: string): (true) | (false, string, integer)
    return self:remove(path)
  end

  function remove_tree(self, path: string): (true) | (false, string, integer)
    local done, why, errno = self:unlink(path)
    if not done and errno ~= sys.ENOENT then return false, why, errno end
    return true
  end

  --- Gives the bytes of a new file to the one at `to`, or asks the function to move a name.
  function rename(self, from: string, to: string, new: boolean, _?: MountedFiles.Move): (true) | (false, string, integer)
    local draft = self.shared.drafts[from]
    if draft ~= nil then
      local said, why, errno = self:ask("write", to, draft.text)
      if said == nil then return false, why, errno end
      self.shared.drafts[from] = nil
      return true
    end
    local said, why, errno = self:ask("rename", from, to .. "\0" .. (if new then "new" else "" end))
    if said ~= nil then return true end
    -- No other file has another name: as between two file systems.
    if errno == sys.ENOSYS then return false, refused(sys.EXDEV) end
    return false, why, errno
  end

  function set(self, id: integer, _: integer?, _: integer?): (true) | (false, string, integer)
    -- The mode of a new file goes with its name.
    local handle = self.shared.handles[id]
    if handle ~= nil and handle.draft ~= nil then return true end
    return false, refused(sys.EPERM)
  end

  function lock(self, _: integer, _: MountedFiles.Holder, _: string): boolean
    return false
  end

  function lock_database(self, _: integer, _: integer, _: integer): boolean
    return false
  end
end

local record function_files
  type FunctionFiles = FunctionFiles
  type Answer = Answer
  type Asker = Asker
  number_of: function(path: string): integer
end

--- The files that `answer` says, for `asker`, as the device `device`. `served` says where another program asks for them.
function function_files.new(answer: Answer, asker: Asker, device: integer, served?: string): FunctionFiles
  return {
    device = device, answer = answer, asker = asker, shared = { drafts = {}, handles = {}, last = 0 }, opens = nil,
    served = served, whole = true, locks = nil, log = nil, source = nil, snapshot = nil, key = nil, locked = false,
    placeholder = false, database_locks = {}, told = nil, reserved = nil, changes = nil,
  }
end

function_files.number_of = number_of

return function_files
