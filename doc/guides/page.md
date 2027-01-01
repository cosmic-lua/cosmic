# the page and your computer

The page at https://use.cosmic.as has a machine that runs cosmic
programs in the browser. `cosmic machine --page` gives that page on your
computer, and connects it to Unix sockets there. The programs of the
page can then use your computer, or any program that you connect.

```text
$ cosmic machine --page 8100
http://localhost:8100/sign-in#EXAMPLE-CODE
For a new app: EXAMPLE-CODE
For a new passkey: http://localhost:8100/sign-in#EXAMPLE-CODE
```

Open the first address and create a passkey. The page opens, or it asks
you to sign in with the passkey once your password manager has saved it.
The command runs until you press Ctrl-C. `--site` gives another copy of the
page, such as one that you develop.

## the sockets

The page always has the socket `computer`. There the command serves a
machine ([`cosmic.machine`]), which starts programs with your rights, in
the folder where you started the command. The agent of the page uses it
to start Claude Code (`cosmic agent --model claude/opus`). Its program,
`claude`, must be in the `PATH` of the command.

Give more sockets with `--socket`. The name of a socket is the name of
its file without `.sock`:

```text
cosmic machine --page 8100 --socket anthropic.sock --socket build.sock
```

A folder gives each `.sock` file in it, also one that comes later. Any
program can listen at such a socket. If its name is that of a
provider, such as `anthropic`, the agent sends its requests there, and
the program can add the key. To choose what the page gets as `computer`,
give a socket with that name:

```text
cosmic sandbox --system --programs --grant .:rwc -- cosmic machine --listen computer.sock
cosmic machine --page 8100 --socket computer.sock
```

The other end can be in a sandbox as here, in a container, or on another
computer.

At a socket with the name `claude`, Claude Code itself answers, and the
agent then does not need `computer` for it. [host.md](host.md) says what
the program at that socket receives.

The programs of the page find the sockets as files in `/run`, such as
`/run/computer.sock` and `/run/anthropic.sock`. Each connection to such a
file, and each opening of it, is a new connection on your computer.

A program there can also reach any other Unix socket of the computer,
with no change to this command. `/run/computer/PATH` is the socket at
`/PATH`, and a link gives it a name of its own:

```text
ln -s /run/computer/Users/ann/cert.sock /run/cert.sock
```

The page cannot see the files of the computer. So each path in
`/run/computer` looks like a socket, and where nothing listens, the
connection opens and then breaks off.

## the services

`--service` gives the page the files of a service of your computer. The
page has no service that you do not name:

```text
cosmic machine --page 8100 --service notes --service /cmd
```

- A name, such as `notes`, is that of a service that
  [`Service.run`] serves. The programs of the page have its files at
  `/n/notes`. The service can start later than this command.
- A path with a `/`, such as `./notes.sock`, is the socket of any program that
  speaks 9P2000.L there. The page has it by the name of the file without
  `.sock`.
- `/cmd` is the commands of your computer ([`cosmic.service.commands`]),
  at `/n/cmd` in the page. The page can then run any program with your
  rights. `/cmd` in the page starts programs in the page.
- `/net/unix` is the Unix sockets of your computer
  ([`cosmic.service.unix`]), at `/n/unix` in the page. The page can then
  connect to each socket that you can connect to, such as the one of an
  agent for SSH keys. This is for sockets that do not speak 9P.

A program of the page that can only connect to a Unix socket needs a
relay, which runs in the page:

```lua
local Unix = require("cosmic.service.unix")
assert(Unix.relay("/run/cert.sock", "/n/unix", "/Users/ann/cert.sock"))
```

To give the page less, serve less at the socket. All programs of the
page, and its agents, have the same services.

A service learns who calls. [`Directory.At`] gives it a name such as
`page-3fa9c1d2`, with a number that each sign-in has of its own. This
command puts the name there, in place of what the page says. A program
of your computer that mounts the service has the name `""`.

## the sign-in

Each start prints a new code. The page gets a key from the passkey,
derives another one for this command, and sends that. The command stores
the hash of each key that comes with the code, one on each line of
`~/.config/cosmic/page-keys`. After that, the key needs no code. To
remove all passkeys, delete that file. The sessions are in memory, so
you sign in again after each start.

## another host

`cosmic machine --page` is one host of the page. The protocol is small,
so you can write another one: [host.md](host.md) describes it, and
[host.py](host.py) is a complete host in Python.

[`cosmic.machine`]: ../../cosmic/machine.tl
[`cosmic.service.commands`]: ../../cosmic/service/commands.tl
[`cosmic.service.unix`]: ../../cosmic/service/unix.tl
[`Directory.At`]: ../../cosmic/directory.tl
[`Service.run`]: ../../cosmic/service.tl
