# the page and your computer

The page at https://use.cosmic.as has a machine that runs cosmic
programs in the browser. `cosmic machine --page` gives that page on your
computer, and connects it to services there. The programs of the page
can then use what you connect: your commands, Claude Code, or a program
of your own.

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
- `/cmd` is the commands of your computer ([`cosmic.child.srv`]),
  at `/n/cmd` in the page. The page can then run any program with your
  rights. use.cosmic.as also has the page's own commands at `/cmd`, and
  the programs that run in the page at `/prog` ([`cosmic.proc.srv`]).
- `/net/unix` is the Unix sockets of your computer
  ([`cosmic.net.unix.srv`]), at `/n/unix` in the page. The page can then
  connect to each socket that you can connect to, such as the one of an
  agent for SSH keys. This is for sockets that do not speak 9P.

A program of the page that can only connect to a Unix socket needs a
relay, which runs in the page:

```lua
local Unix = require("cosmic.net.unix.srv")
assert(Unix.relay("/run/cert.sock", "/n/unix", "/Users/ann/cert.sock"))
```

To have the conversations of your computer in the page, with your keys
and the Claude Code there, serve them. use.cosmic.as has a service
`agent` of its own, so give this one another name:

```text
cosmic serve agent
ln -s agent.sock ~/.local/state/cosmic/srv/mine.sock
cosmic machine --page 8100 --service mine
```

The first and the last command run until you press Ctrl-C. In the page,
`bind /n/mine /mnt/agent` puts these conversations in the place of its
own. `claude` must be in the `PATH` of the first command for models such
as `claude/opus`.

To give the page less, serve less at the socket. All programs of the
page, and its agents, have the same services.

A service learns who calls. [`Directory.At`] gives it a name such as
`page-3fa9c1d2`, with a number that each sign-in has of its own. This
command puts the name there, in place of what the page says. A program
of your computer that mounts the service has the number of its process.

## the sign-in

Each start prints a new code. The page gets a key from the passkey,
derives another one for this command, and sends that. The command stores
the hash of each key that comes with the code, one on each line of
`~/.config/cosmic/page-keys`. After that, the key needs no code. To
remove all passkeys, delete that file. The sessions are in memory, so
you sign in again after each start.

The files of the page are in the storage of the browser, which belongs
to the address. So give the page the same port each time: at another
port, it has an empty disk.

[`cosmic.child.srv`]: ../../cosmic/child/srv.tl
[`cosmic.net.unix.srv`]: ../../cosmic/net/unix/srv.tl
[`cosmic.proc.srv`]: ../../cosmic/proc/srv.tl
[`Directory.At`]: ../../cosmic/directory.tl
[`Service.run`]: ../../cosmic/service.tl
