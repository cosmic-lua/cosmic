"""Gives a page at http://cosmic.localhost:PORT with a cosmic machine in it, and connects that to the Unix sockets of this computer.

It needs only the standard library of Python 3.9 or later.

    python3 host.py             the page as published at https://use.cosmic.as, or at --site URL
    python3 host.py use         the page from the checkout ./use, which reloads as you edit it
    python3 host.py cosmic      the same, on the cosmic that is built from the checkout ./cosmic

    [--page PORT] [--socket PATH]... [--to PATH]...

The page of a checkout is at cosmic.localhost, a name that no other server of this computer shares its cookie and its passkey with.
The published page knows only localhost, so it is there, with another passkey and other files. Both names need no setup.
The checkouts are those of github.com/cosmic-lua/use and github.com/cosmic-lua/cosmic, beside this file.

The page gets only what is named here, each as /run/NAME.sock: the sockets of --socket, and each NAME.sock in the folder
`sockets` in STATE, such as those of programs.py beside this file, also one that comes later. It cannot run a command of its own
or open another socket of this computer. With --to, a program that listens at PATH gets them too, as this offers them there, and
again each time it starts.

This began as cosmic/doc/guides/host.py; host.md there describes the protocol, also that of --to. There is no socket `computer` here.
"""
import argparse, base64, contextlib, hashlib, hmac, json, os, re, secrets, signal, socket, subprocess, sys, threading, time
import urllib.error, urllib.parse, urllib.request
from http.client import HTTPException
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PIECE = 1 << 16  # the most bytes that are read at once, and the most of a sign-in
MESSAGE = 1 << 26  # the most bytes of a message from the page
STATE = Path.home() / ".local/state/cosmic-host"  # has the sockets folder
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")  # a name of a socket
HERE = Path(__file__).absolute().parent  # has the checkouts `use` and `cosmic`, also where this file is a link
SESSION = 12 * 3600  # how many seconds a sign-in lasts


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
            if len(message) + size > MESSAGE:
                self.send((1009).to_bytes(2, "big"), 8)  # too big
                raise ConnectionError("the message of the page is too big")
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


class Hub:
    """The sockets, by name: those of --socket, and each NAME.sock in the folders of --socket and in the sockets folder."""

    def __init__(self, paths):
        self.paths = paths

    def names(self):
        return sorted(sockets(self.paths))

    def knows(self, name):
        return name in sockets(self.paths)

    def reach(self, name):
        """Returns a socket with the bytes of `name`, or raises an OSError."""
        path = sockets(self.paths).get(name)
        if not path:
            raise FileNotFoundError(f"there is no socket {name}")
        return connect(path)


def id_of(value):
    """Returns the ID `value`, or None if it is not a string of 1 to 64 characters."""
    return value if isinstance(value, str) and 1 <= len(value) <= 64 else None


def private(folder):
    """Raises a PermissionError unless the folder belongs to this user and its group and others cannot write to it."""
    found = os.stat(folder)
    if found.st_uid != os.getuid() or found.st_mode & 0o022:
        raise PermissionError(f"{folder} is not private to this user")


def line(one):
    """Reads a line of JSON, a byte at a time, so that the bytes after it stay in the socket."""
    data = b""
    with contextlib.suppress(OSError, ValueError):
        while len(data) < PIECE and not data.endswith(b"\n"):
            byte = one.recv(1)
            if not byte:
                return None
            data += byte
        found = json.loads(data)
        return found if isinstance(found, dict) else None


def sockets(paths):
    """Returns the paths of the sockets of `paths` by name. A folder has those that are in it now."""
    found = {}
    for path in paths:
        if os.path.isdir(path):
            for one in Path(path).glob("*.sock"):
                if NAME.fullmatch(one.name[:-5]):
                    found[one.name[:-5]] = str(one)
        else:
            found[Path(path).name[:-5] if path.endswith(".sock") else Path(path).name] = path
    return found


def join(one, other):
    """Carries the bytes between two sockets. The end of one direction ends only that, and a broken connection ends both."""
    def copy(source, sink):
        try:
            for piece in iter(lambda: source.recv(PIECE), b""):
                sink.sendall(piece)
            sink.shutdown(socket.SHUT_WR)
        except OSError:
            hang_up(source), hang_up(sink)

    going = spawn(copy, one, other)
    copy(other, one)
    going.join()
    one.close(), other.close()


def offer(to, hub):
    """Offers the sockets of `hub` to the program that listens at the Unix socket `to`, and again each time it starts."""
    told = None
    while True:
        try:
            private(os.path.dirname(to))  # the listener gets every socket, so only this user may listen there
            control = connect(to)
        except PermissionError as error:
            if str(error) != told:
                told = str(error)
                print(f"{to} is not safe: {error}", file=sys.stderr, flush=True)
            time.sleep(1)
            continue
        except OSError:
            time.sleep(1)
            continue
        turn, stop = threading.Lock(), threading.Event()

        def tell(what):
            with turn:
                control.sendall(json.dumps(what).encode() + b"\n")

        def watch(names):  # a folder can have another socket
            while not stop.wait(1):
                if hub.names() != names:
                    names = hub.names()
                    with contextlib.suppress(OSError):
                        tell({"offers": names})
                        print(f"{to} has {', '.join(names) or 'no sockets'}.", file=sys.stderr, flush=True)

        with control, contextlib.suppress(OSError):
            names = hub.names()
            tell({"offers": names})
            print(f"{to} has {', '.join(names) or 'no sockets'}.", file=sys.stderr, flush=True)
            spawn(watch, names)
            try:
                while (asked := line(control)) is not None:
                    number = id_of(asked.get("open"))
                    if number is not None and isinstance(asked.get("name"), str):
                        spawn(opens, to, hub, number, asked["name"], tell)
            finally:
                stop.set()
        print(f"{to} ended.", file=sys.stderr, flush=True)
        time.sleep(1)


def opens(to, hub, number, name, tell):
    """Gives the program at `to` a new connection for its request `number`, with the bytes of `name`."""
    try:
        there = hub.reach(name)
    except OSError as error:
        with contextlib.suppress(OSError):
            tell({"refused": number, "error": str(error)})
        return
    try:
        private(os.path.dirname(to))
        given = connect(to)
        given.sendall(json.dumps({"opened": number}).encode() + b"\n")
        join(given, there)
    except OSError:
        there.close()


def spawn(does, *arguments):
    thread = threading.Thread(target=does, args=arguments, daemon=True)
    thread.start()
    return thread


SHORT = threading.Lock()  # held while this process is in another folder, to reach a socket with a long path


@contextlib.contextmanager
def short(path):
    """Gives `path` as a name that a socket takes: itself, or if it is too long, its name in its folder, which is then the folder of
    this process. The paths of this process are all absolute, so no other thread depends on its folder."""
    if len(os.fsencode(path)) < 100:
        yield path
        return
    with SHORT:
        here = os.getcwd()
        os.chdir(os.path.dirname(path))
        try:
            yield os.path.basename(path)
        finally:
            os.chdir(here)


def connect(path):
    there = socket.socket(socket.AF_UNIX)
    try:
        with short(path) as name:
            there.connect(name)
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
        if not self.path.startswith("/"):  # else the site could become another, as in https://use.cosmic.as@example.com
            return self.answer(400)
        if path != "/sockets" and not path.startswith("/sockets/"):
            self.site()
        elif not any(page.knows(one) for one in self.headers.get("Cookie", "").split("; ")):
            self.answer(401, f"Sign in at {page.origin}/sign-in".encode())
        elif path == "/sockets":
            self.answer(200, json.dumps({"sockets": page.hub.names()}).encode(), [("Content-Type", "application/json")])
        else:
            self.open(urllib.parse.unquote(path[len("/sockets/"):]))

    def site(self):
        """Answers with a file of the page, which comes from the site."""
        if "text/event-stream" in self.headers.get("Accept", ""):
            return self.events()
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

    def events(self):
        """Passes on the answer that does not end, with which the dev server tells the page about edits."""
        self.close_connection = True
        request = urllib.request.Request(self.server.site + self.path, headers={"User-Agent": "host", "Accept": "text/event-stream"})
        try:
            got = urllib.request.build_opener(SameAddress).open(request)
        except urllib.error.HTTPError as error:
            error.close()
            return self.answer(error.code)
        except (OSError, HTTPException):
            return  # without any answer the browser tries again, which it does not after a 502
        with got, contextlib.suppress(OSError, HTTPException):  # the page or the dev server may go away
            self.send_response(got.status)
            for header in ("Content-Type", got.headers.get("Content-Type", "")), ("Cache-Control", "no-store"), ("Connection", "close"):
                self.send_header(*header)
            self.end_headers()
            for piece in iter(lambda: got.read1(PIECE), b""):
                self.wfile.write(piece)

    def open(self, name):
        """Makes this connection a WebSocket with the bytes of the socket `name`."""
        key = self.headers.get("Sec-WebSocket-Key")
        if self.headers.get("Origin", self.server.origin) != self.server.origin:  # a browser gives it the cookie too
            return self.answer(403)
        if not self.server.hub.knows(name):
            return self.answer(404, f"there is no socket {name}".encode())
        if self.headers.get("Upgrade", "").lower() != "websocket" or not key:
            return self.answer(426, b"this is a WebSocket", [("Upgrade", "websocket")])
        self.close_connection = True
        self.send_response(101)
        for header in ("Upgrade", "websocket"), ("Connection", "Upgrade"), ("Sec-WebSocket-Accept", WebSocket.accept(key)):
            self.send_header(*header)
        self.end_headers()
        page = WebSocket(self.rfile, self.wfile)
        try:
            there = self.server.hub.reach(name)
        except OSError:  # nothing listens there, which the page learns by the end
            return page.close()
        carry(page, there)

    def do_POST(self):
        try:
            size = int(self.headers.get("Content-Length", 0))
        except ValueError:
            size = -1
        if not 0 <= size <= PIECE:  # a read of -1 bytes would wait until the connection ends
            self.close_connection = True
            return self.answer(413 if size > PIECE else 400)
        body = self.rfile.read(size)
        if self.elsewhere():
            return
        if self.path != "/sign-in":
            return self.answer(404)
        if self.headers.get("Origin", self.server.origin) != self.server.origin:  # an app can leave it out
            return self.answer(403)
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
        self.answer(204, headers=[("Set-Cookie", f"{session}; Path=/; Max-Age={SESSION}; HttpOnly; SameSite=Strict")])

    def log_message(self, *_):
        pass


class Page(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 128  # how many connections can wait

    def __init__(self, port, site, hub, name):
        super().__init__(("127.0.0.1", port), Handler)
        self.port, self.site, self.hub = port, site.rstrip("/"), hub
        self.origin = f"http://{name}" + ("" if port == 80 else f":{port}")  # a browser leaves out port 80
        config = os.environ.get("XDG_CONFIG_HOME", "")
        self.keys = (Path(config) if config.startswith("/") else Path.home() / ".config") / "cosmic" / "page-keys"
        if self.keys.exists():
            self.keys.chmod(0o600)
        self.code = secrets.token_urlsafe(16)  # with it, one new key can sign in
        self.turn = threading.Lock()
        self.sessions = {}  # the cookies of those that are signed in, and when each ends

    def knows(self, session):
        return self.sessions.get(session, 0) > time.time()

    def sign_in(self, key, code):
        """Returns the cookie of a new session, or None. A key needs the code only the first time, and the code is for one key."""
        hashed = hashlib.sha256(key.encode()).hexdigest()
        with self.turn:
            kept = self.keys.read_text().split() if self.keys.exists() else []
            if hashed not in kept:
                if not self.code or not hmac.compare_digest(code.encode(), self.code.encode()):
                    return None
                self.keys.parent.mkdir(parents=True, exist_ok=True)
                new = self.keys.with_name(f"page-keys.{os.getpid()}")
                new.unlink(missing_ok=True)
                with open(os.open(new, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as file:
                    file.write("\n".join([*kept, hashed]))
                new.replace(self.keys)
                self.code = None
                print("A new passkey signed in. To add another one, start this again.", flush=True)
        session = f"page-{self.port}={secrets.token_urlsafe(32)}"
        now = time.time()
        self.sessions = {**{one: end for one, end in self.sessions.items() if end > now}, session: now + SESSION}
        return session

    def handle_error(self, *_):
        if not isinstance(sys.exc_info()[1], ConnectionError):  # the page can close a connection
            super().handle_error(*_)


@contextlib.contextmanager
def dev_server(checkout):
    """Runs the dev server of ./use, on the cosmic of ./cosmic if `checkout` is that. Gives its address once it answers."""
    for name in {"use", checkout}:
        if not (HERE / name).is_dir():
            sys.exit(f"there is no {HERE / name}: git clone https://github.com/cosmic-lua/{name} '{HERE / name}'")
    env = {name: value for name, value in os.environ.items() if name != "COSMIC_TOOL"}
    if checkout == "cosmic":
        print("building ./cosmic, which takes minutes the first time", flush=True)
        if subprocess.run(["bin/zig", "build", "boot", "-Dboot-cores=all"], cwd=HERE / "cosmic").returncode:
            sys.exit("./cosmic does not build")
        env["COSMIC_TOOL"] = str(HERE / "cosmic/bin/cosmic")
    with socket.socket() as one:  # the system chooses a port that is free
        one.bind(("127.0.0.1", 0))
        port = one.getsockname()[1]
    stopping = threading.Event()
    dev = subprocess.Popen(["bin/cosmic", "cmd/dev", str(port)], cwd=HERE / "use", env=env, stdin=subprocess.DEVNULL)

    def watch():
        dev.wait()
        if stopping.is_set():
            return
        print("the dev server ended, so this ends too", file=sys.stderr, flush=True)
        os.kill(os.getpid(), signal.SIGTERM)

    try:
        while True:
            if dev.poll() is not None:
                sys.exit(f"the dev server did not start: status {dev.returncode}")
            with contextlib.suppress(OSError):
                socket.create_connection(("127.0.0.1", port), timeout=1).close()
                break
            time.sleep(0.1)
        spawn(watch)
        yield f"http://127.0.0.1:{port}"
    finally:
        stopping.set()
        with contextlib.suppress(OSError):
            dev.terminate()
        try:
            dev.wait(5)
        except subprocess.TimeoutExpired:
            dev.kill()


def main():
    parser = argparse.ArgumentParser(description="Gives a page with a cosmic machine, connected to the sockets and programs of this computer that you name.")
    parser.add_argument("checkout", nargs="?", choices=["use", "cosmic"], help="serve ./use, on its pinned cosmic or on that of ./cosmic")
    parser.add_argument("--page", type=int, default=2676, metavar="PORT")  # COSM on the keys of a phone
    parser.add_argument("--site", default="https://use.cosmic.as", metavar="URL", help="the site that has the files of the page, without a checkout")
    parser.add_argument("--socket", action="append", default=[], metavar="PATH")
    parser.add_argument("--to", action="append", default=[], metavar="PATH", help="also offer the sockets to the program that listens there")
    given = parser.parse_args()
    # Absolute, so that no path changes its meaning while `short` is in another folder.
    given.socket, given.to = [os.path.abspath(one) for one in given.socket], [os.path.abspath(one) for one in given.to]
    for one in signal.SIGTERM, signal.SIGHUP:
        if signal.getsignal(one) != signal.SIG_IGN:  # as nohup has it
            signal.signal(one, lambda *_: sys.exit())
    try:
        (STATE / "sockets").mkdir(mode=0o700, parents=True, exist_ok=True)
        private(STATE / "sockets")
    except OSError as error:
        sys.exit(f"host.py: the sockets folder: {error}")
    hub = Hub([*given.socket, str(STATE / "sockets")])
    page = Page(given.page, given.site, hub, "cosmic.localhost" if given.checkout else "localhost")
    for to in given.to:
        spawn(offer, to, hub)
    try:
        with dev_server(given.checkout) if given.checkout else contextlib.nullcontext(page.site) as page.site:
            serve(page)
    except KeyboardInterrupt:
        pass


def serve(page):
    sign_in = page.origin + "/sign-in"
    print(sign_in + ("" if page.keys.exists() else "#" + page.code))
    print(f"For a new app: {page.code}\nFor a new passkey: {sign_in}#{page.code}", flush=True)
    # A program at a socket of the page learns that the page is gone by the end of its connection, also when this ends.
    with contextlib.suppress(KeyboardInterrupt):
        page.serve_forever()


if __name__ == "__main__":
    main()
