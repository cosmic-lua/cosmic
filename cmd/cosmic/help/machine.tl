--- `cosmic machine`: runs programs for a client that asks by messages ([`cosmic.machine`]). It reads requests from
--- standard input and writes what happens to standard output, one JSON object per line, until its input ends. A user
--- interface starts it, in a web page or on this machine.
---
--- If you pass a file, it is the machine's disk: a volume ([`cosmic.volume`]), created if it does not exist. Programs
--- have it at `/machine`, their home and the directory they start in. Without a file, they have the files of the
--- directory where the machine was started.
---
--- A client can give the machine a person's key for a host. Programs then send `key:HOST` in an authorization header,
--- and the machine puts the key there as the request leaves. The key is in no file and no variable.
---
--- With `--encrypted`, only the key opens the disk, and a new disk is created with that key. The key is 32 random
--- bytes that the client writes to standard input before the first request. An existing disk that is not encrypted is
--- refused.
---
--- `--disk <path>` gives the programs one more disk at `/n/NAME`, as in Plan 9, and may be repeated. Each disk is a
--- socket that speaks 9P2000.L (doc/guides/disk.md):
---
--- - a socket `NAME.sock` is a disk that another program serves;
--- - a volume `NAME.db`, created if it does not exist, is served by a `cosmic disk` of its own, which ends with the
---   machine;
--- - a folder gives a disk for each `NAME.db` and `NAME.sock` in it. The machine looks at the folder each second, so a
---   disk that comes later is mounted, and one that goes is taken. In a folder, a `NAME.sock` is a disk by its name, so
---   an empty file there names a socket that the host of the machine connects (as the Mac app does for `/srv`).
---
--- `--socket <path>` gives the programs a Unix socket of this computer, and may be repeated. Any program can listen there,
--- such as a proxy to an API or another machine. A program finds the paths with [`Machine.sockets`], by the name of the
--- file without `.sock`, or in the variable `COSMIC_SOCKETS`, separated by colons. The path of a folder gives all files in it
--- whose names end with `.sock`, also those that come there later.
---
--- `--listen <path>` creates a Unix socket and serves a machine to each client that connects, in place of standard input
--- and output, until a signal arrives. A client can start any program with the rights of this user. To limit a client, run
--- this command in `cosmic sandbox` or in a container. The socket file has mode 0600.
---
--- `--page <port>` gives the page of use.cosmic.as at `http://localhost:PORT`, until a signal arrives. The page can then
--- connect to each `--socket`. It prints the address where you sign in with a passkey. To let the page start programs
--- here, give it a machine as the socket `computer`: `cosmic machine --listen computer.sock`, and then
--- `--socket computer.sock`. `cosmic docs page` describes it.
---
--- `--to <path>` offers the same sockets to a program that listens at a Unix socket, such as the app of use.cosmic.as on
--- a Mac, until a signal arrives, and may be repeated. It connects again each time the program goes.
---
--- With `--page` or `--to`, the page and each `--to` also get each socket `NAME.sock` in the private folder
--- `~/.local/state/cosmic-host/sockets`, also one that comes later. A program of this user gives a socket there only by
--- listening at it. `cosmic docs page` describes the lines of `--to`.
---
---     cosmic machine --listen computer.sock
---     cosmic machine home.db --socket computer.sock
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "run programs for a client, by messages",
  usage = "[--encrypted] [--disk <path>]... [--listen <path>] [--page <port> [--site <url>]] [--socket <path>]... [--to <path>]... [<file>]",
  examples = {
    { line = "", about = "serve one client over standard input and output" },
    { line = "home.db", about = "the same, with the files of the machine in home.db" },
    { line = "--listen computer.sock", about = "serve each client that connects to a socket" },
    { line = "--page 8100", about = "give the page of use.cosmic.as a machine of this computer" },
    { line = "home.db --disk notes.db", about = "the same, with notes.db at /n/notes" },
    { line = "home.db --socket computer.sock", about = "let the programs connect to that socket" },
    { line = "--to app.sock --socket proxy.sock", about = "give the sockets to a program that listens at app.sock" },
  },
  spec = {
    ["--disk"] = { value = "path", about = "one more disk at /n/NAME: NAME.db, NAME.sock, or a folder of them (repeatable)" },
    ["--encrypted"] = { about = "the file is encrypted: its key is the first 32 bytes of standard input" },
    ["--listen"] = { value = "path", about = "serve each client of a new Unix socket, not standard input" },
    ["--page"] = { value = "port", integer = { min = 1, max = 65535 }, about = "give the page of use.cosmic.as at this port, with the sockets" },
    ["--site"] = { value = "url", default = "https://use.cosmic.as", about = "where the files of the page are, for --page" },
    ["--socket"] = { value = "path", about = "a Unix socket for the programs, or a folder of them (repeatable)" },
    ["--to"] = { value = "path", about = "give the sockets to the program that listens at this Unix socket (repeatable)" },
  },
}

return command
