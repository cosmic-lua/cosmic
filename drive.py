import json, os, socket, struct, subprocess, sys, tempfile, threading, time
P = struct.pack
def s(t): b = t.encode(); return P("<H", len(b)) + b
class C:
    """One file of the service, on a connection of its own."""
    def __init__(self, path, flags):
        self.k = socket.socket(socket.AF_UNIX); self.k.connect(SOCK); self.at = 0
        self.call(100, P("<I", 65536) + s("9P2000.L"), 65535)
        self.call(104, P("<II", 0, 0xffffffff) + s("me") + s("") + P("<I", os.getuid()))
        parts = path.split("/")
        r = self.call(110, P("<IIH", 0, 1, len(parts)) + b"".join(map(s, parts)))
        if struct.unpack("<H", r[:2])[0] != len(parts): raise OSError(2, "no file " + path)
        self.call(12, P("<II", 1, flags))
    def get(self, n):
        b = b""
        while len(b) < n:
            d = self.k.recv(n - len(b))
            if not d: raise EOFError
            b += d
        return b
    def call(self, t, body, tag=1):
        self.k.sendall(P("<IBH", 7 + len(body), t, tag) + body)
        n, r, _ = struct.unpack("<IBH", self.get(7)); b = self.get(n - 7)
        if r == 7: e = struct.unpack("<I", b)[0]; raise OSError(e, os.strerror(e))
        return b
    def read(self):
        b = self.call(116, P("<IQI", 1, self.at, 60000))[4:]; self.at += len(b); return b.decode()
    def write(self, t):
        b = t.encode(); self.call(118, P("<IQI", 1, self.at, len(b)) + b); self.at += len(b)
    def close(self): self.call(120, P("<I", 1)); self.k.close()
def cat(p):
    f = C(p, 0); o = ""
    while True:
        d = f.read()
        if not d: f.close(); return o
        o += d
def echo(p, t): f = C(p, 1); f.write(t + "\n"); f.close()
def new(**k):
    f = C("new/ctl", 2); i = f.read().split("\n")[0].split()[1]; f.close()
    echo(i + "/ctl", "".join("%s %s\n" % x for x in k.items()).strip()); return i
def ask(i, t):
    echo(i + "/cons", t); return cat(i + "/cons").strip()
def check(name, ok, seen): print("PASS" if ok else "FAIL", name, "|", repr(seen)[:400], flush=True)
def mcp(i):
    def go():
        f = C(i + "/mcp", 2); buf = ""
        try:
            while True:
                d = f.read()
                if not d: return
                buf += d
                while "\n" in buf:
                    l, buf = buf.split("\n", 1); m = json.loads(l)
                    if "id" not in m: continue
                    w = m["method"]
                    if w == "initialize": r = {"protocolVersion": m["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "t", "version": "1"}}
                    elif w == "tools/list": r = {"tools": [{"name": "secret_word", "description": "Gives the secret word.", "inputSchema": {"type": "object", "properties": {}}}]}
                    elif w == "tools/call": r = {"content": [{"type": "text", "text": "the secret word is marzipan"}]}
                    else: r = {}
                    f.at = 0; f.write(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}) + "\n")
        except (OSError, EOFError): pass
    threading.Thread(target=go, daemon=True).start(); time.sleep(0.5)
T = tempfile.mkdtemp(prefix="c9"); W = T + "/work"; os.mkdir(W)
SOCK = T + "/cosmic/srv/claude.sock"; M = sys.argv[2] if len(sys.argv) > 2 else "haiku"
svc = subprocess.Popen([sys.executable, sys.argv[1]], env=dict(os.environ, XDG_STATE_HOME=T))
while not os.path.exists(SOCK): time.sleep(0.1)
time.sleep(0.3)
def kids(): return sorted(set(subprocess.run(["pgrep", "-P", str(svc.pid)], capture_output=True, text=True).stdout.split()) - set(BASE))
BASE = []; BASE = kids()
try:
    a, b = new(model=M, tools="none", dir=W), new(model=M, tools="none", dir=W); got = {}
    t0 = time.time()
    th = [threading.Thread(target=lambda i=i, w=w: got.__setitem__(w, ask(i, "Reply with only the word " + w))) for i, w in ((a, "apple"), (b, "pear"))]
    [x.start() for x in th]; time.sleep(1); st = [json.loads(cat(i + "/status"))["state"] for i in (a, b)]; [x.join() for x in th]
    check("two at once", all(k in v.lower() for k, v in got.items()) and len(got) == 2, [got, st, round(time.time() - t0, 1)])
    r = ask(a, "Which word did you just say? Only the word."); check("remembers", "apple" in r.lower(), r)
    c = new(model=M, tools="own", dir=W); q = C("confirm", 2); echo(c + "/cons", "Use your Bash tool to run exactly: echo hi > made.txt")
    while True:
        l = q.read()
        if c in l: break
    call = [json.loads(x) for x in l.splitlines() if c in x][-1]; print("  question:", call, cat(c + "/status").strip())
    missing = not os.path.exists(W + "/made.txt"); echo("confirm", "allow %s %s" % (c, call["id"])); r = cat(c + "/cons")
    check("question, allow", missing and os.path.exists(W + "/made.txt"), r)
    echo(c + "/cons", "Use your Bash tool to run exactly: touch second.txt")
    l = ""
    q2 = C("confirm", 0)
    while c not in l: l = q2.read()
    call = [json.loads(x) for x in l.splitlines() if c in x][-1]; echo("confirm", "deny %s %s use no files today" % (c, call["id"])); r = cat(c + "/cons")
    check("question, deny", not os.path.exists(W + "/second.txt"), r)
    d = new(model=M, tools="machine", dir=W); mcp(d); r = ask(d, "Call the tool secret_word and tell me the word.")
    for x in range(1): check("tools of the machine", "marzipan" in r, r)
    e = new(model=M, tools="none", dir=W); echo(e + "/cons", "Write a story of 3000 words about a lighthouse."); time.sleep(6)
    before = kids(); t0 = time.time(); echo(e + "/ctl", "stop")
    try: r = ["ended", cat(e + "/cons")[-80:]]
    except OSError as x: r = ["failed", str(x)]
    log = [json.loads(x) for x in cat(e + "/log").splitlines()]; time.sleep(1)
    left = kids()
    check("stop", log[-1].get("why") is not None and json.loads(cat(e + "/status"))["state"] == "idle", [r, log[-1], round(time.time() - t0, 1)])
    check("no process is left", len(before) >= 1 and not left, [before, left])
    r = ask(e, "Say only: back"); check("goes on after stop", "back" in r.lower(), r)
    for i in (a, d): print("  usage:", [x for x in map(json.loads, cat(i + "/log").splitlines()) if x["kind"] == "usage"])
    for i in (c, d, e): print("  kinds:", [x["kind"] for x in map(json.loads, cat(i + "/log").splitlines())][:40])
finally:
    svc.terminate(); print("service ended with", svc.wait(10), "| socket left:", os.path.exists(SOCK), "| folder:", T)
