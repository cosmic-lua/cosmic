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
--- On a computer, the programs can also use your own keys in the same way, and add one for a host that has none
--- ([`cosmic.factotum.srv`]). They are in `~/.config/cosmic/keys.db`, which you alone can read. The https requests of all
--- programs go through the proxy that puts the keys in. If this computer has a proxy for plain HTTP too, a host in `no_proxy`
--- gets no key.
---
--- `echo github.com > /mnt/factotum/signin; cat /mnt/factotum/signin` signs you in to GitHub: it shows a code to enter at
--- GitHub's page, and ends when you are signed in. Programs then send `key:api.github.com` in place of the token. A machine
--- that starts after that has it in `GITHUB_TOKEN`, if you set no other credential of GitHub.
---
--- With `--encrypted`, only the key opens the disk, and a new disk is created with that key. The key is 32 random
--- bytes that the client writes to standard input before the first request. An existing disk that is not encrypted is
--- refused.
---
--- `--socket <path>` gives the programs a Unix socket of this computer, and may be repeated. Any program can listen there,
--- such as a proxy to an API or another machine. A program finds the paths with [`Machine.sockets`], by the name of the
--- file without `.sock`, or in the variable `COSMIC_SOCKETS`, separated by colons. The path of a folder gives all files in it
--- whose names end with `.sock`, also those that come there later.
---
--- The programs have these files, unless this computer has something at the path itself:
---
--- - `/prog/PID`: each program that runs ([`cosmic.proc.srv`]): `cat /prog/1/status`.
--- - `/cmd`: starts commands ([`cosmic.child.srv`]).
--- - `/net/unix`: connects to the Unix sockets of this computer ([`cosmic.net.unix.srv`]), but not in a page.
--- - `/n/NAME`: the files of the service `NAME` ([`Service.run`]), also of one that starts later.
--- - `/mnt/factotum`: your keys, without the secrets, but not in a page: `cat /mnt/factotum/README` tells how to use them.
---   Other programs of this computer have them as the service `factotum`, while the first machine that was started runs.
--- - `/net/tailnet`: the tailnet of this computer ([`cosmic.tailscale.srv`]): `cat /net/tailnet/status` tells its state, and
---   `echo 'serve NAME PORT' > /net/tailnet/ctl` offers a service to its other machines. In a page it is the
---   tailnet of the page, where no service can be offered.
---
--- `--listen <path>` creates a Unix socket and serves a machine to each client that connects, in place of standard input
--- and output, until a signal arrives. A client can start any program with the rights of this user. To limit a client, run
--- this command in `cosmic sandbox` or in a container. The socket file has mode 0600.
---
--- `--page <port>` gives the page of use.cosmic.as at `http://localhost:PORT`, until a signal arrives. The page can then
--- connect to each `--socket`, and to one more, `computer`, where this command serves a machine. It prints the address
--- where you sign in with a passkey. `cosmic docs page` describes it.
---
--- `--service <name>` gives the page the service `NAME` of this computer ([`Service.run`]) at `/n/NAME`, and may be repeated.
--- The page has no other service. It can also be the path, with a `/`, of a socket that speaks 9P2000.L, such as `./notes.sock`. That
--- has the name of its file without `.sock`. `--service /cmd` gives the page the commands of this command, at `/n/cmd`: the page can then run any program
--- with your rights. `--service /net/unix` gives it the Unix sockets of this computer, at `/n/unix`: it can then connect to each one that you
--- can connect to. A service gets a name of the page's session as the name of its caller ([`Directory.At`]), and the page
--- cannot choose another.
---
---     cosmic machine --listen computer.sock
---     cosmic machine home.db --socket computer.sock
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "run programs for a client, by messages",
  usage = "[--encrypted] [--listen <path>] [--page <port> [--site <url>] [--service <name>]...] [--socket <path>]... [<file>]",
  examples = {
    { line = "", about = "serve one client over standard input and output" },
    { line = "home.db", about = "the same, with the files of the machine in home.db" },
    { line = "--listen computer.sock", about = "serve each client that connects to a socket" },
    { line = "--page 8100", about = "give the page of use.cosmic.as a machine of this computer" },
    { line = "--page 8100 --service notes", about = "the same, and the page has the service notes at /n/notes" },
    { line = "home.db --socket computer.sock", about = "let the programs connect to that socket" },
  },
  spec = {
    ["--encrypted"] = { about = "the file is encrypted: its key is the first 32 bytes of standard input" },
    ["--listen"] = { value = "path", about = "serve each client of a new Unix socket, not standard input" },
    ["--page"] = { value = "port", integer = { min = 1, max = 65535 }, about = "give the page of use.cosmic.as at this port, with the sockets" },
    ["--site"] = { value = "url", default = "https://use.cosmic.as", about = "where the files of the page are, for --page" },
    ["--service"] = { value = "name", about = "a service for the page, by its name or the path of its socket; /cmd for commands, /net/unix for Unix sockets (repeatable)" },
    ["--socket"] = { value = "path", about = "a Unix socket for the programs, or a folder of them (repeatable)" },
  },
}

return command
