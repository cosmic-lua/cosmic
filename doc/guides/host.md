# write a host for the page

A host is a small program on your computer. It gives the page of
https://use.cosmic.as at an address of `localhost`, and joins the page
to Unix sockets and programs of the computer. `cosmic machine --page` is
the reference host ([page.md](page.md)). This guide is the protocol,
with a complete second host in Python at its end. The same tests run
against both.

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
  page of another origin.
- Every other GET is for a file of the page. The host gets it from
  `https://use.cosmic.as` and returns it with its status and headers.

The requests for sockets need the cookie. Without it, the answer is 401,
and its text says where to sign in: `Sign in at URL`.

## the sign-in

The host makes a code at each start, and prints the address
`http://localhost:PORT/sign-in#CODE`. The page there makes a passkey,
derives a key from it, and sends both. The host stores the SHA-256 of a
key that comes with the code, so that this key needs no code after that.
The cookie has the name `page-PORT`, a random value, and
`Path=/; HttpOnly; SameSite=Strict`.

An app, such as the Mac app, signs in as the page does. It asks the
person once for the code, and sends the cookie itself.

## the bytes

Each side sends bytes in binary messages of the WebSocket. How they are
cut into messages has no meaning. An empty message says that this side
sends no more. When both have said it, the host closes the WebSocket. If
the page closes it first, the host ends the connection to the socket. If
nothing listens at the socket, the host closes the WebSocket at once.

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
  always starts `sh`, so a host needs no other program of cosmic.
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
  `exit` follows, with 126 if there was no start.

The host ignores a line for an `id` that has ended. When the page sends
no more or is gone, the host ends all of its programs and connections.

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

It needs Python 3.9 or later and no package. Copy it to `host.py`:

```text
python3 host.py 8100 https://use.cosmic.as cert.sock
```

The words after the site are paths of Unix sockets. A socket has the
name of its file without `.sock`.

If the page does not load because of `CERTIFICATE_VERIFY_FAILED`, your
Python has no root certificates. On a Mac with the Python of python.org,
run `Install Certificates.command` from its folder in Applications.

```text
"""Gives the page of https://use.cosmic.as, and joins it to Unix sockets and programs here: python3 host.py PORT SITE [SOCKET...]"""
import base64, functools, hashlib, hmac, json, os, queue, secrets, signal, socket, subprocess, sys, threading
import urllib.error, urllib.parse, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8100
SITE = sys.argv[2].rstrip("/") if len(sys.argv) > 2 else "https://use.cosmic.as"
SOCKETS = {Path(path).stem: path for path in sys.argv[3:]}
ORIGIN = f"http://localhost:{PORT}"
KEYS = Path.home() / ".config" / "cosmic" / "page-keys"  # the hashes of the keys that can sign in
CODE = secrets.token_urlsafe(16)  # lets a new key sign in
sessions = set()


class WebSocket:
    """Carries bytes in binary messages. An empty message ends those of one direction."""

    def __init__(self, handler):
        self.file, self.socket, self.lock = handler.rfile, handler.connection, threading.Lock()

    def read(self):
        """Returns the next bytes, b"" when the page sends no more, or None when it is gone."""
        whole = b""
        while True:
            head = self.file.read(2)
            if len(head) < 2 or head[0] & 15 == 8:
                return None
            size = head[1] & 127
            if size > 125:
                size = int.from_bytes(self.file.read(2 if size == 126 else 8), "big")
            mask, data = self.file.read(4), self.file.read(size)
            if len(data) < size:
                return None
            if head[0] & 15 > 8:  # a ping or a pong
                continue
            mask = (mask * (size // 4 + 1))[:size]
            whole += (int.from_bytes(data, "big") ^ int.from_bytes(mask, "big")).to_bytes(size, "big")
            if head[0] & 128:
                return whole

    def write(self, data, kind=2):
        size = len(data)
        length = bytes([size]) if size < 126 else b"\x7e" + size.to_bytes(2, "big") if size < 65536 else b"\x7f" + size.to_bytes(8, "big")
        with self.lock:
            self.socket.sendall(bytes([128 | kind]) + length + data)


def carry(page, path):
    """Carries the bytes between the page and the Unix socket at `path`."""
    there = socket.socket(socket.AF_UNIX)
    there.connect(path)

    def back():
        try:
            while data := there.recv(65536):
                page.write(data)
            page.write(b"")
        except OSError:
            pass

    reading = threading.Thread(target=back)
    reading.start()
    try:
        while data := page.read():
            there.sendall(data)
        there.shutdown(socket.SHUT_WR if data == b"" else socket.SHUT_RDWR)
    except OSError:  # it takes no more, but can still send
        pass
    reading.join()
    there.close()


class Program:
    """A program, or a connection to a Unix socket, that the page knows as `id`."""

    def __init__(self, tell, start=None, connect=None):
        self.tell, self.input, self.process = tell, queue.Queue(), None
        if start:
            self.process = subprocess.Popen(start["words"], cwd=start.get("cwd"), env={**os.environ, **start.get("env", {})},
                                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
            self.reads, self.writes = [self.process.stdout, self.process.stderr], self.process.stdin
        else:
            self.socket = socket.socket(socket.AF_UNIX)
            self.socket.connect(connect)
            self.reads, self.writes = [self.socket.makefile("rb")], self.socket.makefile("wb")

    def feed(self):
        try:
            while data := self.input.get():
                self.writes.write(data)
                self.writes.flush()
            self.writes.close() if self.process else self.socket.shutdown(socket.SHUT_WR)
        except OSError:  # it takes no more
            pass

    def follow(self, file, fd):
        while data := file.read1(65536):
            self.tell(output=base64.b64encode(data).decode(), fd=fd)

    def run(self):
        """Passes the bytes on until the end, and returns the exit status."""
        feeding = threading.Thread(target=self.feed, daemon=True)
        followers = [threading.Thread(target=self.follow, args=one) for one in zip(self.reads, (1, 2))]
        for one in [feeding, *followers]:
            one.start()
        for one in followers:
            one.join()
        if self.process:
            status = self.process.wait()
            return status if status >= 0 else 128 - status
        self.tell(eof=True)
        feeding.join()
        self.socket.close()
        return 0

    def stop(self, number):
        if self.process:
            os.killpg(self.process.pid, number)
        else:
            self.input.put(b"")
            self.socket.shutdown(socket.SHUT_RDWR)


class Machine:
    """Runs the programs of one page."""

    def __init__(self, page):
        self.page, self.running = page, {}

    def tell(self, id, **event):
        try:
            self.page.write(json.dumps({"id": id, **event}).encode() + b"\n")
        except OSError:  # the page is gone
            pass

    def serve(self):
        rest = b""
        while data := self.page.read():
            *lines, rest = (rest + data).split(b"\n")
            for line in lines:
                self.take(**json.loads(line))
        for id in list(self.running):
            self.take(id, signal=signal.SIGKILL)

    def take(self, id, **asked):
        one = self.running.get(id)
        try:
            if "start" in asked or "connect" in asked:
                self.running[id] = Program(functools.partial(self.tell, id), **asked)
                threading.Thread(target=self.run, args=[id]).start()
            elif one and "input" in asked:
                one.input.put(base64.b64decode(asked["input"]))
            elif one and "eof" in asked:
                one.input.put(b"")
            elif one and "signal" in asked:
                one.stop(asked["signal"])
        except OSError as error:
            if not one:
                self.tell(id, error=str(error))
                self.tell(id, exit=126)

    def run(self, id):
        status = self.running[id].run()
        del self.running[id]
        self.tell(id, exit=status)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def answer(self, status, body=b"", headers=()):
        self.send_response(status)
        for name, value in [*headers, ("Content-Length", str(len(body)))]:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        given = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path != "/sign-in":
            return self.answer(404)
        known = KEYS.read_text().split() if KEYS.exists() else []
        hashed = hashlib.sha256(given["key"].encode()).hexdigest()
        if not any(hmac.compare_digest(hashed, one) for one in known):
            if not hmac.compare_digest(given.get("code", "").encode(), CODE.encode()):
                return self.answer(403)
            KEYS.parent.mkdir(parents=True, exist_ok=True)
            KEYS.write_text("\n".join([*known, hashed]))
        session = secrets.token_urlsafe(32)
        sessions.add(f"page-{PORT}={session}")
        self.answer(204, headers=[("Set-Cookie", f"page-{PORT}={session}; Path=/; HttpOnly; SameSite=Strict")])

    def do_GET(self):
        path = urllib.parse.unquote(self.path)
        if self.headers["Host"] != f"localhost:{PORT}":
            self.answer(302, headers=[("Location", ORIGIN + "/")])
        elif path != "/sockets" and not path.startswith("/sockets/"):
            self.site()
        elif not sessions.intersection(self.headers.get("Cookie", "").split("; ")):
            self.answer(401, f"Sign in at {ORIGIN}/sign-in".encode())
        elif path == "/sockets":
            names = json.dumps({"sockets": sorted({"computer", *SOCKETS})}, separators=(",", ":"))
            self.answer(200, names.encode(), [("Content-Type", "application/json")])
        else:
            self.open(path.removeprefix("/sockets/"))

    def open(self, name):
        if name != "computer" and name not in SOCKETS:
            return self.answer(404)
        if self.headers["Origin"] != ORIGIN:  # a page of another port gets the cookie too
            return self.answer(403)
        key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
        self.end_headers()
        self.close_connection = True
        page = WebSocket(self)
        try:
            if name in SOCKETS:
                carry(page, SOCKETS[name])
            else:
                Machine(page).serve()
                page.write(b"")
            page.write(b"", 8)
        except OSError:  # nothing listens there, or the page is gone
            pass

    def site(self):
        request = urllib.request.Request(SITE + self.path, headers={"User-Agent": "host"})
        try:
            got = urllib.request.urlopen(request, timeout=60)
        except urllib.error.HTTPError as error:
            got = error
        except OSError as error:
            return self.answer(502, f"{SITE} did not answer: {error}".encode())
        own = ("connection", "content-length", "date", "server", "transfer-encoding")
        self.answer(got.status, got.read(), [one for one in got.headers.items() if one[0].lower() not in own])

    def log_message(self, *args):
        pass


server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
print(f"{ORIGIN}/sign-in" + ("" if KEYS.exists() else f"#{CODE}") + f"\nFor a new app: {CODE}\nFor a new passkey: {ORIGIN}/sign-in#{CODE}", flush=True)
server.serve_forever()
```

This host is simpler than the reference in one way. While the program at
a Unix socket takes no bytes, the host does not see that the page is
gone. The connection then stays open until that program goes on or ends.

[`cosmic.machine`]: ../../cosmic/machine.tl
