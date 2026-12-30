"""Offers programs of this computer as sockets at the socket host.sock of a host of the page, such as host.py beside this file or
`cosmic machine --page`. The page then has each program as /run/NAME.sock. Each connection there starts the program, and the program
ends with the connection. host.md beside this file describes the lines at host.sock.

It needs only the standard library of Python 3.9 or later.

    python3 programs.py [--host PATH]

PROGRAMS has Claude Code without its tools, as the socket `claude`, for the agent of the page (cosmic agent --model claude/opus).
A program that this computer does not have is not offered. This connects again each time the host starts.
"""

import argparse, atexit, contextlib, json, os, shutil, signal, socket, subprocess, sys, threading, time
from pathlib import Path

PIECE = 1 << 16  # the most bytes that are read at once, and the most of a line at host.sock
MESSAGE = 1 << 26  # the most bytes of a line to a program with templates
STATE = Path.home() / ".local/state/cosmic-host"  # has host.sock, and a folder for each program
GRACE = 2  # how many seconds a program has to end once its client is gone
WATCH = 0.2  # how many seconds pass between two looks at whether the client is gone

TEXT = {"type": "text", "text": str}
IMAGE = {"type": "image", "source": {"type": "base64", "media_type": str, "data": str}}

# The programs that the page can use, each as the socket /run/NAME.sock there: the command, the options that a client can add to it, and
# the templates of the JSON lines that a client can send (`fitted`), or None for any bytes.
# The programs that this offers, each as a socket with its name: the command, the options that a client can add to it, and the templates
# of the JSON lines that a client can send (`fitted`), or None for any bytes.
PROGRAMS = {
    # Claude Code without its tools, and without the settings, hooks and MCP servers of this computer. Its `machine` is the client.
    # Other lines than these could change its settings or add MCP servers, and so start programs here.
    "claude": (["claude", "-p", "--input-format=stream-json", "--output-format=stream-json", "--verbose", "--include-partial-messages",
                "--restricted", "--tools=", "--disable-slash-commands", "--setting-sources=", "--strict-mcp-config",
                '--mcp-config={"mcpServers":{"machine":{"type":"sdk","name":"machine"}}}', "--allowedTools=mcp__machine__*",
                '--settings={"permissions":{"deny":["Read"]},"env":{"MCP_TOOL_TIMEOUT":"100000000"}}'],  # else `@/path` gives a file
               ["--model", "--effort", "--resume", "--resume-session-at"],
               [{"type": "control_request", "request_id": str,
                 "request": {"subtype": "initialize", "sdkMcpServers": ["machine"], "systemPrompt": str}},
                {"type": "user", "message": {"role": "user", "content": [
                    TEXT, IMAGE, {"type": "tool_result", "tool_use_id": str, "content": (str, [TEXT, IMAGE]), "is_error?": bool}]}},
                {"type": "control_response", "response": {"subtype": "success", "request_id": str, "response": {
                    "mcp_response": {"jsonrpc": "2.0", "id": (int, str), "result": dict}}}}]),
}


def fitted(template, value):
    """Returns the parts of `value` that `template` has. Raises a ValueError if it does not fit.

    A type stands for any value of it, a tuple for one of its templates, a list for a list whose items each fit one of its
    templates, and a dict for one with these keys, of which those with `?` can be missing. All else stands for itself.
    """
    if isinstance(template, type):
        if type(value) is template:
            return value
    elif isinstance(template, tuple):
        for one in template:
            with contextlib.suppress(ValueError):
                return fitted(one, value)
    elif isinstance(template, list):
        if type(value) is list:
            return [fitted(tuple(template), one) for one in value]
    elif isinstance(template, dict):
        if type(value) is dict and all(key in value or key.endswith("?") for key in template):
            return {key.rstrip("?"): fitted(one, value[key.rstrip("?")]) for key, one in template.items() if key.rstrip("?") in value}
    elif type(value) is type(template) and value == template:
        return value
    raise ValueError("it fits no template")


class Program:
    """A program of PROGRAMS, which each connection to its socket starts, and which ends with that connection.

    The client first sends a line with a JSON list of arguments. Those of the form --option=value whose option it can add go to the
    program. After that, the bytes are those of the standard input and output. With templates, a line of input that fits none ends
    the program. If the program fails, the end of its standard error, or what was wrong with the line, comes as a last line.
    """

    all = set()  # those that run, which end with this process

    def __init__(self, name, there):
        self.name, self.there, self.process, self.closed, self.turn = name, there, None, False, threading.Lock()
        self.refused = b""  # why a line of input ended the program

    def serve(self):
        try:
            self.carry()
        finally:
            self.close()

    def carry(self):
        with self.there, self.there.makefile("rb") as lines, contextlib.suppress(OSError):
            try:
                arguments = json.loads(lines.readline(PIECE))
                if not isinstance(arguments, list) or not all(isinstance(one, str) for one in arguments):
                    raise ValueError("the first line is not a JSON list of arguments")
                self.start(arguments)
            except (OSError, ValueError) as error:  # such as a command that is not there
                self.there.sendall(f"{self.name} did not start: {error}\n".encode())
                return hang_up(self.there)
            said = []
            hearing = [spawn(self.feed, lines), spawn(self.hear, said), spawn(self.watch)]
            for piece in iter(lambda: self.process.stdout.read1(PIECE), b""):
                self.there.sendall(piece)
            status = self.ended(block=True)
            hearing[1].join()
            why = self.refused or b" ".join(b"".join(said).split())
            if (status or self.refused) and why:
                self.there.sendall(b"\n" + why + b"\n")  # the output may have ended within a line
            hang_up(self.there)

    def start(self, arguments):
        command, options, _ = PROGRAMS[self.name]
        added = [one for one in arguments if "=" in one and one.split("=")[0] in options]
        folder = STATE / self.name  # an empty one, always the same, because a program can keep things by its folder
        folder.mkdir(parents=True, exist_ok=True)
        with self.turn:
            if self.closed:
                raise OSError("the client is gone")
            self.process = subprocess.Popen(
                [*command, *added], cwd=folder, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                start_new_session=True)  # so that a signal also reaches the programs that this one started
            Program.all.add(self)

    def feed(self, lines):
        with contextlib.suppress(OSError, ValueError), self.process.stdin as stdin:  # either end may be gone
            templates = PROGRAMS[self.name][2]
            for piece in iter(lambda: lines.readline(MESSAGE + 1) if templates else lines.read1(PIECE), b""):
                if templates:
                    try:
                        if len(piece) > MESSAGE:
                            raise ValueError("the line is too long")
                        # The program gets a line made anew, so it reads just what was looked at here.
                        piece = json.dumps(fitted(tuple(templates), json.loads(piece))).encode() + b"\n"
                    except (ValueError, RecursionError):
                        self.refused = f"the host does not pass on such a line to {self.name}".encode()
                        print(f"{self.refused.decode()}: {piece[:200]!r}", file=sys.stderr, flush=True)
                        self.signal(signal.SIGTERM)
                        return
                stdin.write(piece)
                stdin.flush()

    def watch(self):
        """Ends the program once the other end of its connection is gone, also while the program writes nothing. An end of
        the input alone leaves the program to finish. A write of no bytes fails only once the other end has closed."""
        while self.ended() is None:
            time.sleep(WATCH)
            try:
                self.there.send(b"")
            except OSError:
                return self.close()

    def hear(self, said):
        for piece in iter(lambda: self.process.stderr.read1(PIECE), b""):
            said[:] = [b"".join([*said, piece])[-4096:]]

    def ended(self, block=False):
        """Returns the status of the program once it has ended, else None. Where Python has os.waitid, the program stays
        unreaped until close reaps it. So no other group can take the number of its group before close sends the last signal.
        """
        if hasattr(os, "waitid"):  # not in Python on macOS before 3.13
            with contextlib.suppress(ChildProcessError):  # close reaped it already
                got = os.waitid(os.P_PID, self.process.pid, os.WEXITED | os.WNOWAIT | (0 if block else os.WNOHANG))
                return got and (got.si_status if got.si_code == os.CLD_EXITED else -got.si_status)
        return self.process.wait() if block else self.process.poll()

    def signal(self, number):
        """Sends a signal to the program and what it started. Returns False if all have ended."""
        try:
            os.killpg(self.process.pid, number)
        except OSError:
            return False
        return True

    def close(self):
        with self.turn:
            if self.closed:
                return
            self.closed = True
        if not self.process:
            return
        self.signal(signal.SIGTERM)
        until = time.monotonic() + GRACE
        while self.ended() is None and time.monotonic() < until:
            time.sleep(0.02)
        self.signal(signal.SIGKILL)
        self.process.wait()
        Program.all.discard(self)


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




def id_of(value):
    """Returns the ID `value`, or None if it is not a string of 1 to 64 characters."""
    return value if isinstance(value, str) and 1 <= len(value) <= 64 else None


def offer(host):
    """Offers the programs at the Unix socket `host`, and again each time the host starts."""
    names = sorted(name for name, one in PROGRAMS.items() if shutil.which(one[0][0]))
    while True:
        try:
            control = connect(host)
        except OSError:
            time.sleep(1)
            continue
        with control, contextlib.suppress(OSError):
            control.sendall(json.dumps({"offers": names}).encode() + b"\n")
            print(f"{host} has {', '.join(names) or 'no programs'}.", flush=True)
            while (asked := line(control)) is not None:
                number = id_of(asked.get("open"))
                if number is not None and asked.get("name") in names:
                    spawn(opens, host, number, asked["name"])
                elif number is not None:
                    control.sendall(json.dumps({"refused": number, "error": f"no program {asked.get('name')}"}).encode() + b"\n")
        print(f"{host} ended.", flush=True)
        time.sleep(1)


def opens(host, number, name):
    """Gives the host a new connection for its request `number`, and starts the program `name` there."""
    with contextlib.suppress(OSError):
        there = connect(host)
        there.sendall(json.dumps({"opened": number}).encode() + b"\n")
        Program(name, there).serve()


def main():
    parser = argparse.ArgumentParser(description="Offers programs of this computer at the socket of a host of the page.")
    parser.add_argument("--host", default=str(STATE / "host.sock"), metavar="PATH", help="the socket of the host")
    given = parser.parse_args()
    given.host = os.path.abspath(given.host)
    for one in signal.SIGTERM, signal.SIGHUP:
        if signal.getsignal(one) != signal.SIG_IGN:  # as nohup has it
            signal.signal(one, lambda *_: sys.exit())
    atexit.register(lambda: [closing.join() for closing in [spawn(one.close) for one in list(Program.all)]])
    try:
        offer(given.host)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
