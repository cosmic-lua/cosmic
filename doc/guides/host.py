"""Gives a page at http://localhost:PORT with a cosmic machine in it, and connects that to the Unix sockets of this computer.

It needs only the standard library of Python 3.9 or later, and no cosmic here: the files of the page come from use.cosmic.as.

    python3 host.py [--page PORT] [--site URL] [--socket PATH]...

The page is the environment of use.cosmic.as, or of the site that --site names. host.md describes the protocol. There is one more
socket, `computer`, where the class Machine starts programs and connects to other sockets.
"""
import argparse, base64, contextlib, hashlib, hmac, json, os, queue, secrets, signal, socket, subprocess, sys, threading, time
import urllib.error, urllib.parse, urllib.request
from http.client import HTTPException
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PIECE = 1 << 16  # the most bytes that are read at once
GRACE = 2  # how many seconds a program has to end once its client is gone


class Program:
    """A program that a client of the machine started."""

    all = set()  # those that run, which end with this process

    def __init__(self, words, cwd=None, env=None, terminal=False):
        if not words:
            raise ValueError("start names no program")
        # The words are those of `cosmic`. Its `sh` can be the shell of this computer.
        self.process = subprocess.Popen(
            words if words[0] == "sh" else ["cosmic", *words], cwd=cwd, env={**os.environ, **(env or {})},
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT if terminal else subprocess.PIPE,
            start_new_session=True)  # so that a signal also reaches the programs that this one started
        Program.all.add(self)

    def signal(self, number):
        """Sends a signal to the program and what it started. Returns False if all have ended."""
        try:
            os.killpg(self.process.pid, number)
        except OSError:
            return False
        return True

    def close(self):
        self.signal(signal.SIGTERM)
        until = time.monotonic() + GRACE
        while self.signal(0) and time.monotonic() < until:
            time.sleep(0.02)
        self.signal(signal.SIGKILL)

    def feed(self, pieces):
        with contextlib.suppress(OSError), self.process.stdin as stdin:  # the program may read no more
            for piece in pieces:
                stdin.write(piece)
                stdin.flush()

    def attend(self, tell):
        def follow(stream, fd):
            for piece in iter(lambda: stream.read1(PIECE), b""):
                tell(output=base64.b64encode(piece).decode(), fd=fd)

        outputs = [spawn(follow, self.process.stdout, 1)]
        if self.process.stderr:
            outputs.append(spawn(follow, self.process.stderr, 2))
        status = self.process.wait()
        for output in outputs:
            output.join()
        Program.all.discard(self)
        return status if status >= 0 else 128 - status


class Connection:
    """A connection to a Unix socket that a client of the machine asked for."""

    def __init__(self, path):
        self.socket, self.closed, self.lost = connect(path), False, None
        self.over = threading.Event()  # nothing more goes to the other end

    def signal(self, number):
        self.close()

    def close(self):
        self.closed = True
        self.over.set()
        hang_up(self.socket)

    def feed(self, pieces):
        try:
            for piece in pieces:
                self.socket.sendall(piece)
            self.socket.shutdown(socket.SHUT_WR)
        except OSError as error:  # the other end can still have something to say
            self.lost = self.lost or error
        self.over.set()

    def attend(self, tell):
        with self.socket:
            try:
                for piece in iter(lambda: self.socket.recv(PIECE), b""):
                    tell(output=base64.b64encode(piece).decode(), fd=1)
            except OSError as error:
                self.lost = self.lost or error
            if not self.closed and not self.lost:
                tell(eof=True)
                self.over.wait()
        if self.closed or not self.lost:
            return 0
        tell(error=str(self.lost))
        return 1


class Machine:
    """Reads the requests of one client, a JSON object on each line, and writes events in the same form."""

    def __init__(self, client):
        self.client, self.turn, self.running = client, threading.Lock(), {}

    def tell(self, id, **event):
        with self.turn, contextlib.suppress(OSError):  # if the client is gone, its requests end too
            if "exit" in event:
                self.running.pop(id, None)
            self.client.sendall(json.dumps({"id": id, **event}).encode() + b"\n")

    def serve(self):
        with self.client:
            with contextlib.suppress(OSError), self.client.makefile("rb") as lines:
                for line in lines:
                    self.take(line)
            ending = [(spawn(one.close), attending) for one, _, attending in list(self.running.values())]
            for closing, attending in ending:
                closing.join()
                attending.join()
            with self.turn:  # the last `exit` may be on its way
                pass

    def take(self, line):
        id = ""
        try:
            request = json.loads(line)
            id = request.pop("id")
            (action, value), = request.items()
            one, pieces, _ = self.running.get(id, (None, queue.Queue(), None))
            if action in ("start", "connect"):
                if one:
                    raise ValueError("a program with this id is already running")
                self.start(id, action, value)
            elif action == "input":
                pieces.put(base64.b64decode(value, validate=True))
            elif action == "eof":
                pieces.put(None)
            elif action == "signal":
                if one:
                    one.signal(value)
            else:
                raise ValueError(f"this machine does not know the request {action}")
        except Exception as error:  # a mistake of the client does not stop the machine
            self.tell(id, error=f"{type(error).__name__}: {error}")

    def start(self, id, action, value):
        try:
            one = Program(**value) if action == "start" else Connection(value)
        except Exception as error:
            self.tell(id, error=str(error))
            return self.tell(id, exit=126)
        pieces, ready = queue.Queue(), threading.Event()

        def attend():
            ready.wait()
            status = one.attend(lambda **event: self.tell(id, **event))
            pieces.put(None)
            self.tell(id, exit=status)

        spawn(one.feed, iter(pieces.get, None))
        self.running[id] = one, pieces, spawn(attend)
        ready.set()


class WebSocket:
    """The end of the server of a WebSocket (RFC 6455)."""

    def __init__(self, reader, writer):
        self.reader, self.writer, self.turn, self.closed = reader, writer, threading.Lock(), False

    @staticmethod
    def accept(key):
        return base64.b64encode(hashlib.sha1(key.encode() + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest()).decode()

    def send(self, data, kind=2):
        size = len(data)
        if size < 126:
            head = bytes([0x80 | kind, size])
        elif size < 1 << 16:
            head = bytes([0x80 | kind, 126]) + size.to_bytes(2, "big")
        else:
            head = bytes([0x80 | kind, 127]) + size.to_bytes(8, "big")
        with self.turn:
            if not self.closed:
                self.closed = kind == 8
                self.writer.write(head + data)

    def close(self):
        self.send((1000).to_bytes(2, "big"), 8)

    def read(self, size):
        data = self.reader.read(size)
        if len(data) < size:
            raise ConnectionError("the page is gone")
        return data

    def messages(self):
        """Yields each message until the page closes the WebSocket."""
        message = b""
        while True:
            first, size = self.read(2)
            size &= 0x7F  # the other bit says that there is a mask, which each frame of a browser has
            if size > 125:
                size = int.from_bytes(self.read(2 if size == 126 else 8), "big")
            mask = self.read(4)
            data = self.read(size)
            whole = int.from_bytes(data, "big") ^ int.from_bytes((mask * (size // 4 + 1))[:size], "big")
            data, kind = whole.to_bytes(size, "big"), first & 0x0F
            if kind == 8:
                return self.close()
            if kind == 9:  # ping
                self.send(data, 10)
            elif kind < 3:  # a part of a message
                message += data
                if first & 0x80:  # the last one
                    yield message
                    message = b""


def carry(page, there):
    """Carries bytes between the WebSocket `page` and the socket `there`. An empty message ends those of one direction."""
    turn, ended = threading.Lock(), []

    def end(direction):
        with turn:
            if direction not in ended:
                ended.append(direction)
                if len(ended) == 2:
                    page.close()

    def give():
        with contextlib.suppress(OSError):  # the page may be gone
            try:
                for piece in iter(lambda: there.recv(PIECE), b""):
                    page.send(piece)
            except OSError:  # a close without an empty message says that the connection broke
                return page.close()
            page.send(b"")
            end("given")

    giving = spawn(give)
    with contextlib.suppress(OSError):
        for message in page.messages():
            if "taken" in ended:
                continue
            try:
                there.sendall(message)
                if not message:
                    there.shutdown(socket.SHUT_WR)
            except OSError:  # it takes no more, but may still have something to say
                message = b""
            if not message:
                end("taken")
    hang_up(there)
    giving.join()
    there.close()


def spawn(does, *arguments):
    thread = threading.Thread(target=does, args=arguments, daemon=True)
    thread.start()
    return thread


def connect(path):
    there = socket.socket(socket.AF_UNIX)
    try:
        there.connect(path)
    except OSError as error:
        there.close()
        raise OSError(f"{path}: {error.strerror or error}") from error
    return there


def hang_up(there):
    """Ends both directions, which also wakes a thread that reads. A close does not."""
    with contextlib.suppress(OSError):
        there.shutdown(socket.SHUT_RDWR)


class SameAddress(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_):  # the browser follows a redirect itself
        return None


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True

    def answer(self, status, body=b"", headers=()):
        self.send_response(status)
        for name, value in [*headers, *([] if status == 204 else [("Content-Length", str(len(body)))])]:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def elsewhere(self):
        """Sends a request for another host, such as 127.0.0.1, to the origin of the page."""
        origin = self.server.origin
        if f"http://{self.headers.get('Host')}" == origin:
            return False
        self.answer(302, headers=[("Location", origin + "/")])
        return True

    def do_GET(self):
        page, path = self.server, self.path.partition("?")[0]
        if self.elsewhere():
            return
        if path not in ("/sockets", "/services") and not path.startswith("/sockets/"):
            self.site()
        elif not any(one in page.sessions for one in self.headers.get("Cookie", "").split("; ")):
            self.answer(401, f"Sign in at {page.origin}/sign-in".encode())
        elif path == "/services":
            self.answer(200, b'{"services": []}', [("Content-Type", "application/json")])
        elif path == "/sockets":
            names = sorted({"computer", *page.sockets()})
            self.answer(200, json.dumps({"sockets": names}).encode(), [("Content-Type", "application/json")])
        else:
            self.open(urllib.parse.unquote(path[len("/sockets/"):]))

    def site(self):
        """Answers with a file of the page, which comes from the site."""
        request = urllib.request.Request(self.server.site + self.path, headers={"User-Agent": "host"})
        try:
            try:
                got = urllib.request.build_opener(SameAddress).open(request, timeout=60)
            except urllib.error.HTTPError as error:  # an answer such as 404
                got = error
            with got:
                body = got.read()
        except (OSError, HTTPException) as error:
            return self.answer(502, f"{self.server.site} did not answer: {error}".encode())
        own = ("connection", "content-length", "date", "server", "transfer-encoding")
        self.answer(got.status, body, [one for one in got.headers.items() if one[0].lower() not in own])

    def open(self, name):
        """Makes this connection a WebSocket with the bytes of the socket `name`."""
        path, key = self.server.sockets().get(name), self.headers.get("Sec-WebSocket-Key")
        if self.headers.get("Origin", self.server.origin) != self.server.origin:  # a browser gives it the cookie too
            return self.answer(403)
        if not path and name != "computer":
            return self.answer(404, f"there is no socket {name}".encode())
        if self.headers.get("Upgrade", "").lower() != "websocket" or not key:
            return self.answer(426, b"this is a WebSocket", [("Upgrade", "websocket")])
        self.close_connection = True
        self.send_response(101)
        for header in ("Upgrade", "websocket"), ("Connection", "Upgrade"), ("Sec-WebSocket-Accept", WebSocket.accept(key)):
            self.send_header(*header)
        self.end_headers()
        page = WebSocket(self.rfile, self.wfile)
        if path:
            try:
                there = connect(path)
            except OSError:  # nothing listens there, which the page learns by the end
                return page.close()
        else:
            there, client = socket.socketpair()
            spawn(Machine(client).serve)
        carry(page, there)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.elsewhere():
            return
        if self.path != "/sign-in":
            return self.answer(404)
        try:
            given = json.loads(body)
            key, code = given["key"], str(given.get("code", ""))
            if not key or not isinstance(key, str):  # it would sign in everyone who sends none
                raise ValueError
        except (ValueError, KeyError, TypeError, AttributeError):
            return self.answer(400, b"the body is not a JSON object with a key")
        session = self.server.sign_in(key, code)
        if not session:
            return self.answer(403)
        self.answer(204, headers=[("Set-Cookie", f"{session}; Path=/; HttpOnly; SameSite=Strict")])

    def log_message(self, *_):
        pass


class Page(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 128  # how many connections can wait

    def __init__(self, port, site, paths):
        super().__init__(("127.0.0.1", port), Handler)
        self.port, self.site, self.paths = port, site.rstrip("/"), paths
        self.origin = "http://localhost" + ("" if port == 80 else f":{port}")  # a browser leaves out port 80
        config = os.environ.get("XDG_CONFIG_HOME", "")
        self.keys = (Path(config) if config.startswith("/") else Path.home() / ".config") / "cosmic" / "page-keys"
        self.code = secrets.token_urlsafe(16)  # with it, a new key can sign in
        self.turn = threading.Lock()
        self.sessions = set()  # the cookies of those that are signed in

    def sockets(self):
        """Returns the paths of the sockets by name. A folder has those that are in it now."""
        found = {}
        for path in self.paths:
            for one in Path(path).glob("*.sock") if os.path.isdir(path) else [Path(path)]:
                found[one.name[:-5] if one.name.endswith(".sock") else one.name] = str(one)
        return found

    def sign_in(self, key, code):
        """Returns the cookie of a new session, or None. A key needs the code only the first time."""
        hashed = hashlib.sha256(key.encode()).hexdigest()
        with self.turn:
            kept = self.keys.read_text().split() if self.keys.exists() else []
            if hashed not in kept:
                if not hmac.compare_digest(code.encode(), self.code.encode()):
                    return None
                self.keys.parent.mkdir(parents=True, exist_ok=True)
                new = self.keys.with_name(f"page-keys.{os.getpid()}")
                new.write_text("\n".join([*kept, hashed]))
                new.replace(self.keys)
        session = f"page-{self.port}={secrets.token_urlsafe(32)}"
        self.sessions.add(session)
        return session

    def handle_error(self, *_):
        if not isinstance(sys.exc_info()[1], ConnectionError):  # the page can close a connection
            super().handle_error(*_)


def main():
    parser = argparse.ArgumentParser(description="Gives a page with a cosmic machine, connected to Unix sockets of this computer.")
    parser.add_argument("--page", type=int, default=2676, metavar="PORT")  # COSM on the keys of a phone
    parser.add_argument("--site", default="https://use.cosmic.as", metavar="URL", help="the site that has the files of the page")
    parser.add_argument("--socket", action="append", default=[], metavar="PATH")
    given = parser.parse_args()
    page = Page(given.page, given.site, given.socket)
    sign_in = page.origin + "/sign-in"
    print(sign_in + ("" if page.keys.exists() else "#" + page.code))
    print(f"For a new app: {page.code}\nFor a new passkey: {sign_in}#{page.code}", flush=True)
    for one in signal.SIGTERM, signal.SIGHUP:
        if signal.getsignal(one) != signal.SIG_IGN:  # as nohup has it
            signal.signal(one, lambda *_: sys.exit())
    try:
        page.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        for one in signal.SIGINT, signal.SIGTERM, signal.SIGHUP:  # a second one must not stop this
            signal.signal(one, signal.SIG_IGN)
        for closing in [spawn(one.close) for one in list(Program.all)]:
            closing.join()


if __name__ == "__main__":
    main()
