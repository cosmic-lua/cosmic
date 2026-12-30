# write a host for the page

A host is a small program on your computer. It gives a page at an
address of `localhost`. A cosmic machine runs in that page, and the host
joins it to Unix sockets and programs of the computer. `cosmic machine --page` is
the reference host ([page.md](page.md)). This guide is the protocol,
and [host.py](host.py) is a complete second host, in Python with only
its standard library. The same tests run against both.

A host knows nothing of agents. The machine in the page speaks with
Claude Code, Antigravity or any other program itself. The host only
starts what the page names, and carries the bytes.

## the requests

The origin of the page is `http://localhost:PORT`, because a browser
gives a passkey to `localhost`, and not to `127.0.0.1`. The host listens
at 127.0.0.1, and sends a request with another `Host` to that origin.

- `POST /sign-in` with `{"key": ..., "code": ...}` signs in. The answer
  is 204 with a cookie, or 403.
- `GET /sockets` returns the names of the sockets, as
  `{"sockets": ["computer"]}`.
- `GET /sockets/NAME` opens a WebSocket that carries the bytes of the
  socket. The answer is 404 if there is no such socket, and 403 for a
  page of another origin. An app can leave out `Origin`.
- Every other GET is for a file of the page. The host gets it from
  `https://use.cosmic.as` and returns it with its status and headers,
  also where that is a redirect.

The requests for sockets need the cookie. Without it, the answer is 401,
and its text says where to sign in: `Sign in at URL`.

## the page

A host needs no page of its own. A GET that it passes on to
`https://use.cosmic.as` gives the whole environment: the windows, the
programs, the sign-in and the start without a network. Pass on these
headers too: `Content-Type`, `Content-Security-Policy`,
`Cross-Origin-Opener-Policy` and `Cross-Origin-Embedder-Policy`. Without
the last two, all programs of the machine share one thread.

The host keeps nothing of the page. The disk of the machine is in the
storage of the browser, so its files stay after a reload, and after the
page or the host ends. That storage belongs to the origin of the page.
Give the page the same port each time: at another port, the machine has
an empty disk. For the same reason, its files are not those of
https://use.cosmic.as.

Passkeys work, because the page is at `localhost`. One signs in to the
host. `Lock` makes another one and encrypts the disk with it.

## the sign-in

The host makes a code at each start, and prints the address
`http://localhost:PORT/sign-in#CODE`. The page there sends the code and
a key that it derives from a passkey. The host stores the SHA-256 of a
key that comes with the code, so that this key needs no code after that.
An empty key is refused, because it would sign in everyone who sends none.
The cookie has the name `page-PORT`, a random value, and
`Path=/; HttpOnly; SameSite=Strict`.

An app, such as the Mac app, signs in as the page does. It asks the
person once for the code, and sends the cookie itself.

## the bytes

Each side sends bytes in binary messages of the WebSocket. How they are
cut into messages has no meaning. An empty message says that this side
sends no more. When both have said it, the host closes the WebSocket. If
the page closes it first, the host passes on what the page sent before,
and ends the connection to the socket. If nothing listens at the socket,
or the connection breaks, the host closes the WebSocket without an empty
message.

If the program at the socket takes no more bytes, the host drops those
of the page, but still reads them: the program can have more to say.

Most languages have a library for WebSockets. Without one, a host needs
four things of RFC 6455: the answer to the handshake, frames of all
three lengths, the mask on the frames of the page, and messages that
come in several frames. It answers a ping with a pong, and a close with
a close. A message of the
page can have 64 MiB at most, because the reference host refuses a
longer one.

For `/sockets/NAME`, the host makes a new connection to a Unix socket
and carries the bytes as they are.

## the socket computer

`computer` is the control channel: the page asks there for programs and
for more connections. The host can give the bytes to a
`cosmic machine --listen` and do nothing more, as the reference host
does. If it answers itself, it
speaks the lines of [`cosmic.machine`]. Each line is a JSON object with
an `id` that the page chooses, and bytes are in base64. The page sends:

```text
{"id": "1", "start": {"words": ["sh", "-c", "wc -c"], "cwd": "/tmp", "env": {"A": "b"}}}
{"id": "1", "input": "aGVsbG8="}
{"id": "1", "eof": true}
{"id": "1", "signal": 2}
{"id": "2", "connect": "/home/ann/cert.sock"}
```

- `start` starts a program. `cwd` and `env` can be missing. The page
  always starts `sh`, so a host needs no other program of cosmic: the
  shell of the computer will do.
- `input` is for the standard input, and `eof` ends it.
- `signal` goes to the program and to what it started.
- `connect` connects to a Unix socket. After that, `input` and `eof` are
  for the other end, and any `signal` closes the connection.

The host answers with:

```text
{"id": "1", "output": "NQo=", "fd": 1}
{"id": "1", "exit": 0}
{"id": "2", "eof": true}
{"id": "2", "error": "cert.sock: connection refused"}
```

- `output` is what the program wrote: `fd` is 1 for the standard output
  and 2 for the standard error. For a connection it is always 1.
- `exit` is the last line for an `id`, after all output. It has the exit
  status, or 128 plus the number of the signal that ended the program.
- `eof` says that the other end of a connection sends no more. The
  `exit` follows when the page has sent its own `eof`.
- `error` says why a program did not start or a connection failed. The
  `exit` follows, with 126 if there was no start, and 1 if a connection
  failed later. Its text is for a person.

The host ignores a line for an `id` that has ended. When the page sends
no more or is gone, the host ends all of its programs and connections.
Each `exit` comes before the empty message of the host. The programs
also end when the host does, by Ctrl-C or because its terminal closes.

## more sockets

A program of this user can offer more sockets at the Unix socket
`~/.local/state/cosmic-host/host.sock`. The host listens there once its
port listens. The folder must belong to this user, and its group and
others must not write to it. The socket has mode 0600. A host does not
take the socket of another host that still listens there. Each line is
a JSON object.

- The first line `{"offers": ["proxy"]}` makes the connection a control.
  A later line `{"offers": [...]}` changes the names. The names go when
  the control ends. The first control that offers a name has it.
- When the page opens `proxy`, the host sends
  `{"open": "ID", "name": "proxy"}` on that control. ID is a random
  string of 1 to 64 characters, so that no other program can take the
  connection.
- The program then makes a new connection to `host.sock`, and sends
  `{"opened": "ID"}` there. After that line, the bytes are those of the
  socket.
- Or the program sends `{"refused": "ID", "error": "why"}` on the same
  control. The page then sees the end of its WebSocket. If the control
  ends first, the open fails at once.

A name is a letter or a digit, and then at most 63 more of those, `.`,
`_` or `-`. The host leaves out any other name. A first line that is
not one of the two above, or that does not come in 20 seconds, ends
the connection. A line has at most 64 KiB.

So a proxy that listens at a Unix socket elsewhere needs only a small
program that offers it, and no `--socket` and no new start of the host.

A name that ends in `.disk` is a disk: its bytes are 9P2000.L. The app
of use.cosmic.as has the disk `NAME.disk` at `/n/NAME`
([disk.md](disk.md)). [disk.py](disk.py) offers a folder in this way.

`--to PATH` gives the same sockets to a program that listens at the Unix
socket `PATH`, such as the app of use.cosmic.as on a Mac. The host is
then the program that offers, with the same lines: it connects to
`PATH`, offers all its names there, and offers again when they change.
It connects again each time that program goes. The listener gets every
socket, so the host connects only if the folder of `PATH` belongs to
this user and its group and others cannot write to it.
`cosmic machine --to PATH` does this with no page.

## what a host can leave out

- `connect`, if no program of the page asks for a socket by its path.
- `computer`, if the page needs no program of the computer. `/sockets`
  then does not name it.
- All other sockets, `host.sock` and `--to`.
- The fields and lines of [`cosmic.machine`] that are not on this page:
  `terminal`, `key`, `service` and `sign`. The page does not send them.
- The code and the passkey, if something in front of the host already
  signs the person in. `POST /sign-in` can then always answer 204.

## the host in Python

[host.py](host.py) is one file with all that a host needs. It needs
Python 3.9 or later, no package, and no cosmic on your computer. It
takes the options of `cosmic machine --page`:

```text
python3 host.py --page 2676 --socket cert.sock
```

Open the address that it prints, and create a passkey. If the page then
asks for it, sign in with it once your password manager has saved it. The
environment of use.cosmic.as opens. Without `--page`, the port is 2676, which is
COSM on the keys of a phone.

Both hosts keep the keys in the same file, so a passkey of one signs in
at the other. Like the reference host, it has no socket `computer`, and
`WebSocket` is the part of RFC 6455.

[programs.py](programs.py) beside it offers programs of the computer
at `host.sock`, to either host. Each connection starts the program, and
the program ends with the connection. Its `PROGRAMS` has Claude Code
without its tools, as the socket `claude`, for the agent of the page:

```text
python3 programs.py
```

If the page does not load because of `CERTIFICATE_VERIFY_FAILED`, your
Python has no root certificates. On a Mac with the Python of python.org,
run `Install Certificates.command` from its folder in Applications.

This host is simpler than the reference in two ways:

- While the program at a Unix socket takes no bytes, the host does not
  see that the page is gone. The connection then stays open until that
  program goes on or ends.
- If the program closes its end before it has read all bytes of the page,
  the page can see a clean end.

[`cosmic.machine`]: ../../cosmic/machine.tl
