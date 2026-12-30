--- `cosmic disk <file.db> [socket]`: serves a volume ([`cosmic.volume`]) as a disk, until standard input ends or a
--- signal arrives. A disk is a socket that speaks the protocol disk/1 (doc/guides/disk.md). A program of another
--- process mounts it, and has its files as those of the volume: it reads and writes them at any offset, makes, renames
--- and removes them, locks them, watches them, and keeps SQLite databases in them. The volume is created if it does not
--- exist.
---
--- With a socket, `cosmic disk` listens at that path, which it replaces if a socket of a server that ended is there.
--- Without one, it listens at a socket of its own, or at a TCP port of the loopback where no Unix socket can be made, as
--- in a web page. Either way, it prints where it listens, one line, as a path or as `127.0.0.1:PORT`, and then serves.
--- The socket file has mode 0600, and `cosmic disk` removes it when it ends.
---
--- `cosmic machine --disk <file.db>` runs `cosmic disk` for each such file, and mounts the disk at `/n/NAME`.
---
---     cosmic disk notes.db notes.sock
---     cosmic machine --disk notes.sock
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "serve a volume as a disk at a socket",
  usage = "<file.db> [socket]",
  examples = {
    { line = "notes.db notes.sock", about = "serve the volume notes.db at the socket notes.sock" },
    { line = "notes.db", about = "serve it at a socket of its own, and print where" },
  },
  spec = {},
}

return command
