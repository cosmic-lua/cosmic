# serve files from a program

<!-- policy: loopback = { "127.0.0.1" } -->

A cosmic program can show what it holds as files. Other cosmic programs,
`cosmic sh` and agents then use it with `cat`, `echo` and [`cosmic.fs`],
and need no library or protocol of yours. Such a program is a file
service. This guide makes one that keeps notes.

Only cosmic programs find the files at a path. Your system's own shell
and its `/bin/cat` do not, and neither does a program that a sandbox
policy holds.

A service in the standard library is a module named `cosmic.X.srv`, and
[`cosmic.service`] lists them. `cosmic serve` starts those that a
terminal can use, such as `cosmic serve claude`.

## the files

Choose the files first. These names are the same in most services:

- `README`: what the service is for, what each file is, and two or three
  examples. Agents and people read it first.
- `ctl`: a read gives the settings, and each line written is a command.
- `event`: a read waits until something changes. No other file waits.
  Leave `event` out of `cat *` and `grep -r`: with it they do not end.

Give a list one line for each thing, with the number or the id first. If
a line has several fields, make it a JSON object.

## the program

[`cosmic.service`] has the parts that these files are made of. Each part
is a [`Service.At`], the function that says what is at a path.
[`Service.folder`] puts parts together.

```teal
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")

local README <const> = [[
Keeps short notes.

    list     each note on a line: its number and its text
    ctl      takes the lines "add TEXT" and "remove NUMBER"
    changes  each line that ctl took since the service started
    event    a read waits until changes has grown

    echo add buy bread > ctl
    cat list
]]

local STEPS <const>: {Sqlite.Migration} = { "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)" }

--- Returns the files of the notes in the database at `path`, in a task of Poll.run.
local function open_notes(path: string): (Service.At) | (nil, Failure)
  local db, why = Sqlite.open(path, { writable = true, create = true, mode = 0x180 })
  if db == nil then return nil, why end
  local version, old = db:migrate(STEPS)
  if version == nil then return nil, old end
  local changes = Service.log()

  local function list(): (string) | (nil, Failure)
    local lines, unread = db:map("SELECT id, body FROM notes ORDER BY id", nil, function(row: Sqlite.Row): string
      return ("%d %s\n"):format(row:integer(1), row:text(2))
    end)
    if lines == nil then return nil, unread end
    return table.concat(lines)
  end

  local function run(sql: string, name: string, value: string): (true) | (nil, Failure)
    local done, undone = db:run(sql, { value })
    if done == nil then return nil, undone end
    if db:changes() == 0 then return nil, Failure.new("there is no note " .. value) end
    changes:append(name .. " " .. value .. "\n")
    return true
  end
  local function add(text: string, name: string): (true) | (nil, Failure)
    if text == "" then return nil, Failure.new("use: add TEXT") end
    return run("INSERT INTO notes (body) VALUES (?1)", name, text)
  end
  local function remove(number: string, name: string): (true) | (nil, Failure)
    if number:find("^%d+$") == nil then return nil, Failure.new("use: remove NUMBER") end
    return run("DELETE FROM notes WHERE id = CAST(?1 AS INTEGER)", name, number)
  end

  return Service.folder({
    README = Service.readme(README),
    list = Service.file({ read = list }),
    ctl = Service.control(function(): string return "" end, { add = add, remove = remove }),
    changes = Service.file(changes:file()),
    event = Service.file(changes:event("changes")),
  })
end
```

The state is in SQLite and not in files on the disk, so it is whole
after a crash. A command that fails returns a [`Failure`], and its words
reach the program that wrote to `ctl`. Name the right form there.
[`Service.control`] itself refuses a name that it does not have:
`echo ad milk > ctl` says which ones there are.

## test it

[`Directory.serve`] puts the files at a path, for the program itself and
for those that it starts. A test needs no second program:

```teal continue
Poll.run(function()
  local own = assert(Fs.mkdtemp("notes-"))
  local dir = own .. "/n/notes"
  local served <close> = assert(Directory.serve(dir, assert(open_notes(own .. "/notes.db"))))
  local event <close> = assert(Fs.open_read(dir .. "/event"))
  assert(Fs.append(dir .. "/ctl", "add buy bread\nadd call Ann\n"))
  assert(Fs.append(dir .. "/ctl", "remove 1\n"))
  print(String.trim(assert(Fs.read(dir .. "/list"))))
  local line, _ = event:read(100)
  print(if line is string then String.trim(line) else "no event" end)
  local wrong, why = Fs.append(dir .. "/ctl", "ad milk\n")
  print(wrong, tostring(why):match("no such .*"))
  served:close()
  assert(Fs.remove_tree(own))
end)
```

```output
2 call Ann
{"file":"changes","size":36}
nil	no such command. Use add or remove
```

## run it

[`Service.run`] serves the files at a Unix socket with the name of the
service, until a signal ends the program. Put the first block and these
lines in `notes.tl`, and run `cosmic notes.tl`:

```text
assert(Service.run("notes", function(): (Service.At) | (nil, Failure)
  return open_notes(assert(Fs.state_dir("cosmic")) .. "/notes.db")
end))
```

The socket is `~/.local/state/cosmic/srv/notes.sock`. Programs have the
files there in these ways:

- In `cosmic sh`, `mount ~/.local/state/cosmic/srv/notes.sock /n/notes`
  has them. [The shell's guide](shell.md#names-for-every-shell) says how
  to keep a mount.
- A Teal program calls [`Directory.mount`]. With `connect_ns`, a dead
  address fails at the mount. A program that has a connection already,
  such as one through a proxy, calls [`Directory.mount_connection`].
- If `notes.tl` runs in a `cosmic machine`, the socket is
  `/srv/notes`, for the programs of that machine. They mount it:
  `mount /srv/notes /n/notes`. Other programs of this computer
  have it only if the machine has a name, as `cosmic machine --name lab`
  starts: at `~/.local/state/cosmic/machines/lab/srv/notes`.
- `cosmic machine --page 8100 --service notes` gives them to
  [the page](page.md), at `/n/notes`.

```text
echo add buy bread > /n/notes/ctl
cat /n/notes/list
while read -r line; do cat /n/notes/list; done < /n/notes/event
```

## who can use it

Everyone who can connect to the socket can do all that the files allow.
The folder `srv` is open to you alone, so these are your own programs.

To serve other computers, choose what checks the caller:

- ssh can forward the socket, as in [the guide for Claude
  Code](claude.md).
- [`Directory.accept`] serves the files over a WebSocket. Your web server
  decides who connects.
- [`Directory.serve_connections`] serves each connection of a listener,
  such as one of [`cosmic.tailnet`]. Its function sees who connects, and
  returns the files for that caller.

[9front](https://9front.org) and other systems with plain 9P2000 can use the
files too. ssh signs in, so `-n` leaves out the sign-in of 9P, which
cosmic does not have:

```text
srv -n -e 'ssh ann@mack nc -U .local/state/cosmic/srv/notes.sock' notes /n/notes
```

Outside a tailnet, a server at a plain `tcp://` address checks nobody,
and others on the path can read and change the data.

## serve the files you have

[`cosmic.fs.srv`] serves all files that a program has by a path, with what
is mounted there. Another program mounts them as a disk, with links, times
and locks:

```teal
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local FsSrv = require("cosmic.fs.srv")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")

Poll.run(function()
  local own = assert(Fs.mkdtemp("names-"))
  local socket = Net.unix(own .. "/names.sock")
  local served <close> = assert(FsSrv.listen(socket))
  -- Another program does this, also on another computer that ssh
  -- forwards the socket to.
  local far <close> = assert(Directory.mount("/n/laptop", served.address, { disk = true }))
  assert(Fs.write("/n/laptop" .. own .. "/plan", "buy bread\n"))
  print(assert(Fs.read(own .. "/plan")))
  far:close()
  served:close()
  assert(Fs.remove_tree(own))
end)
```

```output
buy bread

```

`cosmic machine --serve laptop home.db sh` is a shell in a machine, and
serves all files of the machine in this way, as the service `laptop`
until the shell ends: its disk at `/machine`, and its services as folders in `/dev/machine` and `/srv`, such as
`/dev/machine/cmd`. Who can
connect can run programs as you.

The service `/dev/machine/disk` of a machine gives its disk alone. A
program of the machine offers it on a tailnet, where the machine is a
node of its own, here `mack`:

```text
mount /dev/machine/tailnet /net/tailnet
echo 'up name=mack' > /net/tailnet/ctl
cat /net/tailnet/login
echo 'serve /dev/machine/disk 5640' > /net/tailnet/ctl
```

`login` has the address where you approve the machine, if it has no
auth key. Another machine in the tailnet has the disk by
`mount tcp://mack:5640 /n/mack`. On another computer that is itself
in the tailnet, by Tailscale's own program,
`cosmic machine tcp://mack:5640 sh` runs a shell with that disk. See `cosmic help machine`.

9front has all files by ssh as above, and `-c` lets it make files:

```text
srv -nc -e 'ssh ann@mack nc -U .local/state/cosmic/srv/laptop.sock' laptop /n/laptop
```

Who connects can do all that the program can do with files, so choose the
socket with care.

## when files come and go

Programs make and delete such files, called entries, in one way in every
service. [`cosmic.service.entries`] has the rules:

- An open of `clone` makes an entry, and a text written to `new` makes
  one from that text. A read of both gives its id.
- `rm -r ID` deletes it.
- `event` beside the entries has a line of JSON for each change, with
  the `id` and the `op`, such as `new` or `del`.

These parts make such a service:

- [`cosmic.service.collection`] keeps entries, such as jobs or
  conversations, in a database, and does all of this.
- [`Service.changes`] has the file `event` for entries that you keep
  yourself.
- [`Entries.check`] tests a service by these rules.
- [`Service.exchange`] is a file that takes a question and gives its
  answer.
- For a file that no part makes, write a [`Directory.File`] with an
  `open` of its own.

[`cosmic.fs.srv`]: ../../cosmic/fs/srv.tl
[`cosmic.fs`]: ../../cosmic/fs.tl
[`cosmic.service.collection`]: ../../cosmic/service/collection.tl
[`cosmic.service.entries`]: ../../cosmic/service/entries.tl
[`cosmic.service`]: ../../cosmic/service.tl
[`cosmic.tailnet`]: ../../cosmic/tailnet/init.tl
[`Directory.accept`]: ../../cosmic/directory.tl
[`Directory.File`]: ../../cosmic/directory.tl
[`Directory.mount_connection`]: ../../cosmic/directory.tl
[`Directory.mount`]: ../../cosmic/directory.tl
[`Directory.serve_connections`]: ../../cosmic/directory.tl
[`Directory.serve`]: ../../cosmic/directory.tl
[`Entries.check`]: ../../cosmic/service/entries.tl
[`Failure`]: ../../cosmic/failure.tl
[`Service.At`]: ../../cosmic/service.tl
[`Service.changes`]: ../../cosmic/service.tl
[`Service.control`]: ../../cosmic/service.tl
[`Service.exchange`]: ../../cosmic/service.tl
[`Service.folder`]: ../../cosmic/service.tl
[`Service.run`]: ../../cosmic/service.tl
