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
- Every other GET is for a file of the page. The host has its own, or
  gets it from a site such as `https://use.cosmic.as` and returns it with
  its status and headers, also where that is a redirect.

The requests for sockets need the cookie. Without it, the answer is 401,
and its text says where to sign in: `Sign in at URL`.

## the page

A page needs little of its own, because the browser loads cosmic from
https://run.cosmic.as. The page in [host.py](host.py) is an HTML file
with a shell, and a worker of about 50 lines that does this:

- It reads the newest version from `https://run.cosmic.as/latest`, and
  loads `host.mjs` and the program from `/VERSION/cosmic` there.
- It starts `cosmic machine` with the variable `COSMIC_SOCKETS`, which
  has the path `/run/NAME.sock` for each name in `/sockets`.
- If a program connects to such a path, cosmic opens the address
  `unix:/run/NAME.sock`. The worker opens the WebSocket
  `/sockets/NAME` for it.

The host sends `Cross-Origin-Opener-Policy: same-origin` and
`Cross-Origin-Embedder-Policy: require-corp` with these files. Without
them, all programs of the machine share one thread.

## the sign-in

The host makes a code at each start, and prints the address
`http://localhost:PORT/sign-in#CODE`. The page there sends the code and
a key: that of use.cosmic.as derives the key from a passkey, and that of
host.py keeps a random one in the storage of the browser. The host stores the SHA-256 of a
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
the host closes the WebSocket at once.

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
`cosmic machine --listen` and do nothing more. If it answers itself, it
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

## what a host can leave out

- `connect`, if no program of the page asks for a socket by its path.
- `computer`, if the page needs no program of the computer. `/sockets`
  then does not name it.
- All other sockets.
- The fields and lines of [`cosmic.machine`] that are not on this page:
  `terminal`, `key`, `service` and `sign`. The page does not send them.
- The code and the passkey, if something in front of the host already
  signs the person in. `POST /sign-in` can then always answer 204.

## the host in Python

[host.py](host.py) is one file with all that a host needs, also the
page. It needs Python 3.9 or later, no package, and no cosmic on your
computer. It takes the options of `cosmic machine --page`:

```text
python3 host.py --page 8100 --socket cert.sock
```

Open the address that it prints. The page has a shell of its machine,
whose files are gone when the page closes. To have the windows of
use.cosmic.as in place of that page, add `--site https://use.cosmic.as`.

Both hosts keep the keys in the same file, so a passkey of one signs in
at the other. The classes `Program`, `Connection` and `Machine` are the
socket `computer`, and `WebSocket` is the part of RFC 6455. A `start`
whose first word is not `sh` runs `cosmic`, if the computer has it.

If the page of `--site` does not load because of `CERTIFICATE_VERIFY_FAILED`, your
Python has no root certificates. On a Mac with the Python of python.org,
run `Install Certificates.command` from its folder in Applications.

This host is simpler than the reference in two ways:

- While the program at a Unix socket takes no bytes, the host does not
  see that the page is gone. The connection then stays open until that
  program goes on or ends.
- It does not answer `key`, `service` and `sign`, except with an
  `error`.

[`cosmic.machine`]: ../../cosmic/machine.tl
