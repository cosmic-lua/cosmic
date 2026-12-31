--- A directory whose files a program serves. [`Directory.serve`] puts one at a path, and the programs that this one
--- then starts, and those that they start, read and write its files with the calls that they use for any file:
--- [`cosmic.fs`], the shell's `cat` and `>`. So a program shows what it holds as files, as `/proc` does, and needs no
--- command or protocol of its own. It is the same on Linux, on macOS and in a web page.
---
---     Poll.run(function()
---       local note = "hello\n"
---       local files <close> = assert(Directory.serve("/tmp/notes", function(path: string): Directory.File?
---         if path == "" then
---           return { names = function(): {string} return { "today" } end }
---         elseif path == "today" then
---           return {
---             read = function(): string return note end,
---             write = function(data: string): true note = data; return true end,
---           }
---         end
---         return nil
---       end))
---       local line = "tr a-z A-Z < /tmp/notes/today > /tmp/notes/today"
---       assert(Child.run({ "cosmic", "sh", "-c", line }, { timeout_ns = Child.FOREVER }))
---     end)
---
--- One function says what is at a path, and what is there says by its functions what it can do ([`Directory.File`]). A
--- call that it has no function for is refused, as the file's permission bits say.
---
--- - `read` is called once for each time that a program opens the file to read it, which so sees one moment of it.
--- - `write` is called with all that a program wrote, once it closes the file: `>` replaces a text in one step. A program
---   that ends before that has written nothing.
--- - `append` is called at each write of a program that opened the file to append, as `>>` does.
--- - A task that is cancelled still writes what it wrote so far, as its `<close>` runs.
--- - `follow` makes the file a stream, which shows as a named pipe. It runs for each reader, whose reads wait for what
---   comes, and is cancelled when the reader closes it or ends.
---
--- What a function fails with reaches the program that made the call: its words, or the errno where it has one. A refused
--- `write` or `append` fails the close, which [`Fs.write`] and the shell tell of.
---
--- What differs from a disk:
---
--- - Only cosmic programs see it, those that hold [`cosmic.volume`], as the `cosmic` tool does; one that a policy holds
---   does not. Any other can have a file of it as a standard stream.
--- - A name is made, removed or renamed only by a function for it: `make`, `remove` and `rename`. None is locked, and no
---   database is kept there, as a file is read and written whole.
--- - A size is 0 until the file is open, and every time is now.
---
--- The files are a disk at a socket (doc/guides/disk.md): the programs that this one starts are each a session of it.
--- [`Directory.listen`] serves them at a socket that it is given, for other programs to mount ([`cosmic.disk`]).

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Env = require("cosmic.env")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local disk_server = require("internal.cosmic.disk_server")
local function_files = require("internal.cosmic.function_files")
local ninep = require("internal.cosmic.ninep")
local remote_files = require("internal.cosmic.remote_files")
local sys = require("cosmic.sys")
local volume_calls = require("internal.cosmic.volume_calls")
local Wasm = require("internal.cosmic.wasm")

--- A directory that is served. Hold it in a `<close>` variable, or close it with `close`.
local class Served
  --- The files. Leave them to the calls of this class.
  files: function_files.FunctionFiles
  --- What answers each session. Leave it to `close`.
  server: disk_server.Served
  --- The directory of the socket; nil in a page.
  folder: string?
  --- The socket that [`Directory.listen`] was given, which goes with it.
  socket: string?
  --- Whether it is closed.
  mut closed: boolean

  --- Takes the directory away, and ends each session and stream. A program that still has it finds that the files cannot
  --- be read. A second close does nothing.
  function close(self)
    if self.closed then return end
    self.closed = true
    volume_calls.close(self.files)
    local _ = volume_calls.unmount(self.files)
    self.server:close()
    local folder = self.folder
    if folder ~= nil then local _, _ = Fs.remove_tree(folder) end
    local socket = self.socket
    if socket ~= nil then local _, _ = Fs.remove(socket) end
  end

  function __close(self)
    self:close()
  end
end

local record Directory
  --- A directory that is served, as [`Directory.serve`] gives it.
  type Served = Served

  --- What is at a path: a directory with `names`, a stream with `follow`, or else a file with those of the others that it
  --- can do.
  record File
    --- The names in a directory. Each is asked for by its path too, to say what it is, and one that is nothing is left out.
    names?: function(): ({string}) | (nil, Failure)
    --- What the file holds now.
    read?: function(): (string) | (nil, Failure)
    --- Takes a new content whole. Where there is only `append`, that is given it.
    write?: function(data: string): (true) | (nil, Failure)
    --- Takes more content. Without it, what is appended comes to `write`, after what `read` gave.
    append?: function(data: string): (true) | (nil, Failure)
    --- Writes to one reader what comes, until there is no more. It is a task, and its waits fail once the reader has gone.
    follow?: function(reader: Stream.Writer)
    --- Makes a new file or directory (`kind` "file" or "dir") with the name `name` in this directory. A file is then
    --- written as any other.
    make?: function(name: string, kind: string): (true) | (nil, Failure)
    --- Removes what has the name `name` in this directory.
    remove?: function(name: string): (true) | (nil, Failure)
    --- Of the directory "" alone: moves what is at the path `from` to the path `to`, in place of what is there.
    rename?: function(from: string, to: string): (true) | (nil, Failure)
  end

  record Options
    --- Variables of the environment whose values the program that asks tells, "" for one that it does not have: so that
    --- a file can be another one for each.
    env?: {string}
  end

  --- Who asks: the value of each variable of [`Options.env`].
  type Asker = {string: string}
end

--- What `file` is, as a program sees it: its kind, its permission bits, and whether it takes each write that appends.
local function shape_of(file: Directory.File): string, integer, string
  if file.names ~= nil then return "dir", 0x16d, "" end
  if file.follow ~= nil then return "fifo", 0x124, "" end
  local reads = if file.read ~= nil then 0x124 else 0 end
  local writes = if file.write ~= nil or file.append ~= nil then 0x80 else 0 end
  return "file", reads | writes, if file.append ~= nil then "live" else "" end
end

--- What is sent for a question, and the function of the stream that follows it.
local record Reply
  fields: {string}
  follow?: function(reader: Stream.Writer)
end

local function no(errno: integer): Reply
  return { fields = { "no", sys.errno_message(errno), tostring(errno) } }
end

local function failed(why: Failure): Reply
  return { fields = { "no", why.message, tostring(why.errno) } }
end

--- What is at a path, for who asks.
local type At = function(path: string, asker: Directory.Asker): Directory.File?

--- The path of the directory of `path`, and its last name.
local function parent_of(path: string): string, string
  local folder, name = path:match("^(.*)/([^/]*)$")
  if folder == nil then return "", path end
  return folder, name!
end

--- Does what is asked of `path`, which is "" for the directory itself; for "follow", also the function of the stream.
local function answered(at: At, verb: string, path: string, data: string, asker: Directory.Asker): Reply
  if verb == "make" or verb == "remove" then
    local folder, name = parent_of(path)
    local parent = at(folder, asker)
    if parent == nil then return no(sys.ENOENT) end
    if verb == "make" then
      local make = parent.make
      if make == nil then return no(sys.ENOSYS) end
      local made, why = make(name, data:match("^(%S+)") or "file")
      if made == nil then return failed(why) end
      return { fields = { "ok" } }
    end
    local remove = parent.remove
    if remove == nil then return no(sys.ENOSYS) end
    local removed, why = remove(name)
    if removed == nil then return failed(why) end
    return { fields = { "ok" } }
  end
  if verb == "rename" then
    local root = at("", asker)
    local rename = if root ~= nil then root.rename else nil end
    if rename == nil then return no(sys.ENOSYS) end
    local to = data:match("^([^%z]*)") or ""
    local moved, why = rename(path, (to:gsub("^/", "")))
    if moved == nil then return failed(why) end
    return { fields = { "ok" } }
  end
  local file = at(path, asker)
  if file == nil then return no(sys.ENOENT) end
  local kind, mode, live = shape_of(file)
  if verb == "find" then return { fields = { "ok", kind, tostring(mode), live } } end
  if verb == "list" then
    local names = file.names
    if names == nil then return no(sys.ENOTDIR) end
    local listed, why = names()
    if listed == nil then return failed(why) end
    local reply: mut {string} = { "ok" }
    for _, name in ipairs(listed) do
      local one = at(if path == "" then name else path .. "/" .. name end, asker)
      if one ~= nil then
        local its_kind = shape_of(one)
        reply[#reply + 1] = name
        reply[#reply + 1] = its_kind
      end
    end
    return { fields = reply }
  end
  if verb == "follow" then
    local follow = file.follow
    if follow == nil then return no(sys.EACCES) end
    return { fields = { "ok" }, follow = follow }
  end
  if kind == "dir" then return no(sys.EISDIR) end
  if verb == "read" then
    local read = file.read
    if read == nil then return no(sys.EACCES) end
    local text, why = read()
    if text == nil then return failed(why) end
    return { fields = { "ok", text } }
  end
  if verb ~= "write" and verb ~= "append" then return no(sys.ENOSYS) end
  local takes = if verb == "append" then file.append else file.write or file.append end
  if takes == nil then return no(sys.EACCES) end
  local done, why = takes(data)
  if done == nil then return failed(why) end
  return { fields = { "ok" } }
end

--- The same, with what a function raises as a failure for the one who asked: it ends no server.
local function answer(at: At, verb: string, path: string, data: string, asker: Directory.Asker): ({string}, function(Stream.Writer)?)
  local reply: Reply = { fields = {} }
  local ran, raised = pcall(function() reply = answered(at, verb, path:sub(2), data, asker) end)
  if not ran then return { "no", tostring(raised), "0" }, nil end
  return reply.fields, reply.follow
end

--- Opens the stream at `path` for this program itself, which serves it at `address`: a descriptor that never waits.
local function opens(address: Net.Address, path: string): (integer) | (nil, string, integer)
  local conn, why = Net.connect(address)
  if conn == nil then return nil, why.message, why.errno end
  local function shut()
    local _, _ = conn:close()
  end
  -- This program serves the stream too, so each wait here lets its task answer.
  local function ask(kind: integer, tag: integer, values: {ninep.Value}): (ninep.Message) | (nil, string, integer)
    local sent, unsent = conn:write(ninep.encode(kind, tag, values))
    if sent == nil then
      shut()
      return nil, unsent.message, 0
    end
    local reply = disk_server.receive(conn, ninep.MOST)
    if reply == nil then
      shut()
      return nil, "the stream was not served", 0
    end
    if reply.type == ninep.Rlerror then
      shut()
      return nil, "refused", ninep.from_linux(reply:int(1))
    end
    if reply.type ~= kind + 1 then
      shut()
      return nil, "refused", 5
    end
    return reply
  end
  local version, version_why, version_errno = ask(ninep.Tversion, ninep.NOTAG, { ninep.MSIZE, ninep.VERSION })
  if version == nil then return nil, version_why, version_errno end
  local attached, attach_why, attach_errno = ask(ninep.Tattach, 1,
    { 0, ninep.NOFID, "", ninep.aname("cosmic.stream", path), sys.geteuid() })
  if attached == nil then return nil, attach_why, attach_errno end
  local fd, dup_why, dup_errno = sys.dup(conn.fd)
  local _, _ = conn:close()
  if fd == nil then return nil, dup_why, dup_errno end
  local _, _, _ = sys.set_nonblocking(fd, true)
  return fd
end

--- Serves what `at` says to each connection of `listener`, and mounts it at `directory` for this program when there is
--- one. `folder` or `socket` goes at `close`.
local function started(listener: Net.Listener, at: At, options: Directory.Options?, directory: string?, folder: string?,
                       socket: string?): (Directory.Served) | (nil, Failure)
  local variables = (options or {}).env or {}
  -- This program asks with the values that it has at each call, read when it asks.
  local own: {string: string} = {}
  local served = remote_files.served(listener.address)
  local files = function_files.new(function(verb: string, path: string, data: string, asker: function_files.Asker): ({string}, function(Stream.Writer)?)
    if asker == own then
      local now: mut {string: string} = {}
      for _, name in ipairs(variables) do
        now[name] = Env.get(name) or ""
      end
      asker = now
    end
    return answer(at, verb, path, data, asker)
  end, own, remote_files.device_of(served), served)
  local bound = listener.address
  files.opens = function(path: string): (integer) | (nil, string, integer)
    return opens(bound, path)
  end
  if directory ~= nil then
    local mounted, mount_why, errno = volume_calls.mount(files, directory)
    if not mounted then return nil, Failure.of_errno(errno, mount_why, directory) end
  end
  local server = disk_server.serve(files, listener, {
    variables = variables,
    whole = true,
    for_asker = function(asker: {string: string}): function_files.FunctionFiles
      return files:for_asker(asker)
    end,
    stream = function(path: string, asker: {string: string}, reader: Stream.Writer): (true) | (nil, string, integer)
      return files:for_asker(asker):stream(path, reader)
    end,
  })
  return { files = files, server = server, folder = folder, socket = socket, closed = false }
end

--- Serves a directory at `directory`, an absolute path whose parent is there, in a task of [`Poll.run`]. What is there
--- already is hidden meanwhile. `at` says what is at a path within it, such as "today" or "2/body", and "" for the
--- directory itself; nil where there is nothing. It is asked at each call, and `asker` holds what [`Directory.Options`]'s
--- `env` asked for. This program sees the files too, but opens a stream of its own only with [`sys.O_NONBLOCK`], as it cannot
--- write what it stands still to read.
function Directory.serve(directory: string, at: function(path: string, asker: Directory.Asker): Directory.File?,
                         options?: Directory.Options): (Directory.Served) | (nil, Failure)
  if not Poll.in_task() then error("directory: Directory.serve outside a task of Poll.run", 2) end
  local folder: string? = nil
  local address = Net.tcp("127.0.0.1", 0)
  if not Wasm.here then
    local made, why = Fs.mkdtemp("cosmic-directory-")
    if made == nil then return nil, why end
    folder = made
    address = Net.unix(made .. "/socket")
  end
  local listener, why = Net.listen(address)
  if listener == nil then
    if folder ~= nil then local _, _ = Fs.remove_tree(folder) end
    return nil, why
  end
  local served, unserved = started(listener, at, options, directory, folder, nil)
  if served == nil then
    local _, _ = listener:close()
    if folder ~= nil then local _, _ = Fs.remove_tree(folder) end
    return nil, unserved
  end
  return served
end

--- Serves the same files as a disk at the Unix socket `socket`, in a task of [`Poll.run`], and mounts them nowhere. Other
--- programs mount the disk, as `cosmic machine --disk SOCKET` and [`Disk.mount`] do (doc/guides/disk.md). The socket has
--- mode 0600, takes the place of a socket that nobody serves, and is removed at `close`. A page has no Unix socket.
function Directory.listen(socket: string, at: function(path: string, asker: Directory.Asker): Directory.File?,
                          options?: Directory.Options): (Directory.Served) | (nil, Failure)
  if not Poll.in_task() then error("directory: Directory.listen outside a task of Poll.run", 2) end
  local listener, why = Net.listen(Net.unix(socket), { mode = 0x180, stale = "replace" })
  if listener == nil then return nil, why end
  return started(listener, at, options, nil, nil, socket)
end

return Directory
