# claude code in the page

The page at https://use.cosmic.as has a machine that runs cosmic
programs, and windows for agents. This guide gives a small Python server,
a bridge, that lets the Claude Code of your computer be the agent in such
a window. The agent then uses the sign-in and the plan of Claude Code,
and has tools for the machine in the page only. Your computer needs
Python 3.9 or later and Claude Code, but no cosmic.

Copy the program at the end of this guide to `bridge.py` and run it:

```text
$ python3 bridge.py
http://localhost:8100/sign-in#EXAMPLE-CODE
```

Open that address, create a passkey, and the page opens. Type `Claude`
in the tag of a window and press Enter. Each window of this kind has its
own conversation, and you can open several.

If the page does not load because of `CERTIFICATE_VERIFY_FAILED`, your
Python has no root certificates. On a Mac with the Python of python.org,
run `Install Certificates.command` from its folder in Applications.

## what the bridge does

The bridge has three jobs.

- **It gives the page.** It fetches each file from use.cosmic.as and
  passes it on, so that the page and the bridge have one address. The
  parts of cosmic that the page needs are among these files.
- **It starts a process of Claude Code for each turn of an agent.** The
  process reads and writes one JSON object on each line. The bridge
  passes these lines on, and checks only the kind of those that the page
  sends.
- **It checks who asks.** Any page in your browser can send a request to
  a port of your computer, so the bridge answers only its own page,
  after a sign-in.

The page does the rest. It sends the words of the person, shows the
answer, and runs the tools. Claude Code calls the tools by MCP, and a
server of type `sdk` in `--mcp-config` puts the MCP messages on the same
lines. So the bridge needs no second connection.

## the requests

- `POST /sign-in` with `{"key": ..., "code": ...}` signs in. The answer
  is 204 with a cookie, or 403.
- `POST /agents` starts a process and answers with `{"id": "1"}`. The
  body can name `model`, `effort`, `resume` (the conversation to
  continue) and `system` (the system prompt).
- `POST /agents/1` writes its body, one line, to the process. The answer
  is 400 for a line that the bridge does not pass on.
- `GET /agents?1=12&2=0` returns the lines of agent 1 after line 12, and
  all lines of agent 2, as
  `{"1": {"lines": [...], "ended": false}, ...}`. If there are none, the
  answer waits for up to 20 seconds. The bridge can then forget the first
  12 lines of agent 1. One request asks for all agents, because a browser
  opens only six connections to a server.
- `DELETE /agents/1` ends the process.

All requests for `/agents` need the cookie and the header
`Sec-Fetch-Site: same-origin`, which the browser sends for the page. The
answer without them is 401. Every other GET is for a file of the page.

## what the agent can do

`--tools=` turns off the tools of Claude Code for files, commands and
the web, and `--strict-mcp-config` leaves out the MCP servers of your
settings. `--disable-slash-commands` turns off its own commands, because
`/config` in a message would change your settings. A message can still
name a file of your computer as `@/path`, and the denied `Read` keeps
Claude Code from reading it. The page can set only the four options in
`OPTIONS`, so it cannot turn the tools on again. `resume` must be an id,
because Claude Code would also take the path of a file.

Claude Code also accepts lines that add an MCP server, and such a server
is a program that starts on your computer. So the bridge passes on only
three kinds of line: the words of a person (`user`), the answers of the
tools (`control_response`) and the interrupt.

`--setting-sources=user` keeps your own settings, because they can hold
how Claude Code signs in. The hooks in them run too, and Claude Code
reads your `~/.claude/CLAUDE.md`.

## the sign-in

The first start prints a code. The first page that sends this code
chooses the passkey. The page gets a key from the passkey, derives
another one for the bridge, and sends that. The bridge stores its hash in
`~/.use-bridge/key` and accepts no other key. To choose a new passkey,
delete that file and start the bridge again. The sessions are in memory,
so you sign in again after each start.

## the program

```text
"""Joins the page of https://use.cosmic.as to the Claude Code of this computer: python3 bridge.py [PORT] [SITE]"""
import hashlib, hmac, itertools, json, secrets, subprocess, sys, threading, time, urllib.error, urllib.parse, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8100
SITE = sys.argv[2] if len(sys.argv) > 2 else "https://use.cosmic.as"
ORIGIN = f"http://localhost:{PORT}"
KEY = Path.home() / ".use-bridge" / "key"  # the hash of the key that the passkey gives
WORK = Path.home() / ".use-bridge" / "work"  # the empty folder that Claude Code runs in
CODE = secrets.token_urlsafe(16)  # lets the first sign-in choose the passkey
MACHINE = {"mcpServers": {"machine": {"type": "sdk", "name": "machine"}}}
CLAUDE = ["claude", "-p", "--input-format=stream-json", "--output-format=stream-json", "--verbose",
          "--include-partial-messages", "--setting-sources=user", "--tools=", "--disable-slash-commands", "--strict-mcp-config",
          "--allowedTools=mcp__machine__*", '--settings={"permissions": {"deny": ["Read"]}}',
          f"--mcp-config={json.dumps(MACHINE)}"]
OPTIONS = {"model": "model", "effort": "effort", "resume": "resume", "system": "system-prompt"}
agents, numbers, sessions, news = {}, itertools.count(1), set(), threading.Condition()


class Agent:
    """One process of Claude Code, and the lines that the page has not seen. `before` is the number of lines before them."""

    def __init__(self, options):
        if options.get("resume", "").strip("0123456789abcdef-"):  # Claude Code would also take the path of a file
            options["resume"] = ""
        words = [f"--{name}={options[field]}" for field, name in OPTIONS.items() if options.get(field)]
        self.lines, self.before, self.ended, self.asked = [], 0, False, time.monotonic()
        self.process = subprocess.Popen(CLAUDE + words, stdin=subprocess.PIPE, stdout=subprocess.PIPE, cwd=WORK)
        threading.Thread(target=self.read, daemon=True).start()
        self.control("start", {"subtype": "initialize", "sdkMcpServers": ["machine"]})

    def read(self):
        for line in self.process.stdout:
            with news:
                self.lines.append(line.decode())
                news.notify_all()
        self.process.wait()
        with news:
            self.ended = True
            news.notify_all()

    def write(self, line):
        self.process.stdin.write(json.dumps(line).encode() + b"\n")
        self.process.stdin.flush()

    def control(self, id, request):
        self.write({"type": "control_request", "request_id": id, "request": request})

    def pass_on(self, line):
        """Writes a line of the page. Other lines than these can start a program on this computer."""
        if line["type"] == "user":
            self.write({"type": "user", "message": line["message"]})
        elif line["type"] == "control_response":
            self.write({"type": "control_response", "response": line["response"]})
        elif line["type"] == "control_request" and line["request"]["subtype"] == "interrupt":
            self.control("stop", {"subtype": "interrupt"})
        else:
            raise ValueError


def lines_after(seen):
    """Returns the lines of each agent in `seen` after the number there. Waits for them, for 20 seconds at most."""
    def found():
        gone = {"lines": [], "ended": True}
        return {id: {"lines": agents[id].lines[:], "ended": agents[id].ended} if id in agents else gone for id in seen}

    with news:
        for id, number in seen.items():
            if id in agents:
                agents[id].asked = time.monotonic()
                del agents[id].lines[:max(number - agents[id].before, 0)]
                agents[id].before = max(number, agents[id].before)
        news.wait_for(lambda: not seen or any(one["lines"] or one["ended"] for one in found().values()), 20)
        return found()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def answer(self, status, body=b"", headers=()):
        self.send_response(status)
        for name, value in [*headers, ("Content-Length", str(len(body)))]:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def json(self, value):
        self.answer(200, json.dumps(value).encode(), [("Content-Type", "application/json")])

    def signed_in(self):
        cookies = self.headers.get("Cookie", "").split("; ")
        own = self.headers.get("Sec-Fetch-Site") == "same-origin"  # not a page of another port of localhost
        if own and any(f"bridge-{PORT}={one}" in cookies for one in sessions):
            return True
        self.answer(401, f"Sign in at {ORIGIN}/sign-in".encode())

    def do_GET(self):
        path, _, query = self.path.partition("?")
        if self.headers.get("Host") != f"localhost:{PORT}":
            self.answer(302, headers=[("Location", ORIGIN + "/")])
        elif path != "/agents":
            self.site()
        elif self.signed_in():
            self.json(lines_after({id: int(number) for id, number in urllib.parse.parse_qsl(query)}))

    def site(self):
        request = urllib.request.Request(SITE + self.path, headers={"User-Agent": "use-bridge"})
        try:
            got = urllib.request.urlopen(request, timeout=60)
        except urllib.error.HTTPError as error:
            got = error
        except OSError as error:
            return self.answer(502, f"{SITE} did not answer: {error}".encode())
        own = ("connection", "content-length", "date", "server", "transfer-encoding")
        self.answer(got.status, got.read(), [one for one in got.headers.items() if one[0].lower() not in own])

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.path == "/sign-in":
            return self.sign_in(**json.loads(body))
        if not self.signed_in():
            return
        try:
            if self.path == "/agents":
                for id, agent in list(agents.items()):
                    if time.monotonic() - agent.asked > 3600:  # its page closed long ago
                        agents.pop(id).process.terminate()
                id = str(next(numbers))
                try:
                    agents[id] = Agent(json.loads(body))
                except OSError as error:
                    return self.answer(500, f"Claude Code did not start: {error}".encode())
                return self.json({"id": id})
            agent = agents.get(self.path.removeprefix("/agents/"))
            if agent:
                agent.pass_on(json.loads(body))
                return self.answer(204)
        except OSError:
            pass
        except (ValueError, KeyError, TypeError):
            return self.answer(400, b"the bridge does not pass on such a line")
        self.answer(404, b"Claude Code ended. The terminal of the bridge shows why")

    def do_DELETE(self):
        if self.signed_in():
            agent = agents.pop(self.path.removeprefix("/agents/"), None)
            if agent:
                agent.process.terminate()
            self.answer(204)

    def sign_in(self, key, code):
        hashed = hashlib.sha256(key.encode()).hexdigest()
        if not KEY.exists() and hmac.compare_digest(code.encode(), CODE.encode()):
            KEY.write_text(hashed)
        if not KEY.exists() or not hmac.compare_digest(KEY.read_text(), hashed):
            return self.answer(403)
        session = secrets.token_urlsafe(32)
        sessions.add(session)
        self.answer(204, headers=[("Set-Cookie", f"bridge-{PORT}={session}; HttpOnly; SameSite=Strict; Path=/")])

    def log_message(self, *args):
        pass


class Server(ThreadingHTTPServer):
    def handle_error(self, *args):
        if not isinstance(sys.exc_info()[1], ConnectionError):  # the page can close a connection, and then asks again
            super().handle_error(*args)


WORK.mkdir(parents=True, exist_ok=True)
server = Server(("127.0.0.1", PORT), Handler)
print(f"{ORIGIN}/sign-in" + ("" if KEY.exists() else f"#{CODE}"), flush=True)
server.serve_forever()
```

To use another way to start Claude Code, such as a wrapper, change
`CLAUDE`. To change the port, give it as the first argument. The second
argument is the address of another copy of the page.
