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

Open the first address, create a passkey, and the page opens. The
command runs until you press Ctrl-C. `--site` gives another copy of the
page, such as one that you develop.

## the sockets

The page always has the socket `computer`. There the command serves a
machine ([`cosmic.machine`]), which starts programs with your rights, in
the folder where you started the command. The agent of the page uses it
to start Claude Code (`cosmic agent --model claude/opus`).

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

## the requests

The page has one origin, `http://localhost:PORT`. A browser gives a
passkey to `localhost`, not to `127.0.0.1`.

- `POST /sign-in` with `{"key": ..., "code": ...}` signs in. The answer
  is 204 with a cookie, or 403.
- `GET /sockets` returns the names, as `{"sockets": ["computer"]}`.
- `GET /sockets/NAME` opens a WebSocket that carries the bytes of the
  socket in binary messages. An empty message ends the bytes of one
  direction, and the WebSocket closes when both have ended. It closes at
  once if nothing listens at the socket.
- Every other GET is for a file of the page, which comes from the site.

The requests for sockets need the cookie. Without it, the answer is 401,
and its text says where to sign in. A WebSocket from a page of another
origin gets 403.

## the sign-in

Each start prints a new code. The page gets a key from the passkey,
derives another one for this command, and sends that. The command stores
the hash of each key that comes with the code, one on each line of
`~/.config/cosmic/page-keys`. After that, the key needs no code. To
remove all passkeys, delete that file. The sessions are in memory, so
you sign in again after each start.

An app, such as the Mac app, signs in as the page does. It asks the
person once for the code, and sends the cookie itself.

[`cosmic.machine`]: ../../cosmic/machine.tl
