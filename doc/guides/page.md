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

The page has only the sockets that you give it. This command only
carries their bytes. A socket with the name `computer` is a machine
([`cosmic.machine`]), which starts programs with your rights.
`cosmic machine --listen` serves one, in the folder where you start it:

```text
cosmic machine --listen computer.sock
cosmic machine --page 8100 --socket computer.sock
```

The agent of the page uses it to start Claude Code
(`cosmic agent --model claude/opus`) or Antigravity
(`--model antigravity/helium`). Their programs, `claude` and `agy`, must
be in the `PATH` of the machine.

Give more sockets with `--socket`. The name of a socket is the name of
its file without `.sock`:

```text
cosmic machine --page 8100 --socket anthropic.sock --socket build.sock
```

A folder gives each `.sock` file in it, also one that comes later. Any
program can listen at such a socket. If its name is that of a
provider, such as `anthropic`, the agent sends its requests there, and
the program can add the key. To limit what `computer` can do, start
its machine in a sandbox:

```text
cosmic sandbox --system --programs --grant .:rwc -- cosmic machine --listen computer.sock
cosmic machine --page 8100 --socket computer.sock
```

The other end can be in a sandbox as here, in a container, or on another
computer.

The programs of the page find the sockets as files in `/run`, such as
`/run/computer.sock` and `/run/anthropic.sock`. Each connection to such a
file, and each opening of it, is a new connection on your computer.

With the socket `computer`, a program there can also reach any other
Unix socket of the computer, with no change to this command. `/run/computer/PATH` is the socket at
`/PATH`, and a link gives it a name of its own:

```text
ln -s /run/computer/Users/ann/cert.sock /run/cert.sock
```

The page cannot see the files of the computer. So each path in
`/run/computer` looks like a socket, and where nothing listens, the
connection opens and then breaks off.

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
