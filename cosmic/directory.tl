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
--- call that it has no function for is refused, and the file's permission bits say so, but for one with `open`.
---
--- - `read` is called once for each time that a program opens the file to read it, which so sees one moment of it, and for
---   each open that writes and keeps what is there.
--- - `write` is called with all that a program wrote, once it closes the file: `>` replaces a text in one step. A program
---   that ends before that has written nothing, and so has one whose directory closes first.
--- - `append` is called at each write of a program that opened the file to append, as `>>` does.
--- - A task that is cancelled still writes what it wrote so far, as its `<close>` runs.
--- - A cancel, or Ctrl-C in a shell, ends the wait for a `write` or `append` of a file that another program serves. That
---   program goes on with it, so look whether it was done.
--- - `open` is called once for each time that a program opens the file, in place of `read`, `write` and `append`, and returns what
---   that program then reads and writes ([`Directory.Open`]). A read there can wait: so a file can tell of each event as
---   it comes, or hold a question and then its answer.
---
--- What a function fails with reaches the program that made the call: its words, or the errno where it has one. A refused
--- `write` or `append` fails the close, which [`Fs.write`] and the shell tell of. So does a refused `close` of a [`Directory.Open`].
---
--- What differs from a disk:
---
--- - Only cosmic programs see it, those that hold [`cosmic.volume`], as the `cosmic` tool does; one that a policy holds
---   does not. Any other can have a file of it as a standard stream. One that it reads is read to its end first, so a file
---   of events is of no use there.
---   TODO: hand on what comes as it comes, once a program that serves a terminal's files needs it.
--- - No file is made there, and none is locked. The function decides which there are. A directory can take `mkdir`, `rm` and
---   `mv` by the functions `make`, `remove` and `move` of its [`Directory.File`], and refuses them without these.
--- - A size is 0 until the file is open, and for one with `open` it is what `size` says. A time is now unless `modified`
---   says another.
---
--- Two programs can each serve files that the other reads. A call that waits for the other program lets the other tasks
--- run, and those that answer are among them. Outside [`Poll.run`] such a call holds the program, as a call of the system
--- does.
---
--- The programs speak 9P2000.L, the file protocol that Linux has for the files of another computer. What serves also answers
--- plain 9P2000, which Inferno calls Styx, so the clients of Plan 9, of Inferno and of Go programs can have the files. There a file that has
--- only `append` is one that only grows: each write goes to `append`.
---
--- [`Directory.bind`] and [`Directory.unmount`] change what this program and those that it starts find by a path, as Inferno's
--- `bind` and `unmount` do.
---
--- [`Directory.serve`] is for the programs that this one starts. For any other, [`Directory.listen`] serves the same files at
--- a socket that has a name, and a program there puts them at a path with [`Directory.mount`]. For a program on another
--- computer, [`Directory.accept`] serves them over a WebSocket of a web server, and [`Directory.serve_connections`] on the
--- connections of any listener, such as one of a tailnet, with files that can depend on who connects. A program that has a connection
--- already mounts the files at its other end with [`Directory.mount_connection`] or [`Directory.mount_websocket`].

local Clock = require("cosmic.clock")
local cache_tree = require("internal.cosmic.cache_tree")
local Defer = require("cosmic.defer")
local disk_files = require("internal.cosmic.disk_files")
local Failure = require("cosmic.failure")
local FileTree = require("internal.cosmic.file_tree")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local type MountedFiles = require("internal.cosmic.mounted_files")
local Mounts = require("internal.cosmic.mounts")
local ninep_address = require("internal.cosmic.ninep_address")
local ninep_client = require("internal.cosmic.ninep_client")
local ninep_server = require("internal.cosmic.ninep_server")
local Poll = require("cosmic.poll")
local private_socket = require("internal.cosmic.private_socket")
local type Server = require("cosmic.http.server")
local programs = require("internal.cosmic.programs")
local served_files = require("internal.cosmic.served_files")
local sys = require("cosmic.sys")
local volume_calls = require("internal.cosmic.volume_calls")
local Waits = require("internal.cosmic.waits")
local Wasm = require("internal.cosmic.wasm")
local type WebSocket = require("cosmic.http.websocket")

--- A directory that is served or mounted. Hold it in a `<close>` variable, or close it with `close`.
local class Served
  --- The files at a path of this program; nil for those of [`Directory.listen`]. Leave them to the calls of this class.
  files?: MountedFiles.Files
  --- What answers the programs that have the files; nil for a mount without a cache. Leave it to `close`.
  server?: ninep_server.Served
  --- The socket, if [`Directory.serve`] or a mount with a cache made one.
  socket?: private_socket.Private
  --- Ends the connections of a mount; nil for any other, and for [`Directory.mount_services`]. Leave it to `close`.
  hang_up?: function()
  --- The cache of a mount. Leave it to `close`.
  cache?: cache_tree.Cache
  --- Whether it is closed.
  mut closed: boolean

  --- Takes the directory away, and ends each read that waits. A program that still has it finds that the files cannot be
  --- read. The files of a mount stay with the program that serves them. A second close does nothing.
  function close(self)
    if self.closed then return end
    self.closed = true
    local files, server = self.files, self.server
    -- First, as what closes the files would wait behind a write that the other end does not take.
    local hang_up = self.hang_up
    if hang_up ~= nil then hang_up() end
    if files ~= nil then
      volume_calls.close(files)
      local _ = volume_calls.unmount(files)
    end
    if server ~= nil then server:close() end
    local socket = self.socket
    if socket ~= nil then socket:close() end
    if self.cache ~= nil then self.cache!:close() end
  end

  function __close(self)
    self:close()
  end
end

--- Its number on each system.
local EFBIG <const> = 27

--- How long [`Directory.mount_connection`] waits for the server to answer, unless it is told otherwise.
local CONNECT_NS <const> = Clock.seconds(30)

local record Directory
  --- A directory that is served or mounted, as each function here gives it.
  type Served = Served

  --- Says what is at a path within the directory, such as "today" or "2/body", and "" for the directory itself; nil where
  --- there is nothing. It is asked at each call.
  ---
  --- `user` is the name that the program gave as it connected. [`Directory.mount`] gives the number of its process, and a
  --- program that serves files sees them with its own. The system says at a Unix socket which process connected, so a number
  --- is the process id of that one, as this program sees it. A name of digits that is not its number, or that comes another
  --- way, as over TCP, gives "". A program that passes on what another sends is the one that connected: if both have the same
  --- number, each in a pid namespace of its own, it is taken for the other. In a page or an app, where the system does not say
  --- who connected, the number is what the program gave. Nothing checks any other name, so it tells for sure who calls only
  --- where all callers come through a program that sets it.
  type At = function(path: string, user: string): Directory.File?

  --- What is at a path: a directory with `names`, a file with `open`, or else a file with those of the others that it can
  --- do.
  record File
    --- The names in a directory. Each is asked for by its path too, to say what it is, and one that is nothing is left out.
    names?: function(): ({string}) | (nil, Failure)
    --- Makes the directory `name` in this one, as `mkdir` does. It is asked only for a name that is not there.
    make?: function(name: string): (true) | (nil, Failure)
    --- Takes away what has the name `name` in this directory, as `rmdir` and `rm` do. `rm -r` calls this once, for the whole.
    remove?: function(name: string): (true) | (nil, Failure)
    --- Takes what is at `from`, a path of these files such as "work/2", into this directory with the name `name`, as `mv` does.
    --- `from` can be in this directory too: that is a new name. There can be something with the name `name` already, which
    --- this takes the place of, or refuses. Without `move`, `mv` finds another file system here, and copies.
    move?: function(from: string, name: string): (true) | (nil, Failure)
    --- Returns what the file holds now. An open that only writes calls it too, unless it empties the file or goes to
    --- `append`, because what the program does not write over stays. If there is no content yet, fail with ENOENT
    --- (`Failure.system(sys.ENOENT, path)`): an open that only writes then starts from an empty file. After any other
    --- failure that open fails, because a write could lose what is there.
    read?: function(): (string) | (nil, Failure)
    --- Takes a new content whole. Where there is only `append`, that is given it.
    write?: function(data: string): (true) | (nil, Failure)
    --- Takes more content. Without it, what is appended comes to `write`, after what `read` gave.
    append?: function(data: string): (true) | (nil, Failure)
    --- The most bytes that a program can make the file grow to, 1 GiB if nil or more. The server keeps what a program
    --- writes in memory until the program closes the file, so each open of the file costs up to `most` bytes, or what
    --- `read` gave if that is more. A write that ends past `most`, or a resize that makes the file longer than that, is
    --- refused with EFBIG. A program hears of a refused write at once, at its next `fsync` or at the close. After a refused
    --- write, `write` is not called.
    ---
    --- `most` has no effect where the server keeps nothing. That is so for a file with `open`, and for a program that opens a
    --- file with `append` as `>>` does and does not read it. `open` and `append` see each write, and can refuse it.
    most?: integer
    --- Opens the file for one program. A `how` that the file cannot do is refused by a Failure, or by an [`Open`] without
    --- the function for it.
    open?: function(how: How): (Open) | (nil, Failure)
    --- The number of bytes that a file with `open` has now, for `ls` and for a program that reads from the end. 0 if nil.
    size?: function(): integer
    --- The permission bits of a file with `open`, for `ls`: 0x1a4 (rw-r--r--) if nil. They only tell: what the file can do
    --- is what its [`Open`] has.
    mode?: integer
    --- When it changed last, in nanoseconds since 1970 ([`cosmic.clock`]). Now if nil.
    modified?: function(): integer
  end

  --- What [`Directory.mount`] takes.
  record MountOptions
    --- The path of a directory there, such as "2" or "2/notes", which is then all that the mount has. This limits what is
    --- seen, not what is allowed: a program that can connect to the address can have the rest. A program under a new root in a web page or its app cannot ([`Directory.bind`]). The whole if nil. An empty one is an error.
    part?: string
    --- Connects before the mount returns, and waits at most this many nanoseconds for the server to answer. If it does not,
    --- or `part` is not there, the mount fails and nothing is mounted. So a program learns of a wrong address there, and not
    --- at its first use of a file. If nil, the mount does not connect, so the server can start later. With it, a coroutine that is no task of [`Poll.run`] cannot mount.
    connect_ns?: integer
    --- Whether the server gives a disk, as [`cosmic.fs.srv`] does. Then programs here can make files, and have links, permission
    --- bits, times and locks. Each file is as it is there at that moment: a write is there once the call returns, but for a file of a service, which has it once the file is closed. With
    --- another server, no file can be made. true if `cache` is.
    disk?: boolean
    --- Whether this program keeps what it reads there in memory, for itself and for the programs that it starts. Use it for a
    --- server that is far away: most calls then wait for no network, and a program that reads many files is asked ahead for.
    --- The mount must be made in a task of [`Poll.run`], and it ends with the program. false if nil.
    ---
    --- - Only files of a disk are kept. A file of a service, such as one of events, is asked for at each use.
    --- - What a program writes goes to the server at once, and every program here sees it.
    --- - What others change is seen once the server tells of it, half a round trip later. A server that does not tell of changes is
    ---   asked at each look and open instead.
    --- - If the connection is lost with no sign of that, files can be old for 10 seconds. Then calls wait for the server, as they do
    ---   without a cache.
    --- - A file that is open here while another program renames it on a disk of [`cosmic.fs.srv`] keeps the bytes that it had.
    --- - At most 256 MiB of files are kept.
    cache?: boolean
  end

  --- What [`Directory.mount_connection`] and [`Directory.mount_websocket`] take.
  record MountConnectionOptions
    --- As [`MountOptions`] has it.
    part?: string
    --- How many nanoseconds the mount waits at most for the server to answer. 30 seconds if nil.
    connect_ns?: integer
  end

  --- What [`Directory.mount_services`] takes.
  record ServicesOptions
    --- The name of a service that `directory` does not have, such as one that serves `directory` itself. Nil for none.
    without?: string
  end

  --- What [`Directory.bind`] takes.
  record BindOptions
    --- Where the names of `source` are among those that are at `target`: "before" them or "after" them. If nil, `source` takes the place of what is there.
    order?: volume_calls.Order
    --- Whether a new name at `target` is made in `source` rather than in a directory after it. Without an `order`, `source` is the only one.
    creates?: boolean
  end

  --- What [`Directory.serve_connections`] takes.
  record ConnectionOptions
    --- The most connections that are served at once, nil for no limit. The next one is closed as it comes.
    connections?: integer
    --- The most that are served at once for one address of a peer, nil for no limit. The next one from there is closed as it
    --- comes. All connections whose peer has no address, as at a Unix socket, count as from one address.
    connections_each?: integer
    --- Called for each connection that a limit closes, and with the error that `at_of` raised. If nil, each is written to
    --- stderr. An error that `on_error` raises ends the run.
    on_error?: function(trouble: string)
  end

  --- What a program opens a file for.
  record How
    --- Whether it reads the file.
    reads: boolean
    --- Whether it writes the file.
    writes: boolean
    --- Whether what it writes goes after what is there, as `>>` has it.
    appends: boolean
    --- Whether the file is emptied first, as `>` has it.
    empties: boolean
  end

  --- A file as one program has it open. Its functions run in tasks: while one waits, the program can use this file and
  --- others. A wait in `read` fails once the program closes the file, gives up the read or ends.
  record Open
    --- Returns at most `count` bytes for a read at `at`, "" at the end.
    read?: function(at: integer, count: integer): (string) | (nil, Failure)
    --- In place of `read`, for a file whose bytes come one after another, such as events or the output of a command. Returns the
    --- next ones, and waits until there are some, or returns "" at the end. What is more than the program reads, about `most` bytes, is
    --- kept for its next read. If the answer to a read does not reach the program, as where that was interrupted, the
    --- program asks again and has the same bytes again. `next` is called once at a time.
    next?: function(most: integer): (string) | (nil, Failure)
    --- Whether a write begins the file again, so that what is kept for the next read goes.
    restarts?: boolean
    --- Takes the bytes of one write.
    write?: function(data: string): (true) | (nil, Failure)
    --- Called once, after the program closed the file or ended, and after each `read` that waited then. `whole` is false
    --- if the program ended or was cut off before it closed the file, if a write was refused, or if the directory closes
    --- first: then what the program wrote can be a part. What this fails with fails the close of a program that wrote.
    close?: function(whole: boolean): (true) | (nil, Failure)
  end
end

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- A failure as [`cosmic.sys`] has one: the words count where the errno is 0.
local function broken(why: Failure): string, integer
  if why.kind == "cancelled" then return refused(sys.EINTR) end
  return why.message, why.errno
end

--- Calls `does`, a function of the program that serves. What it raises is a failure for the one who asked, and ends no
--- server.
local function guarded<T is Some>(does: function(): (T) | (nil, Failure)): (T) | (nil, string, integer)
  local got: T? = nil
  local why, errno = "", 0
  local ran, raised = pcall(function()
    local value, failure = does()
    if value ~= nil then
      got = value
    else
      why, errno = broken(failure)
    end
  end)
  if not ran then return nil, tostring(raised), 0 end
  local value = got
  if value == nil then return nil, why, errno end
  return value
end

--- Calls `does` as [`guarded`] does, to its end even if the calling task is cancelled.
local function to_its_end(does: function(): (true) | (nil, Failure)): (true) | (nil, string, integer)
  local done, why, errno: true?, string?, integer? = nil, nil, nil
  ninep_client.wholly(function() done, why, errno = guarded(does) end)
  if done == nil then return nil, why!, errno! end
  return true
end

--- Returns whether `file`, one without `open`, takes only what goes after what is there.
local function grows(file: Directory.File): boolean
  return file.append ~= nil and file.write == nil
end

--- What `file` is, as a program sees it.
local function look_of(file: Directory.File): (FileTree.Look) | (nil, string, integer)
  return guarded(function(): FileTree.Look
    local changed = file.modified
    local modified = if changed ~= nil then changed() else nil end
    if file.names ~= nil then
      return { kind = "dir", mode = 0x16d, size = 0, steady = false, modified = modified }
    end
    if file.open ~= nil then
      local size = file.size
      return { kind = "file", mode = file.mode or 0x1a4, size = if size ~= nil then size() else 0 end, steady = false, modified = modified }
    end
    local reads = if file.read ~= nil then 0x124 else 0 end
    local writes = if file.write ~= nil or file.append ~= nil then 0x80 else 0 end
    return { kind = "file", mode = reads | writes, size = 0, steady = true, grows = grows(file), modified = modified }
  end)
end

--- A file that the program has open by a [`Directory.Open`].
local class OpenByProgram is FileTree.Open
  is_dir: boolean
  file: Directory.File
  its: Directory.Open
  --- The tasks that read it. A read can wait for as long as it likes, and the close must end it.
  mut reads: mut {Poll.Task: boolean}
  mut closed: boolean
  --- Whether a write was refused, so that not all is there.
  mut lacks: boolean
  --- What `next` gave and no read had yet, what the last read had, and at which offset.
  mut left: string
  mut gave: string
  mut gave_at: integer
  --- Held by the read that is next, until its call of `next` has ended too: so what a read that was given up would have had is
  --- in `left` before the one after it looks there.
  turn: Poll.Lock

  --- Has the last bytes given again if a read at `at` comes, where they were given: the offset of who did not get them stayed
  --- there. A read that came before they were given is another one, which waits for what is next.
  function asked(self, at: integer)
    if at == self.gave_at then self.left = self.gave .. self.left end
    self.gave, self.gave_at = "", -1
  end

  --- Returns what `does` returns, which can wait for as long as it likes: a cancel of the calling task or the close of the file ends
  --- the wait, and then `does` by a cancel. `after` is called once `does` has ended.
  function apart(self, does: function(): (string) | (nil, Failure), after?: function(string?)): (string) | (nil, string, integer)
    local got, why, errno: string?, string?, integer? = nil, nil, nil
    local function runs()
      local _ <close> = Defer.new(function()
        if after ~= nil then after(got) end
      end)
      got, why, errno = guarded(does)
    end
    if ninep_client.parks() then
      local task = Poll.spawn(runs)
      self.reads[task] = true
      local _ <close> = Defer.new(function()
        self.reads[task] = nil
        task:cancel()
      end)
      local _, _ = task:join()
    else
      runs()
    end
    local data = got
    if data ~= nil then return data end
    if self.closed then return nil, refused(sys.EBADF) end
    if why == nil then return nil, refused(sys.EINTR) end
    return nil, why!, errno!
  end

  --- Returns the next bytes for a read at `at`.
  function following(self, at: integer, count: integer, more: function(most: integer): (string) | (nil, Failure)): (string) | (nil, string, integer)
    -- A caller that is no task cannot wait for its turn.
    local held = ninep_client.parks()
    if held and self.turn:acquire() == nil then return nil, refused(sys.EINTR) end
    local reads, calls = true, false
    local function let_go()
      if held and not reads and not calls then self.turn:release() end
    end
    local _ <close> = Defer.new(function()
      reads = false
      let_go()
    end)
    if self.closed then return nil, refused(sys.EBADF) end
    if self.left == "" then
      calls = true
      local got, why, errno = self:apart(function(): (string) | (nil, Failure)
        return more(count)
      end, function(came: string?)
        self.left = came or ""
        calls = false
        let_go()
      end)
      if got == nil then return nil, why, errno end
      -- Who was given up as the bytes came does not take them.
      local cancelled = Waits.cancelled
      if cancelled ~= nil and cancelled() then return nil, refused(sys.EINTR) end
    end
    self.gave, self.gave_at = self.left:sub(1, count), at
    self.left = self.left:sub(count + 1)
    return self.gave
  end

  function look(self): (FileTree.Look) | (nil, string, integer)
    return look_of(self.file)
  end

  function read(self, at: integer, count: integer): (string) | (nil, string, integer)
    local read, more = self.its.read, self.its.next
    if read == nil and more == nil then return nil, refused(sys.EACCES) end
    if self.closed then return nil, refused(sys.EBADF) end
    if more ~= nil then return self:following(at, count, more) end
    local data, why, errno = self:apart(function(): (string) | (nil, Failure)
      return read!(at, count)
    end)
    if data == nil then return nil, why, errno end
    if #data > count then
      return nil, ("the program that serves the file gave %d bytes to a read of %d"):format(#data, count), 0
    end
    return data
  end

  function write(self, _: integer, data: string): (true) | (false, string, integer)
    local write = self.its.write
    if write == nil then return false, refused(sys.EACCES) end
    if self.its.restarts == true then self.left, self.gave, self.gave_at = "", "", -1 end
    local done, why, errno = guarded(function(): (true) | (nil, Failure) return write(data) end)
    if done == nil then
      self.lacks = true
      return false, why, errno
    end
    return true
  end

  function resize(self, _: integer): (true) | (false, string, integer)
    return false, refused(sys.EINVAL)
  end

  function sync(self): (true) | (false, string, integer)
    return true
  end

  function close(self, keeps: boolean): (true) | (false, string, integer)
    self.closed = true
    local reads = self.reads
    self.reads = {}
    for task in pairs(reads) do
      task:cancel()
    end
    if ninep_client.parks() then
      -- What the reads use goes after them.
      Poll.shielded(function()
        for task in pairs(reads) do
          -- A read that closes its own file cannot be waited for, which raises.
          local _, _ = pcall(function() local _, _ = task:join() end)
        end
      end)
    end
    local close = self.its.close
    if close == nil then return true end
    local done, why, errno = to_its_end(function(): (true) | (nil, Failure)
      return close(keeps and not self.lacks)
    end)
    if done == nil then return false, why, errno end
    return true
  end
end

--- A file of one moment: its text was read as it was opened, and what is written goes to the program as it is closed. A
--- file that takes each append has it at once.
local class OpenWhole is FileTree.Open
  is_dir: boolean
  file: Directory.File
  mode: integer
  reads: boolean
  appends: boolean
  --- Whether each write goes to `append` at once.
  live: boolean
  bytes: FileTree.Bytes
  --- Whether the program is still to have what was written.
  mut unsent: boolean
  --- Why a write was refused, so that not all is there. The program does not get a part.
  mut lost?: {why: string, errno: integer}

  function look(self): (FileTree.Look) | (nil, string, integer)
    return { kind = "file", mode = self.mode, size = self.bytes.size, steady = true, grows = grows(self.file) }
  end

  function read(self, at: integer, count: integer): (string) | (nil, string, integer)
    return self.bytes:read(at, count)
  end

  function write(self, at: integer, data: string): (true) | (false, string, integer)
    local append = self.file.append
    if self.live and append ~= nil then
      if self.reads and not self.bytes:takes(self.bytes.size, #data) then
        return false, refused(EFBIG)
      end
      local done, why, errno = to_its_end(function(): (true) | (nil, Failure)
        return append(data)
      end)
      if done == nil then return false, why, errno end
      -- What nobody reads here is only counted.
      if self.reads then return self.bytes:write(self.bytes.size, data) end
      self.bytes.size = self.bytes.size + #data
      return true
    end
    local done, why, errno = self.bytes:write(if self.appends then self.bytes.size else at end, data)
    if not done then
      self.lost = { why = why, errno = errno }
      return false, why, errno
    end
    self.unsent = true
    return true
  end

  function resize(self, size: integer): (true) | (false, string, integer)
    if self.live then return false, refused(sys.EINVAL) end
    local done, why, errno = self.bytes:resize(size)
    if not done then return false, why, errno end
    self.unsent = true
    return true
  end

  function sync(self): (true) | (false, string, integer)
    local lost = self.lost
    if lost ~= nil then return false, lost.why, lost.errno end
    if not self.unsent then return true end
    self.unsent = false
    local takes = self.file.write or self.file.append
    if takes == nil then return false, refused(sys.EACCES) end
    local text = self.bytes:whole()
    local done, why, errno = to_its_end(function(): (true) | (nil, Failure) return takes(text) end)
    if done == nil then return false, why, errno end
    return true
  end

  function close(self, keeps: boolean): (true) | (false, string, integer)
    if not keeps then return true end
    return self:sync()
  end
end

--- The files that a function says.
local class Functions is FileTree.Tree
  at: Directory.At
  user: string

  function found(self, path: string): (Directory.File) | (nil, string, integer)
    local file: Directory.File? = nil
    local ran, raised = pcall(function() file = self.at(path:sub(2), self.user) end)
    if not ran then return nil, tostring(raised), 0 end
    local there = file
    if there == nil then return nil, refused(sys.ENOENT) end
    return there
  end

  function look(self, path: string): (FileTree.Look) | (nil, string, integer, boolean?)
    local file, why, errno = self:found(path)
    if file == nil then return nil, why, errno, nil end
    local look, look_why, look_errno = look_of(file)
    if look == nil then return nil, look_why, look_errno, nil end
    return look
  end

  function list(self, path: string): ({string: FileTree.Kind}) | (nil, string, integer)
    local file, why, errno = self:found(path)
    if file == nil then return nil, why, errno end
    local names = file.names
    if names == nil then return nil, refused(sys.ENOTDIR) end
    local listed, list_why, list_errno = guarded(names)
    if listed == nil then return nil, list_why, list_errno end
    local kinds: mut {string: FileTree.Kind} = {}
    for _, name in ipairs(listed) do
      if FileTree.is_name(name) then
        local found, _, _ = self:look((if path == "/" then "" else path end) .. "/" .. name)
        if found ~= nil then kinds[name] = found.kind end
      end
    end
    return kinds
  end

  --- Has the directory of `path` change what has its name there. `lacks` is the errno where it takes no such change.
  function change(self, path: string, lacks: integer, does: function(directory: Directory.File, name: string): (function(): (true) | (nil, Failure))?): (true) |
      (false, string, integer)
    local parent, name = FileTree.parent_of(path), FileTree.name_of(path)
    local directory, why, errno = self:found(parent)
    if directory == nil then return false, why, errno end
    if directory.names == nil then return false, refused(sys.ENOTDIR) end
    local change = does(directory, name)
    if change == nil then return false, refused(lacks) end
    local done, change_why, change_errno = to_its_end(change)
    if done == nil then return false, change_why, change_errno end
    return true
  end

  function make(self, path: string): (true) | (false, string, integer)
    local there, _, _ = self:look(path)
    if there ~= nil then return false, refused(sys.EEXIST) end
    return self:change(path, sys.EPERM, function(directory: Directory.File, name: string): (function(): (true) | (nil, Failure))?
      local make = directory.make
      if make == nil then return nil end
      return function(): (true) | (nil, Failure) return make(name) end
    end)
  end

  function remove(self, path: string): (true) | (false, string, integer)
    return self:change(path, sys.EPERM, function(directory: Directory.File, name: string): (function(): (true) | (nil, Failure))?
      local remove = directory.remove
      if remove == nil then return nil end
      return function(): (true) | (nil, Failure) return remove(name) end
    end)
  end

  function rename(self, from: string, to: string): (true) | (false, string, integer)
    return self:change(to, sys.EXDEV, function(directory: Directory.File, name: string): (function(): (true) | (nil, Failure))?
      local move = directory.move
      if move == nil then return nil end
      return function(): (true) | (nil, Failure) return move(from:sub(2), name) end
    end)
  end

  function open(self, path: string, how: FileTree.How): (FileTree.Open) | (nil, string, integer)
    local file, why, errno = self:found(path)
    if file == nil then return nil, why, errno end
    local look, look_why, look_errno = look_of(file)
    if look == nil then return nil, look_why, look_errno end
    if look.kind == "dir" then
      if how.writes then return nil, refused(sys.EISDIR) end
      local directory = FileTree.directory(look)
      return directory
    end
    local open = file.open
    if open ~= nil then
      local asked: Directory.How =
        { reads = how.reads, writes = how.writes, appends = how.appends, empties = how.empties }
      local its, open_why, open_errno = guarded(function(): (Directory.Open) | (nil, Failure)
        return open(asked)
      end)
      if its == nil then return nil, open_why, open_errno end
      local opened: OpenByProgram = { is_dir = false, file = file, its = its, reads = {}, closed = false, lacks = false, left = "", gave = "", gave_at = -1, turn = Poll.lock("a file is read outside a task"), set = nil, where = nil, locks = nil }
      if (how.reads and its.read == nil and its.next == nil) or (how.writes and its.write == nil) then
        local _, _ = opened:close(false)
        return nil, refused(sys.EACCES)
      end
      return opened
    end
    local read = file.read
    if (how.reads and read == nil) or (how.writes and file.write == nil and file.append == nil) then
      return nil, refused(sys.EACCES)
    end
    local live = file.append ~= nil and how.writes and how.appends and not how.empties
    local text = ""
    if read ~= nil and not how.empties and (how.reads or (how.writes and not live)) then
      local got, read_why, read_errno = guarded(read)
      if got ~= nil then
        text = got
      elseif how.reads or read_errno ~= sys.ENOENT then
        return nil, read_why, read_errno
      end
    end
    local whole: OpenWhole = {
      is_dir = false, file = file, mode = look.mode, reads = how.reads, appends = how.appends, live = live,
      bytes = FileTree.bytes(text, file.most), unsent = how.empties and how.writes, lost = nil, set = nil, asked = nil, where = nil, locks = nil,
    }
    return whole
  end
end

--- Returns the user for [`Directory.At`] of a client that gave the name `name`. `conn` is nil for a client that comes another
--- way than by a [`Net.Conn`].
local function user_of(name: string, conn?: Net.Conn): string
  if Wasm.here or name:find("^%d+$") == nil then return name end
  local pid = if conn ~= nil then conn:peer_process() else nil end
  -- A program that passes on what another sends is the one that connected, but the number is not its own.
  return if pid ~= nil and programs.has_number(pid, name) then tostring(pid) else "" end
end

--- Returns what gives the files of `at` to each user of `conn` ([`user_of`]).
local function by_user(at: Directory.At, conn?: Net.Conn): ninep_server.TreeOf
  return function(name: string): FileTree.Tree
    local tree: Functions = { at = at, user = user_of(name, conn), disk = nil }
    return tree
  end
end

--- Serves to every connection of `listener` the files that `trees_of` gives for it.
local function serve_all(trees_of: function(conn: Net.Conn): ninep_server.TreeOf, listener: Net.Listener): ninep_server.Served
  return ninep_server.serve(function(conn: Net.Conn): ninep_server.TreeOf?
    return trees_of(conn)
  end, listener, { on_error = function(_: string)
  end })
end

--- Serves a directory at `directory`, an absolute path, in a task of [`Poll.run`]. What is there already is hidden
--- meanwhile. The directories above it need not be there: programs that this one starts find them. `at` says what is at a
--- path within it. This program sees the files too, by its own functions.
function Directory.serve(directory: string, at: Directory.At): (Directory.Served) | (nil, Failure)
  if not Poll.in_task() then error("directory: Directory.serve outside a task of Poll.run", 2) end
  local socket, why = private_socket.listen()
  if socket == nil then return nil, why end
  local listener = socket.listener
  local tree: Functions = { at = at, user = tostring(sys.getpid()), disk = nil }
  local files = served_files.new(tree, listener.address, sys.getpid())
  local mounted, mount_why, errno = volume_calls.mount(files, directory, true)
  if not mounted then
    socket:close()
    return nil, Failure.of_errno(errno, mount_why, directory)
  end
  return { files = files, server = serve_all(function(conn: Net.Conn): ninep_server.TreeOf
    return by_user(at, conn)
  end, listener), socket = socket, hang_up = nil, cache = nil, closed = false }
end

--- Serves the files of `at`, as [`Directory.serve`] has it, at `address`, in a task of [`Poll.run`]. Any program that can
--- connect there has them, with [`Directory.mount`] or another client of 9P2000.L or plain 9P2000. They are at no path of this program.
---
---     local files <close> = assert(Directory.listen(Net.unix("/tmp/notes.sock"), at, { stale = "replace" }))
function Directory.listen(address: Net.Address, at: Directory.At, options?: Net.ListenOptions): (Directory.Served) | (nil, Failure)
  if not Poll.in_task() then error("directory: Directory.listen outside a task of Poll.run", 2) end
  local listener, why = Net.listen(address, options)
  if listener == nil then return nil, why end
  return { files = nil, server = serve_all(function(conn: Net.Conn): ninep_server.TreeOf
    return by_user(at, conn)
  end, listener), socket = nil, hang_up = nil, cache = nil, closed = false }
end

--- Serves files to each connection of `listener`, as [`Directory.listen`] has it, in tasks of [`Poll.run`]. `at_of` is called
--- once for each connection, in a task of its own, and returns what gives the files for that connection alone. So they can
--- depend on who connects, as [`Net.Conn`]'s `peer` says. If it returns nil or raises, the connection is closed. To close what this
--- returns ends each connection and closes `listener`.
---
--- `listener` is one of [`Net.listen`], or of [`cosmic.tailnet`]:
---
---     local listener = assert(node:listen_service("svc:notes", 564))
---     local files <close> = Directory.serve_connections(listener, function(conn: Net.Conn): Directory.At?
---       local peer = conn:peer()
---       return if peer ~= nil then notes_of(peer.host!) else nil end
---     end, { connections = 128, connections_each = 32 })
function Directory.serve_connections(listener: Net.Acceptor, at_of: function(conn: Net.Conn): Directory.At?, options?: Directory.ConnectionOptions): Directory.Served
  if not Poll.in_task() then
    error("directory: Directory.serve_connections outside a task of Poll.run", 2)
  end
  local on_error = if options ~= nil then options.on_error else nil end
  local server = ninep_server.serve(function(conn: Net.Conn): ninep_server.TreeOf?
    local at = at_of(conn)
    return if at ~= nil then by_user(at, conn) else nil end
  end, listener, {
    connections = if options ~= nil then options.connections else nil end,
    connections_each = if options ~= nil then options.connections_each else nil end,
    on_error = on_error or function(trouble: string)
      local _, _ = Fs.stderr:write("directory: " .. trouble .. "\n")
    end,
  })
  return { files = nil, server = server, socket = nil, hang_up = nil, cache = nil, closed = false }
end

--- Serves the files of `at` to the other end of `conn` until it ends, in a task of [`Poll.run`], for a program that accepts
--- its connections itself. The caller closes `conn`. The other end mounts them with [`Directory.mount_connection`].
function Directory.answer(conn: Net.Conn, at: Directory.At)
  ninep_server.answer(by_user(at, conn), conn)
end

--- Accepts the WebSocket that `request` asks for, and serves the files of `at` there, as [`Directory.serve`] has it. Return
--- the reply from the handler of [`cosmic.http.server`]. The server decides who can connect: what `at` gives, each client
--- has. If a client takes less than 64 KiB in `timeout_ns` of `options` while more wait for it, it is cut off.
---
---     assert(Server.serve({ listeners = { Net.tcp("127.0.0.1", 8080) }, handle = function(request: Server.Request): Server.Reply
---       return Directory.accept(request, at)
---     end }))
---
--- A client is a program with [`Directory.mount`], or any other that sends 9P2000.L or plain 9P2000 in binary messages. A 9P message can
--- begin and end anywhere in those. The connection ends with the server, or if the client closes it.
---
--- A page of another address or port than the server's is refused with 403, unless `origins` of `options` names it, as in
--- `{ origins = { "http://localhost:8100" } }`. The page cannot see the status, only that the connection failed.
function Directory.accept(request: Server.Request, at: Directory.At, options?: WebSocket.AcceptOptions): Server.Reply
  -- Loaded here, because most programs that serve files need no web server.
  local ninep_websocket = require("internal.cosmic.ninep_websocket")
  return ninep_websocket.accept(request, function(bytes: ninep_server.Both)
    ninep_server.answer(by_user(at), bytes)
  end, options)
end

--- Returns the system's path of what this program finds at `path`, with no link in it, in a page or an app. Its host holds the
--- programs under a new root to such a path. What is at its end need not be there.
local function system_path(path: string): string
  local real, _ = sys.realpath(path)
  if real ~= nil then return Mounts.first_name(real) end
  local names: mut {string} = {}
  for name in path:gmatch("[^/]+") do
    if name == ".." then
      names[#names] = nil
    elseif name ~= "." then
      names[#names + 1] = name
    end
  end
  real, _ = sys.realpath("/" .. table.concat(names, "/"))
  if real ~= nil then return Mounts.first_name(real) end
  local last = table.remove(names) or ""
  local above = "/" .. table.concat(names, "/")
  local folder, _ = sys.realpath(above)
  local whole = ((folder or above) .. "/" .. last):gsub("//+", "/")
  return Mounts.first_name(whole)
end

--- Returns `part`, "" for the whole. Raises at the caller of its caller if it is no path.
local function part_of(part: string?): string
  if part == nil then return "" end
  -- A part that is empty by mistake must not be the whole.
  if part:find("[^/]") == nil then
    error("directory: the part of a mount is empty", 3)
  end
  for name in part:gmatch("[^/]+") do
    if not FileTree.is_name(name) then
      error("directory: '" .. name .. "' is no name in a part", 3)
    end
  end
  return part
end

--- Mounts `files`, which other programs serve, at `directory`. `hang_up` ends the connections to those.
local function mounted(files: MountedFiles.Files, directory: string, hang_up?: function()): (Directory.Served) | (nil, Failure)
  local done, why, errno = volume_calls.mount(files, directory, true)
  if not done then return nil, Failure.of_errno(errno, why, directory) end
  return { files = files, server = nil, socket = nil, hang_up = hang_up, cache = nil, closed = false }
end

--- Mounts the disk at `address` at `directory` through a cache. The programs that this one starts ask the cache.
--- With `connect_ns`, the server must answer in that time.
local function mounted_through_cache(directory: string, address: Net.Address | string, part: string, connect_ns: integer?): (Directory.Served) | (nil, Failure)
  if not Poll.in_task() then
    error("directory: Directory.mount with a cache outside a task of Poll.run", 3)
  end
  local far = ninep_client.disk(address, 0, part)
  local function hang_up() ninep_client.hang_up(far) end
  if connect_ns ~= nil then
    local reached, unreached = ninep_client.reach(far, connect_ns, directory)
    if reached == nil then return nil, unreached end
  end
  local socket, why = private_socket.listen()
  if socket == nil then
    hang_up()
    return nil, why
  end
  local cache = cache_tree.new(far)
  local listener = socket.listener
  local files = disk_files.new(cache, served_files.of_disk(listener.address, sys.getpid(), ""), true, "")
  local done, mount_why, errno = volume_calls.mount(files, directory, true)
  if not done then
    socket:close()
    hang_up()
    return nil, Failure.of_errno(errno, mount_why, directory)
  end
  local server = ninep_server.serve(function(_: Net.Conn): ninep_server.TreeOf?
    return function(_: string): FileTree.Tree return cache end
  end, listener, { on_error = function(_: string) end })
  return { files = files, server = server, socket = socket, hang_up = hang_up, cache = cache, closed = false }
end

--- Puts the files that a program serves at `address` ([`Directory.listen`]) at `directory`, an absolute path, for this
--- program and those that it starts. `address` can also be a URL. `tcp://HOST:PORT` is a server at a host with a name, which each
--- connection looks up ([`Net.dial`]). For the files of [`Directory.accept`], it is a `ws://` or `wss://` URL, which
--- [`WebSocket.connect`] opens, or in a web page the browser. Both go through the proxy that the environment names
--- (`https_proxy` or `all_proxy`). The programs that this one starts can read the URL.
---
--- What is there already is hidden meanwhile, and the directories above it need not be there. Each program connects at its
--- first use of a file. While nobody listens at `address`, each call for a file fails; once somebody does again, the
--- files are back, and a program that was connected before sees no error as it lists, looks at or opens a file to read.
--- Its first open to write can still fail: it is not known whether the server that ended had done it. What was open before
--- stays lost.
---
---     local notes <close> = assert(Directory.mount("/tmp/notes", Net.unix("/tmp/notes.sock")))
---     print(assert(Fs.read("/tmp/notes/today")))
---     local far <close> = assert(Directory.mount("/tmp/far", "wss://notes.example.com/files"))
---     local near <close> = assert(Directory.mount("/tmp/near", "tcp://notes.example.com:564"))
---     local checked <close> = assert(Directory.mount("/tmp/checked", "tcp://notes.example.com:564", { connect_ns = Clock.seconds(5) }))
function Directory.mount(directory: string, address: Net.Address | string, options?: Directory.MountOptions): (Directory.Served) | (nil, Failure)
  local part = part_of(if options ~= nil then options.part else nil end)
  local connect_ns = if options ~= nil then options.connect_ns else nil end
  Poll.checked_ns(connect_ns, "directory", "connect_ns", 2)
  local named = address
  if address is string then
    local trouble = ninep_address.trouble(address)
    if trouble ~= nil then error("directory: " .. trouble, 2) end
  else
    local path = address.path
    -- A program that this one starts can have another directory, or have bound another one there.
    if path ~= nil then
      local whole = if path:sub(1, 1) == "/" then path else assert(sys.getcwd()) .. "/" .. path end
      named = { ...address, path = if Wasm.here then system_path(whole) else Mounts.first_name(whole) end }
    end
  end
  if options ~= nil and options.cache == true then
    return mounted_through_cache(directory, named, part, connect_ns)
  end
  local mounting = served_files.mounting(named, part, options ~= nil and options.disk == true)
  local function hang_up() ninep_client.hang_up(mounting.tree) end
  if connect_ns ~= nil then
    local _, in_main = coroutine.running()
    if not in_main and not Poll.in_task() then
      error("directory: connect_ns of Directory.mount in a coroutine that is no task", 2)
    end
    local reached, why = ninep_client.reach(mounting.tree, connect_ns, directory)
    if reached == nil then return nil, why end
  end
  local mount, why = mounted(mounting.files, directory, hang_up)
  if mount == nil then
    hang_up()
    return nil, why
  end
  return mount
end

--- Mounts what is at the other end of a connection at `directory`, as [`Directory.mount_connection`] has it.
local function mounted_over(directory: string, there: ninep_client.Over, connect_ns: integer): (Directory.Served) | (nil, Failure)
  local tree = there.tree
  local done = false
  local opened: private_socket.Private? = nil
  local _ <close> = Defer.new(function()
    if done then return end
    there.hang_up()
    local socket = opened
    if socket ~= nil then socket:close() end
  end)
  local reached, why = ninep_client.reach(tree, connect_ns, directory)
  if reached == nil then return nil, why end
  local socket, unheard = private_socket.listen()
  if socket == nil then return nil, unheard end
  opened = socket
  local listener = socket.listener
  local function tree_of(_: string): FileTree.Tree return tree end
  local files = served_files.new(tree, listener.address, sys.getpid())
  local mounts, mount_why, errno = volume_calls.mount(files, directory, true)
  if not mounts then return nil, Failure.of_errno(errno, mount_why, directory) end
  done = true
  return {
    files = files, server = serve_all(function(_: Net.Conn): ninep_server.TreeOf return tree_of end, listener), socket = socket,
    hang_up = there.hang_up, cache = nil, closed = false,
  }
end

--- Puts the files that the other end of `conn` serves at `directory`, as [`Directory.mount`] has it, in a task of
--- [`Poll.run`]. It is for a program that makes its connection itself, such as to a node of a tailnet, or that got it from
--- another program. The other end calls [`Directory.answer`], or is another server of 9P2000.L. Nothing may have been read from
--- `conn` that belongs to the files.
---
--- The mount has `conn` from then on. It closes `conn` as the mount closes, or if this fails, and sets no limit to how long `conn`
--- waits. It fails if the server does not answer. Once the connection ends, each call for a file
--- fails: close the mount, and mount a new connection.
---
--- No file can be made there, as without `disk` of [`Directory.MountOptions`].
---
--- The programs that this one starts have the files through this program, while it runs. So the server sees one client,
--- and one `user` for all. If `conn` is no socket of the system, as one of a tailnet, only the tasks of this program can use
--- the files, and not a coroutine that a task made.
---
---     local conn = assert(node:dial("notes", 564))
---     local notes <close> = assert(Directory.mount_connection("/tmp/notes", conn))
---     print(assert(Fs.read("/tmp/notes/today")))
function Directory.mount_connection(directory: string, conn: Net.Conn, options?: Directory.MountConnectionOptions): (Directory.Served) | (nil, Failure)
  if not Poll.in_task() then
    error("directory: Directory.mount_connection outside a task of Poll.run", 2)
  end
  local part = part_of(if options ~= nil then options.part else nil end)
  local connect_ns = if options ~= nil then options.connect_ns else nil end
  Poll.checked_ns(connect_ns, "directory", "connect_ns", 2)
  return mounted_over(directory, ninep_client.tree_over(conn, part), connect_ns or CONNECT_NS)
end

--- Puts the files that the other end of `socket` serves at `directory`, as [`Directory.mount_connection`] has it. The other end
--- calls [`Directory.accept`]. `socket` is an end of a WebSocket that the program made itself, as with [`WebSocket.client`] over
--- a connection of its own. [`Directory.mount`] with a URL makes one itself.
---
---     local socket = assert(WebSocket.client(conn, "notes.example.com", "/files"))
---     local notes <close> = assert(Directory.mount_websocket("/tmp/notes", socket))
function Directory.mount_websocket(directory: string, socket: WebSocket.Socket, options?: Directory.MountConnectionOptions): (Directory.Served) | (nil, Failure)
  if not Poll.in_task() then
    error("directory: Directory.mount_websocket outside a task of Poll.run", 2)
  end
  local part = part_of(if options ~= nil then options.part else nil end)
  local connect_ns = if options ~= nil then options.connect_ns else nil end
  Poll.checked_ns(connect_ns, "directory", "connect_ns", 2)
  return mounted_over(directory, ninep_client.tree_over_websocket(socket, part), connect_ns or CONNECT_NS)
end

--- Puts the files of each service whose socket is in `folder` at `directory/NAME`, for this program and those that it
--- starts: `folder/NAME.sock` or `folder/NAME`, as [`Service.socket`] has them. `folder` is read at each call, so a service
--- that starts later is there too, and one whose socket is gone is not. In all else each is as [`Directory.mount`] has it.
--- To list `directory` connects to none.
---
---     local all <close> = assert(Directory.mount_services("/n", "/srv"))
---     print(assert(Fs.read("/n/agent/status")))
function Directory.mount_services(directory: string, folder: string, options?: Directory.ServicesOptions): (Directory.Served) | (nil, Failure)
  local whole = if folder:sub(1, 1) == "/" then folder else assert(sys.getcwd()) .. "/" .. folder end
  return mounted(served_files.services(if Wasm.here then system_path(whole) else Mounts.first_name(whole) end, if options ~= nil then options.without else nil end), directory)
end

--- Has the directory `source` at `target` too, for this program and those that it starts, as Inferno's `bind` does: its files, and
--- what is mounted in it. Both are absolute paths. `source` can be a directory of the system, of a [`cosmic.volume`] or of a
--- program that serves it. The directories above `target` need not be there. What was at `target` is hidden, and what was mounted
--- there, or in it, is taken away.
---
--- With [`Directory.BindOptions.order`], what was at `target` stays, and `target` is a union: it has the names of both directories. So
--- a program finds its user's own apps beside those that came with it, and one of its user's hides the one of the same name:
---
---     assert(Directory.bind("/home/apps", "/use/apps", { order = "before", creates = true }))
---
--- - A name is that of the first directory that has it, with all that is in it. Two directories of one name do not become one.
--- - A directory that gets a name later has it in the union at once. So a path in the union can lead elsewhere from then on, also
---   one from the current directory. What was mounted in the directories at the bind comes before such a name.
--- - A new name is made in the first directory that takes them: `source` if `creates` is true, and what was at `target` always. What is
---   there is written and removed where it is. A name that was removed can then be that of a later directory.
--- - A name that is renamed in the union stays in its directory, and hides the new name of a later one. If an earlier one has
---   the new name, it is replaced there.
--- - A directory that cannot be asked, as its service is not there, has no names.
--- - [`Fs.dir`] refuses a union, as it holds one directory.
---
--- If `target` is `/`, `source` is the new root: a path then finds only what is in `source`. So a program keeps some names and lets
--- go of the others, for itself and for those that it starts:
---
---     assert(Directory.bind("/mnt/acme", "/tmp/ns/mnt/acme"))
---     assert(Directory.bind("/home", "/tmp/ns/home"))
---     assert(Directory.bind("/tmp/ns", "/"))
---
--- The current directory is then the one that has its name, or `/` if there is none. A link leads to what the new names have.
--- A program can still start itself, and what is open stays open.
---
--- In a web page and its app, a new root is a boundary. What this program starts, or becomes by [`Proc.exec`], and all that they start, can
--- reach only what was mounted then:
---
--- - It opens the directories of the system that are bound, and no other file. What is mounted over a directory in one of them hides that one. In a
---   union, each directory is open whole.
--- - It connects to the servers that are mounted. One of which only a directory is bound, or a part is mounted, gives it only that. A server that is
---   not cosmic's refuses such a connection. What is mounted over a directory of a server's files does not keep it away. The socket of a server must not be in a
---   directory that the program can write: the host refuses it, as the program could put another there. It must not be in a volume.
--- - It has no network of its own. It can listen, and only it and programs under no new root can connect there. What it starts finds its files where it
---   mounts them ([`Directory.serve`]).
--- - Of a [`cosmic.volume`] it can open the database, so it can reach all of the volume, also where a directory of it is bound. So it is for
---   a volume in which the database of another lies. The disk of `cosmic machine FILE` is no such volume, as the machine serves it: a
---   program reaches only the directories of it that are bound.
---   It cannot start a program that is stored there.
--- - In an app, it cannot use a mount at a `ws://` or `wss://` URL.
---
--- This program itself is not held: it can give what it starts other names.
---
--- On a computer, a new root says what a program finds by its paths, and not what it may do. The program can still connect to the socket of a
--- service, whose name is the system's, and a program that is not cosmic's finds all that the system has.
---
--- A program that a policy holds ([`Child.Options`]) finds all that the system has, as far as the policy gives it. `source` must have the
--- directories of the system that such a program needs, such as `/usr` and `/lib`, by their own names, and the one it starts in.
---
--- `target` can be neither removed nor renamed: [`Directory.unmount`] takes it.
---
--- What differs from Inferno: what is mounted in `source` later is not in `target`, a file cannot be bound, and
--- [`Directory.unmount`] takes all that is at a path, and does not bring back what a bind took away.
function Directory.bind(source: string, target: string, options?: Directory.BindOptions): (true) | (nil, Failure)
  local order = if options ~= nil then options.order else nil end
  local done, why, errno = volume_calls.bind(source, target, nil, order, options ~= nil and options.creates == true)
  if not done then return nil, Failure.of_errno(errno, why, "bind " .. source .. " " .. target) end
  return true
end

--- Takes away what is mounted at `path`, and in it, for this program and those that it starts: by [`Directory.bind`],
--- [`Directory.mount`] or another function that mounts, here or in the program that started this one. What it hid is there
--- again. Fails if nothing is mounted at `path`. The root cannot be taken away. Under a new root, what this program starts from then on cannot reach it where
--- the root is a boundary ([`Directory.bind`]). Programs that run keep what they have.
---
---     assert(Directory.unmount("/n/laptop"))
function Directory.unmount(path: string): (true) | (nil, Failure)
  local done, why, errno = volume_calls.unmount_at(path)
  if not done then return nil, Failure.of_errno(errno, why, path) end
  return true
end

return Directory
