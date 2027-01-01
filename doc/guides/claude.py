"""Serves the Claude Code of this computer as files, at a Unix socket and nowhere else.

It needs only the standard library of Python 3.9 or later, and no cosmic here:

    python3 claude.py

Each conversation is a folder, and each has a Claude Code of its own, so many can work at the same time. The files and their
rules are those of cosmic's own service `claude`, cosmic.agent.claude_code.srv: the file README at the top says what each is
(`README` below). The socket and the database with the conversations are in the same places too. claude.md says how another
computer gets the files by ssh.
"""
import argparse, asyncio, base64, contextlib, datetime, errno, functools, hashlib, json, os, re, secrets, shutil, signal, socket, sqlite3, struct
import sys, time, urllib.parse
from pathlib import Path

GRACE = 2  # how many seconds a Claude Code has to end after a signal
TAIL = 4096  # how much of its standard error is kept, in bytes
MOST_IMAGE = 5 * 1024 * 1024 * 3 // 4  # the API takes 5 MiB of base64
STOPPED, ENDED, DELETED = "stopped", "the service ended", "the conversation was deleted"


class Refused(Exception):
    """A call that fails, with the words for the one who made it, and the errno if it has one."""

    def __init__(self, words, number=0):
        super().__init__(words)
        self.number = number


def refused(number):
    # The protocol has Linux's numbers. Of those here, macOS has two others.
    return Refused(os.strerror(number), {errno.EPROTO: 71, errno.EOPNOTSUPP: 95}.get(number, number))


def encoded(value):
    """Returns `value` as JSON in UTF-8. Half a surrogate pair, which JSON can hold and UTF-8 cannot, becomes `?`."""
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8", "replace")


def part(value, kind=dict):
    """Returns `value` if it is a `kind`, and an empty one if it is not."""
    return value if isinstance(value, kind) else kind()


def new_id():
    """Returns 8 letters and digits, with a letter first and at least one digit."""
    while True:
        id = "".join(secrets.choice("abcdefghijklmnopqrstuvwxyz0123456789") for _ in range(8))
        if id[0].isalpha() and not id.isalpha():
            return id


class Bell:
    """Wakes those that wait for something to change."""

    def __init__(self):
        self.waiting = []

    def wait(self):
        """Returns what the next ring ends. It hears a ring from this call on, also before it is awaited."""
        self.waiting = [one for one in self.waiting if not one.done()]
        self.waiting.append(asyncio.get_running_loop().create_future())
        return self.waiting[-1]

    def ring(self):
        waiting, self.waiting = self.waiting, []
        for one in waiting:
            if not one.done():
                one.set_result(None)


# The files. A Folder has names, and a File can be opened.


class Folder:
    def __init__(self, names, find, modified=time.time_ns, remove=None):
        self.names, self.find, self.modified, self.remove = names, find, modified, remove


def folder(entries, names=list, find=lambda name: None, modified=time.time_ns, remove=None):
    """Returns a folder with `entries`, and with those that come and go. `remove` deletes one of these."""
    return Folder(lambda: [*entries, *names()], lambda name: entries.get(name) or find(name), modified,
                  remove and (lambda name: remove(None if name in entries else name)))


class File:
    """A file. `opens` returns an Open for one program, which opened it to read, to write or both."""

    def __init__(self, opens, mode=0o600, size=lambda: 0, modified=time.time_ns):
        self.opens, self.mode, self.size, self.modified = opens, mode, size, modified


class Open:
    """A file as one program has it open."""

    news = None  # the Bell that says when a read that had nothing is worth another try

    def read(self, at, count):
        """Returns bytes, b"" at the end, or None if there is nothing yet."""
        raise refused(errno.EACCES)

    def read_again(self, at, count):
        """Is that read once more, after `news`."""
        return self.read(at, count)

    def write(self, at, data):
        raise refused(errno.EACCES)

    def resize(self, size):
        raise refused(errno.EINVAL)

    def sync(self):
        pass

    def close(self, whole):
        """Is called once. `whole` is False if what was written can be a part."""


class Whole(Open):
    """A file that is read as it is opened. What is written is kept once the program closes it."""

    def __init__(self, data, keeps=None, empties=False):
        self.data, self.keeps, self.changed = bytearray(b"" if empties else data), keeps, empties

    def size(self):
        return len(self.data)

    def read(self, at, count):
        return bytes(self.data[at:at + count])

    def write(self, at, data):
        if not self.keeps:
            raise refused(errno.EACCES)
        at = len(self.data) if at is None else at
        self.resize(max(len(self.data), at + len(data)))
        self.data[at:at + len(data)] = data

    def resize(self, size):
        if size > 1 << 30:
            raise refused(errno.EFBIG)
        self.data = self.data[:size] + bytes(size - len(self.data))
        self.changed = True

    def sync(self):
        if self.keeps and self.changed:
            self.keeps(bytes(self.data))
            self.changed = False

    def close(self, whole):
        if whole:
            self.sync()


def text_file(says, size=lambda: 0):
    """Returns a file with the text that `says` returns at each open."""
    return File(lambda reads, writes, empties: Whole(says().encode()), 0o444, size)


class Cursor:
    """Where one program is in a text. The offsets of a file that it also writes count both, so they do not say."""

    def __init__(self):
        self.given, self.last, self.size = 0, None, 0

    def start(self, at):
        # A read at the same offset as the last one did not get what that gave, because it was given up as the reply came.
        if self.last == at:
            self.given -= self.size
        self.last, self.size = None, 0
        return self.given

    def gives(self, at, data):
        self.last, self.size = at, len(data)
        self.given += len(data)
        return data


class Control(Open):
    """Gives the text of `says`. Each line that is written goes to `takes`, as its first word and the rest."""

    def __init__(self, says, takes):
        self.says, self.takes, self.text, self.cursor = says, takes, None, Cursor()

    def read(self, at, count):
        if self.text is None:
            self.text = self.says().encode()
        start = self.cursor.start(at)
        return self.cursor.gives(at, self.text[start:start + count])

    def write(self, at, data):
        self.text, self.cursor = None, Cursor()
        for line in data.decode("utf-8", "replace").split("\n"):
            words = line.split(None, 1)
            if words:
                self.takes(words[0], words[1].strip() if words[1:] else "")


class Answer:
    """The text that answers one text of a program. It grows until it is over."""

    def __init__(self):
        self.data, self.over, self.why, self.grown = bytearray(), False, None, Bell()

    def add(self, text):
        self.data += text.encode("utf-8", "replace")
        self.grown.ring()

    def finish(self, why=None):
        self.over, self.why = True, why
        self.grown.ring()

    def part(self, at, count):
        if at < len(self.data):
            return bytes(self.data[at:at + count])
        if self.over and self.why:
            raise Refused(self.why)
        return b"" if self.over else None


class Cons(Open):
    """Takes a text, which is whole when the program reads or closes the file, and gives the answer."""

    def __init__(self, talk, name):
        self.talk, self.name, self.pieces, self.answer, self.cursor = talk, name, [], None, Cursor()

    def ask(self):
        if not self.pieces:
            return
        text, self.pieces, self.cursor = b"".join(self.pieces), [], Cursor()
        # If the text is refused, what the program reads next is no answer to an earlier one.
        self.answer = Answer()
        self.answer.finish()
        self.answer = self.talk.ask(text.decode("utf-8", "replace"), self.name)

    def read(self, at, count):
        self.ask()
        self.answer = self.answer or self.talk.last.get(self.name)
        if not self.answer:
            return b""
        # A read that waits stays with the answer that it began with. Another text can be written, and asked, meanwhile.
        self.news, self.read_again = self.answer.grown, functools.partial(self.part, self.answer, self.cursor)
        return self.read_again(at, count)

    @staticmethod
    def part(answer, cursor, at, count):
        start = cursor.start(at)
        data = answer.part(start, count)
        return data and cursor.gives(at, data)

    def write(self, at, data):
        if data:
            self.pieces.append(data)

    def close(self, whole):
        if whole:
            self.ask()


class LogFile(Open):
    def __init__(self, talk):
        self.talk = talk

    def read(self, at, count):
        return self.talk.part(at, count)


class Event(Open):
    """Says when the log has grown since the open, or since the last line that it gave."""

    def __init__(self, talk):
        self.talk, self.known, self.rest, self.news = talk, talk.size, b"", talk.grown

    def read(self, at, count):
        if not self.rest:
            if self.talk.deleted:
                return b""
            if self.talk.size <= self.known:
                return None
            self.known = self.talk.size
            self.rest = encoded({"file": "log", "size": self.known}) + b"\n"
        given, self.rest = self.rest[:count], self.rest[count:]
        return given


class Changes(Open):
    """Gives what happens to the conversations from the open on, a line for each change."""

    def __init__(self, service):
        self.service, self.rest, self.news = service, b"", service.changed
        self.given, self.last = b"", None
        service.followers.add(self)

    def read(self, at, count):
        # As in Cursor: a read at the same offset as the last one did not get what that gave.
        if at == self.last:
            self.rest = self.given + self.rest
        self.given, self.rest = self.rest[:count], self.rest[count:]
        self.last = at if self.given else None
        return self.given or None

    def close(self, whole):
        self.service.followers.discard(self)


class Question:
    """A call that waits for a yes."""

    def __init__(self, number, line):
        self.number, self.line, self.allowed, self.words = number, line, None, ""
        self.answered = Bell()


class Confirm(Open):
    """Gives the questions of all conversations that wait, and then each new one. Takes `allow` and `deny`."""

    def __init__(self, service):
        self.service, self.news = service, service.asked
        self.forget()

    def forget(self):
        self.seen, self.left, self.gave, self.gave_at = 0, b"", b"", None

    def read(self, at, count):
        if at == self.gave_at:  # as in Cursor.start
            self.left = self.gave + self.left
        self.gave, self.gave_at = b"", None
        for question in self.service.questions:
            if question.number > self.seen:
                self.seen = question.number
                self.left += question.line
        if not self.left:
            return None
        self.gave, self.gave_at, self.left = self.left[:count], at, self.left[count:]
        return self.gave

    def write(self, at, data):
        self.forget()
        Control(None, self.service.decide).write(at, data)


class Tools:
    """The messages of MCP between the agent and the program that has the tools of a machine, which holds `ID/mcp`."""

    def __init__(self):
        self.holder, self.lines, self.pending, self.requests, self.grown = None, b"", {}, 0, Bell()

    def drop(self, why):
        """Takes the file from the program that has it. The requests that wait fail."""
        pending, self.holder, self.lines, self.pending = self.pending, None, b"", {}
        for one in pending.values():
            if not one.done():
                one.set_exception(Refused(why))
        self.grown.ring()

    def put(self, message):
        self.lines += encoded(message) + b"\n"
        self.grown.ring()

    async def send(self, message):
        """Returns the answer to `message`, or {} if it has no id and so gets none."""
        if not self.holder:
            raise Refused("no machine has the tools of this conversation open (mcp): open the conversation on the machine, and send the text again")
        if message.get("id") is None:
            self.put(message)
            return {}
        # The agent's own ids can come again in its next turn.
        self.requests += 1
        number = self.requests
        self.pending[number] = asyncio.get_running_loop().create_future()
        self.put({**message, "id": number})
        try:
            return {**await self.pending[number], "id": message["id"]}
        finally:
            if self.pending.pop(number, None):
                self.put({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": number}})

    def take(self, line):
        try:
            message = part(json.loads(line))
        except ValueError as error:
            raise Refused(f"mcp: {error}")
        id = message.get("id")
        if isinstance(id, int) and "method" not in message and id in self.pending:
            one = self.pending.pop(id)
            if not one.done():
                one.set_result(message)


class ToolsFile(Open):
    def __init__(self, tools, reads, writes):
        if not (reads and writes):
            raise Refused("mcp is for an MCP server, which opens it to read and to write")
        tools.drop("another program opened mcp")
        tools.holder, self.tools, self.news, self.rest = self, tools, tools.grown, b""

    def read(self, at, count):
        if self.tools.holder is not self:
            return b""
        given, self.tools.lines = self.tools.lines[:count], self.tools.lines[count:]
        return given or None

    def write(self, at, data):
        if self.tools.holder is not self:
            raise Refused("another program opened mcp")
        *lines, self.rest = (self.rest + data).split(b"\n")
        for line in lines:
            self.tools.take(line)

    def close(self, whole):
        if self.tools.holder is self:
            self.tools.drop("the machine with the tools is gone")


# The conversations.

SETTINGS = ("model", "effort", "tools", "dir")
KINDS = ("own", "machine")
# The same schema as cosmic.service.collection, so that cosmic's service can go on with these conversations.
STEPS = ("""
CREATE TABLE entries (id TEXT PRIMARY KEY, made INTEGER NOT NULL, used INTEGER NOT NULL,
  archived INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL DEFAULT '');
CREATE INDEX entries_listed ON entries (archived, made);
CREATE TABLE pieces (entry TEXT NOT NULL REFERENCES entries (id), at INTEGER NOT NULL, bytes BLOB NOT NULL,
  PRIMARY KEY (entry, at));
""", "ALTER TABLE pieces ADD COLUMN made INTEGER NOT NULL DEFAULT 0;", """
CREATE TABLE files (entry TEXT NOT NULL REFERENCES entries (id), name TEXT NOT NULL, bytes BLOB NOT NULL, PRIMARY KEY (entry, name));
""")


def open_database(path):
    path.touch(0o600)
    db = sqlite3.connect(path, isolation_level=None)
    db.execute("PRAGMA journal_mode = WAL")
    db.execute("PRAGMA synchronous = NORMAL")
    version = db.execute("PRAGMA user_version").fetchone()[0]
    if version > len(STEPS):
        raise SystemExit(f"{path}: a newer program made this database")
    for number in range(version, len(STEPS)):
        db.executescript(f"BEGIN; {STEPS[number]} PRAGMA user_version = {number + 1}; COMMIT;")
    return db


class Waiting:
    """A text that waits for its turn."""

    def __init__(self, text, name):
        self.text, self.name, self.answer, self.dropped = text, name, Answer(), None


class Talk:
    """One conversation."""

    def __init__(self, service, id, row=None):
        self.service, self.db, self.id, self.kept = service, service.db, id, row is not None
        now = time.time_ns()
        state, self.size, self.used, changed = row or ("", 0, now, now)
        self.changed = changed or self.used
        state = json.loads(state or "{}")
        self.settings = {"model": "", "effort": "", "tools": "own", "dir": "", **part(state.get("settings"))}
        self.memory = state.get("memory") or ""
        self.grown, self.deleted = Bell(), False
        self.waiting, self.worker, self.task, self.halted = [], None, None, None
        self.last, self.clears, self.questions, self.tools = {}, 0, {}, Tools()
        line = self.db.execute("SELECT bytes FROM pieces WHERE entry = ? ORDER BY at DESC LIMIT 1", (id,)).fetchone()
        line = json.loads(line[0]) if line else {}
        self.lines, self.turn = line.get("line", 0), line.get("turn", 0)
        self.recover(line.get("kind", "end") == "end", state.get("waiting") or [])

    def recover(self, ended, waited):
        """Ends what a service that was killed left: the answer in the middle, and the texts that waited."""
        if ended and not waited:
            return
        lines = [] if ended else [("end", {"why": ENDED})]
        for one in waited:
            lines += [self.ask_line(one["text"], one.get("from")), ("end", {"why": ENDED})]
        self.put_all(lines, True)

    # What is kept.

    def keep(self):
        """Puts the conversation in the database, if it is not there."""
        if self.deleted:
            raise Refused(f"{self.id} was deleted")
        if not self.kept:
            self.db.execute("INSERT INTO entries (id, made, used) VALUES (?, ?, ?)", (self.id, self.used, self.used))
            self.kept = True
            self.service.tell(self.id, "new")

    def away(self, archived):
        """Puts the conversation in the archive, or takes it out."""
        if self.db.execute("UPDATE entries SET archived = ? WHERE id = ? AND archived <> ?", (archived, self.id, archived)).rowcount:
            self.service.tell(self.id, "closed" if archived else "open")

    def save(self):
        self.keep()
        state = {"settings": self.settings, "memory": self.memory,
                 "waiting": [{"text": one.text, "from": one.name} for one in self.waiting]}
        self.db.execute("UPDATE entries SET state = ? WHERE id = ?", (encoded(state).decode(), self.id))

    def put(self, kind, saves=False, **fields):
        self.put_all([(kind, fields)], saves)

    def put_all(self, lines, saves=False):
        """Adds lines to the log. With `saves` it also keeps the state. All of it is there then, or nothing."""
        self.keep()
        now = time.time_ns()
        at = datetime.datetime.fromtimestamp(now // 10**9, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")
        number, turn, size = self.lines, self.turn, self.size
        self.db.execute("BEGIN IMMEDIATE")
        try:
            for kind, fields in lines:
                number, turn = number + 1, turn + (kind == "ask")
                line = {"line": number, "turn": turn, "at": f"{at}.{now // 10**6 % 1000:03}Z", "kind": kind, **fields}
                data = encoded(line) + b"\n"
                self.db.execute("INSERT INTO pieces (entry, at, bytes, made) VALUES (?, ?, ?, ?)", (self.id, size, data, now))
                size += len(data)
            if saves:
                self.save()
            self.db.execute("COMMIT")
        except BaseException:
            with contextlib.suppress(sqlite3.Error):  # some errors end it themselves
                self.db.execute("ROLLBACK")
            raise
        self.lines, self.turn, self.size, self.changed = number, turn, size, now
        self.grown.ring()

    def part(self, at, count):
        """Returns at most `count` bytes of the log."""
        out = b""
        if at < self.size:
            for start, data in self.db.execute("""SELECT at, bytes FROM pieces WHERE entry = ? AND at >=
                    (SELECT max(at) FROM pieces WHERE entry = ? AND at <= ?) ORDER BY at""", (self.id, self.id, at)):
                out += data[max(at - start, 0):]
                if len(out) >= count:
                    break
        return out[:count]

    def file_names(self):
        return [name for name, in self.db.execute("SELECT name FROM files WHERE entry = ? ORDER BY name", (self.id,))]

    def read_file(self, name):
        row = self.db.execute("SELECT bytes FROM files WHERE entry = ? AND name = ?", (self.id, name)).fetchone()
        return row and row[0]

    def write_file(self, name, data):
        self.keep()
        self.db.execute("INSERT OR REPLACE INTO files (entry, name, bytes) VALUES (?, ?, ?)", (self.id, name, data))

    # The texts and their answers.

    @staticmethod
    def ask_line(text, name):
        return "ask", {"text": text, **({"by": name} if name else {})}

    def ask(self, text, name):
        """Returns the Answer to `text`, which comes after the texts before it."""
        if self.service.ending:
            raise Refused(ENDED)
        if self.deleted:
            raise Refused(DELETED)
        self.keep()
        now = time.time_ns()
        one = Waiting(text, name)
        self.waiting.append(one)
        try:
            self.save()
            self.db.execute("UPDATE entries SET used = ? WHERE id = ?", (now, self.id))
            self.away(0)
        except sqlite3.Error:
            self.waiting.remove(one)
            raise
        self.used, self.last[name] = now, one.answer
        if not self.worker:
            self.worker = asyncio.ensure_future(self.work())
        return one.answer

    async def work(self):
        while self.waiting:
            await self.reply_to(self.waiting.pop(0))
        self.worker = None

    async def reply_to(self, one):
        self.halted, why = None, None
        try:
            # The text leaves those that wait in the same step.
            kind, fields = self.ask_line(one.text, one.name)
            self.put(kind, True, **fields)
            if not one.dropped:
                self.task = asyncio.ensure_future(Turn(self, one).run())
                await asyncio.wait({self.task})
                if not self.task.cancelled() and self.task.exception():
                    raise self.task.exception()
        except Exception as error:
            why = str(error) or repr(error)
        self.task = None
        why = one.dropped or self.halted or why
        with contextlib.suppress(sqlite3.Error, Refused):  # a deleted conversation has no log
            self.put("end", **({"why": why} if why else {}))
        one.answer.finish(why)

    def halt(self, why):
        """Ends the answer. The texts that wait get none: the worker puts each in the log with `why`."""
        for one in self.waiting:
            one.dropped = one.dropped or why
        # A second cancel would also end what the first one left to do.
        if self.task and not self.halted:
            self.task.cancel()
        if self.task:
            self.halted = why

    def delete(self):
        self.db.execute("BEGIN IMMEDIATE")
        try:
            for table, id in (("pieces", "entry"), ("files", "entry"), ("entries", "id")):
                self.db.execute(f"DELETE FROM {table} WHERE {id} = ?", (self.id,))
            self.db.execute("COMMIT")
        except sqlite3.Error:
            with contextlib.suppress(sqlite3.Error):
                self.db.execute("ROLLBACK")
            raise
        self.deleted, self.size = True, 0
        if self.kept:
            self.service.tell(self.id, "del")
        self.halt(DELETED)
        self.tools.drop(DELETED)
        self.grown.ring()

    # The files.

    def says(self):
        return f"{self.id}\n" + "".join(f"{name} {self.settings[name]}".strip() + "\n" for name in SETTINGS)

    def takes(self, name, value):
        if name in ("stop", "clear", "archive"):
            if value:
                raise Refused(f"{name} takes nothing after it, and nothing was done")
            if name == "stop":
                self.halt(STOPPED)
            elif name == "clear":
                # The answer that ends now can still try to remember something.
                before = self.clears, self.memory
                self.clears, self.memory = self.clears + 1, ""
                try:
                    self.save()
                except sqlite3.Error:
                    self.clears, self.memory = before
                    raise
                self.halt(STOPPED)
            else:
                self.keep()
                self.away(1)
            return
        if name not in SETTINGS:
            raise Refused("no such command. Use archive, clear, dir, effort, model, stop or tools")
        if name == "tools" and value != "none":
            words = list(dict.fromkeys(value.split()))
            for word in words:
                if word not in KINDS:
                    raise Refused(f"tools: this agent has no tools '{word}'. Use none or own or machine")
            value = " ".join(words)
        elif name == "dir" and value and not value.startswith("/"):
            raise Refused(f"dir: '{value}' is not an absolute path")
        before, self.settings[name] = self.settings[name], value
        try:
            self.save()
        except sqlite3.Error:
            self.settings[name] = before
            raise

    def status(self):
        state = "idle" if not self.worker else "waits" if self.questions else "works"
        return encoded({"state": state, "turn": self.turn, "waiting": len(self.waiting)}).decode() + "\n"

    def ctl(self):
        return File(lambda reads, writes, empties: Control(self.says, self.takes))

    def cons(self, name):
        return File(lambda reads, writes, empties: Cons(self, name))

    def image(self, name):
        def opens(reads, writes, empties):
            data = self.read_file(name)
            if data is None and not writes:
                raise refused(errno.ENOENT)
            return Whole(data or b"", lambda data: self.write_file(name, data), empties)
        return File(opens, 0o644)

    def folder(self):
        return folder({
            "ctl": self.ctl(),
            "status": text_file(self.status),
            "cons": self.cons(""),
            "as": folder({}, lambda: sorted(filter(None, self.last)), self.cons),
            "mcp": File(lambda reads, writes, empties: ToolsFile(self.tools, reads, writes)),
            "files": folder({}, self.file_names, self.image),
            "log": File(lambda reads, writes, empties: LogFile(self), 0o444, lambda: self.size, lambda: self.changed),
            "event": File(lambda reads, writes, empties: Event(self), 0o444),
        }, modified=lambda: self.used)


class Watcher:
    """A process that ends each Claude Code if this one is killed. Make it before all else: it is a fork."""

    def __init__(self):
        reads, self.pipe = os.pipe()
        if os.fork():
            os.close(reads)
            return
        os.setsid()  # no signal of the terminal is for it
        os.close(self.pipe)
        running = set()
        with open(reads) as lines:
            for number in map(int, lines):  # until the other end is gone
                running.add(number) if number > 0 else running.discard(-number)
        for number, wait in ((signal.SIGTERM, GRACE), (signal.SIGKILL, 0)):
            for group in running:
                with contextlib.suppress(OSError):
                    os.killpg(group, number)
            time.sleep(wait if running else 0)
        os._exit(0)

    def tell(self, number):
        """Says that the group of processes `number` runs, or with a minus that it ended."""
        with contextlib.suppress(OSError):  # someone ended the watcher
            os.write(self.pipe, b"%d\n" % number)


class Service:
    """All conversations."""

    def __init__(self, path, watcher):
        self.watcher = watcher
        self.db, self.talks, self.questions, self.asked, self.numbers, self.ending = open_database(path), {}, [], Bell(), 0, False
        self.followers, self.changed = set(), Bell()
        self.root = folder({
            "README": text_file(lambda: README, lambda: len(README.encode())),
            "archive": folder({}, lambda: self.names(1), lambda id: self.is_archived(id) and self.find(id), remove=self.remove_archived),
            "event": File(lambda reads, writes, empties: Changes(self), 0o444),
            "confirm": File(lambda reads, writes, empties: Confirm(self)),
            "clone": File(lambda reads, writes, empties: self.begin().ctl().opens(reads, writes, empties)),
        }, lambda: self.names(0), self.find, remove=self.remove)

    def tell(self, id, op):
        for one in self.followers:
            one.rest += encoded({"id": id, "op": op}) + b"\n"
        self.changed.ring()

    def remove(self, id):
        if not id:
            raise refused(errno.EPERM)
        talk = self.talk(id)
        if not talk:
            raise refused(errno.ENOENT)
        talk.delete()

    def remove_archived(self, id):
        if id and not self.is_archived(id):
            raise refused(errno.ENOENT)
        self.remove(id)

    def names(self, archived):
        return [id for id, in self.db.execute("SELECT id FROM entries WHERE archived = ? ORDER BY made", (archived,))]

    def is_archived(self, id):
        return bool(self.db.execute("SELECT 1 FROM entries WHERE id = ? AND archived = 1", (id,)).fetchone())

    def find(self, id):
        talk = self.talk(id)
        return talk and talk.folder()

    def talk(self, id):
        """Returns the conversation `id`, or None if there is none."""
        if id not in self.talks:
            row = self.db.execute("""SELECT state, coalesce((SELECT at + length(bytes) FROM pieces WHERE entry = id ORDER BY at DESC LIMIT 1), 0),
                used, coalesce((SELECT made FROM pieces WHERE entry = id ORDER BY at DESC LIMIT 1), 0) FROM entries WHERE id = ?""", (id,)).fetchone()
            if not row:
                return None
            self.talks[id] = Talk(self, id, row)
        talk = self.talks[id]
        return None if talk.deleted else talk

    def begin(self):
        id = new_id()
        while id in self.talks or self.talk(id):
            id = new_id()
        self.talks[id] = Talk(self, id)
        return self.talks[id]

    def decide(self, name, value):
        """Takes `allow ID CALL` and `deny ID CALL WORDS`."""
        if name not in ("allow", "deny"):
            raise Refused("no such command. Use allow or deny")
        id, call, words = (value.split(None, 2) + ["", "", ""])[:3]
        talk = self.talks.get(id)
        question = talk and talk.questions.pop(call, None)
        if not question:
            raise Refused(f"{name}: no call waits at '{value}'. Use {name} ID CALL")
        self.questions.remove(question)
        question.allowed, question.words = name == "allow", words
        question.answered.ring()

    async def end(self):
        self.ending = True
        for talk in self.talks.values():
            talk.halt(ENDED)
        workers = [talk.worker for talk in self.talks.values() if talk.worker]
        if workers:
            await asyncio.wait(workers)
        self.db.close()


# Claude Code. https://code.claude.com/docs/en/headless describes most lines of its streams. The lines mcp_message are of its
# Agent SDK.

WORDS = ["-p", "--input-format=stream-json", "--output-format=stream-json", "--verbose", "--include-partial-messages"]
# Its own tools. A question about a call comes on the standard output. Nobody can answer the questions of the tool AskUserQuestion
# there, so Claude Code asks in its answer.
OWN = ["--permission-prompt-tool=stdio", "--disallowedTools=AskUserQuestion"]
# None of its own tools.
NONE = ["--tools=", "--strict-mcp-config", "--disable-slash-commands"]
# The tools of the machine: an MCP server at the other end of its standard streams.
MACHINE = ["--allowedTools=mcp__machine__*", '--mcp-config={"mcpServers":{"machine":{"type":"sdk","name":"machine"}}}']
TOOL = "mcp__machine__"  # what Claude Code puts before the name of a tool of the machine
COUNTS = ("inputTokens", "outputTokens", "cacheReadInputTokens", "cacheCreationInputTokens", "costUSD")
# What one request read and wrote, in the `usage` of a message.
READS = ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens")
IMAGE_LINK = re.compile(r"""!\[[^\]\n]*\]\((?:<files/([^>\n]+)>|files/((?:[^\s()]|\([^\s()]*\))+))(?:\s+(?:"[^"\n]*"|'[^'\n]*'))?\s*\)""")
IMAGES = ((b"\x89PNG\r\n\x1a\n", "image/png"), (b"\xff\xd8\xff", "image/jpeg"), (b"GIF87a", "image/gif"), (b"GIF89a", "image/gif"))


def image_block(name, data):
    """Returns an image as a content block of the Messages API."""
    kind = next((kind for head, kind in IMAGES if data.startswith(head)), None)
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        kind = "image/webp"
    if not kind:
        raise Refused(f"files/{name}: not an image: it is none of PNG, JPEG, GIF or WebP (convert it, for example to PNG)")
    if len(data) > MOST_IMAGE:
        raise Refused(f"files/{name}: the image is more than 3.75 MiB, which is 5 MiB in base64, the API limit: make it smaller")
    return {"type": "image", "source": {"type": "base64", "media_type": kind, "data": base64.b64encode(data).decode()}}


async def to_its_end(work):
    """Awaits `work`, which goes on to its end also if the calling task is cancelled meanwhile."""
    task, cancelled = asyncio.ensure_future(work), None
    while not task.done():
        try:
            await asyncio.shield(task)
        except asyncio.CancelledError as error:
            cancelled = error
    if cancelled:
        raise cancelled
    return task.result()


class Turn:
    """The answer to one text: one process of Claude Code, which continues the conversation that Claude Code stores."""

    def __init__(self, talk, one):
        self.talk, self.text, self.answer, self.clears = talk, one.text, one.answer, talk.clears
        self.settings = dict(talk.settings)
        kept = json.loads(talk.memory or "{}")
        # The id of Claude Code's own conversation, and the `modelUsage` of its last answer.
        self.session, self.used = kept.get("session") or "", part(kept.get("used"))
        self.process, self.replied, self.tasks, self.errors = None, False, {}, b""
        self.model, self.last = "", {}  # the model of the last request, and its counts

    def has(self, kind):
        return kind in self.settings["tools"].split()

    def remember(self):
        if self.clears == self.talk.clears:
            self.talk.memory = encoded({"session": self.session, "used": self.used}).decode()
            self.talk.save()

    def reply(self, text):
        if text:
            self.answer.add(text)
            self.talk.put("reply", text=text)

    def words(self):
        words = [*WORDS, *(OWN if self.has("own") else NONE), *(MACHINE if self.has("machine") else [])]
        settings = {}
        if not self.has("own"):  # it would still put a file in the place of `@/path` in a text
            settings["permissions"] = {"deny": ["Read"]}
        if self.has("machine"):  # the machine says how long its tools can take
            settings["env"] = {"MCP_TOOL_TIMEOUT": "100000000"}
        if settings:
            words.append("--settings=" + json.dumps(settings))
        for option, value in (("model", self.settings["model"]), ("effort", self.settings["effort"]), ("resume", self.session)):
            if value:
                words.append(f"--{option}={value}")
        return words

    def content(self):
        """Returns the text as content blocks, with each image of `ID/files/` right after its link."""
        out, start = [], 0
        for link in IMAGE_LINK.finditer(self.text):
            name = urllib.parse.unquote(link[1] or link[2])
            data = self.talk.read_file(name)
            if data is not None:
                out += [{"type": "text", "text": self.text[start:link.end()]}, image_block(name, data)]
                start = link.end()
        if not out or self.text[start:].strip():
            out.append({"type": "text", "text": self.text[start:]})
        return out

    async def run(self):
        content = self.content()
        if self.has("machine"):
            # Without its tools, the model would answer as if it had none.
            await self.talk.tools.send({"jsonrpc": "2.0", "id": 1, "method": "ping"})
        directory, program = self.settings["dir"] or None, shutil.which("claude")
        if not program:
            raise Refused("Claude Code did not start: there is no claude in the PATH")
        if directory and not os.path.isdir(directory):
            raise Refused(f"Claude Code did not start: there is no directory {directory}")
        errors = None
        try:
            await to_its_end(self.start(program, directory))
            errors = asyncio.ensure_future(self.keep_errors())
            if self.has("machine"):
                self.send({"type": "control_request", "request_id": "start", "request": {"subtype": "initialize", "sdkMcpServers": ["machine"]}})
            self.send({"type": "user", "message": {"role": "user", "content": content}})
            async for line in self.process.stdout:
                if self.take(line):
                    return
            await errors
            raise Refused("Claude Code ended: " + self.errors.decode("utf-8", "replace"))
        finally:
            for task in self.tasks.values():
                task.cancel()
            try:
                if self.process:
                    await to_its_end(self.close())
            finally:
                if errors:
                    errors.cancel()

    async def start(self, program, directory):
        # A session of its own, so that a signal also reaches the programs that it started. The limit is that of a line.
        try:
            self.process = await asyncio.create_subprocess_exec(
                program, *self.words(), cwd=directory, start_new_session=True, limit=1 << 30,
                stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        except OSError as error:
            raise Refused(f"Claude Code did not start: {error}")
        self.talk.service.watcher.tell(self.process.pid)

    async def keep_errors(self):
        while True:
            data = await self.process.stderr.read(TAIL)
            if not data:
                return
            self.errors = (self.errors + data)[-TAIL:]

    def signal(self, number):
        """Signals Claude Code and what it started. Returns False if all have ended."""
        try:
            os.killpg(self.process.pid, number)
            return True
        except OSError:
            return False

    async def close(self):
        """Ends the process and what it started."""
        self.process.stdin.close()
        # Nobody reads the rest, and it must not wait for that.
        rest = asyncio.ensure_future(self.process.stdout.read())
        self.signal(signal.SIGTERM)
        until = time.monotonic() + GRACE
        while self.signal(0) and time.monotonic() < until:
            await asyncio.sleep(0.02)
        self.signal(signal.SIGKILL)
        # Before Python 3.13, Process.wait also waits for each program that has the output open.
        while self.process.returncode is None:
            await asyncio.sleep(0.02)
        self.talk.service.watcher.tell(-self.process.pid)
        rest.cancel()
        self.process._transport.close()  # lets go of its output, which has no other way to be closed

    def send(self, line):
        # If Claude Code is gone, the next read says so.
        self.process.stdin.write(json.dumps(line).encode() + b"\n")

    def respond(self, line, response):
        self.send({"type": "control_response", "response": {"subtype": "success", "request_id": line.get("request_id") or "", "response": response}})

    def take(self, text):
        """Takes a line of Claude Code. Returns True once the answer is over."""
        if not text.startswith(b"{"):
            return False  # other words are not for this program
        try:
            line = json.loads(text)
        except ValueError as error:
            raise Refused(f"a line of Claude Code: {error}")
        if line.get("parent_tool_use_id"):
            return False  # the words of an agent that this one started are its own
        kind, request = line.get("type"), part(line.get("request"))
        if kind == "stream_event":
            event = part(line.get("event"))
            if event.get("type") == "content_block_start" and part(event.get("content_block")).get("type") == "text" and self.replied:
                self.reply("\n\n")
            elif event.get("type") == "content_block_delta" and part(event.get("delta")).get("text"):
                self.replied = True
                self.reply(event["delta"]["text"])
            elif event.get("type") == "message_delta":
                # The line of the message comes before its last words, so only this has all of its output.
                self.count(event.get("usage"))
        elif kind in ("assistant", "user"):
            if kind == "assistant":
                self.model = part(line.get("message")).get("model") or self.model
                self.count(part(line.get("message")).get("usage"))
            # Claude Code stores the conversation from its first `assistant` on.
            if kind == "assistant" and line.get("session_id") and line["session_id"] != self.session:
                self.session = line["session_id"]
                self.remember()
            for block in part(part(line.get("message")).get("content"), list):
                self.tell(part(block))
        elif kind == "control_request" and request.get("subtype") in ("can_use_tool", "mcp_message"):
            # Other calls go on meanwhile.
            answers = self.ask if request["subtype"] == "can_use_tool" else self.pass_on
            self.tasks[line.get("request_id")] = asyncio.ensure_future(answers(line, request))
        elif kind == "control_cancel_request":
            if line.get("request_id") in self.tasks:
                self.tasks[line["request_id"]].cancel()
        elif kind == "result":
            self.tell_usage(part(line.get("modelUsage")))
            said = line.get("result") or ""
            if line.get("is_error"):
                raise Refused(said or str((line.get("errors") or ["Claude Code reported an error"])[0]))
            if not self.replied:  # a command of Claude Code, such as /context, gives its text only here
                self.reply(said)
            return True
        return False

    def tell(self, block):
        """Puts a call or what it gave in the log."""
        if block.get("type") == "tool_use":
            name = block.get("name") or ""
            name = name[len(TOOL):] if name.startswith(TOOL) else name
            self.talk.put("call", id=block.get("id") or "", name=name, input=part(block.get("input")))
        elif block.get("type") == "tool_result":
            self.talk.put("result", id=block.get("tool_use_id") or "", text=self.text_of(block.get("content")), is_error=block.get("is_error") is True)

    def text_of(self, content):
        """Returns the text of a tool's result. An image in it is put in the files of the conversation, and the text links it."""
        if isinstance(content, str):
            return content
        out = []
        for item in map(part, part(content, list)):
            if item.get("type") == "image":
                source = part(item.get("source"))
                kind = re.fullmatch("image/([A-Za-z0-9]+)", str(source.get("media_type")))
                try:
                    data = base64.b64decode(str(source.get("data") or ""), validate=True)
                except ValueError as error:
                    out.append(f"[image: {error}]")
                    continue
                if not kind:
                    out.append("[image: the block has no image]")
                    continue
                name = f"{new_id()}.{kind[1]}"
                self.talk.write_file(name, data)
                out.append(f"![](files/{name})")
            else:
                out.append(item["text"] if isinstance(item.get("text"), str) else f"[{item.get('type') or 'something'}]")
        return "\n".join(out)

    def count(self, usage):
        """Takes the counts of a request. A later piece of a message can have only some of them."""
        self.last.update({name: number for name, number in part(usage).items() if name in READS and isinstance(number, int)})

    def tell_usage(self, models):
        """Puts what the answer used in the log, a line for each model. Claude Code counts from the start of the conversation. One that
        was killed did not store its counts, and the next one starts lower: these are then the counts of the answer."""
        for name, now in sorted(models.items()):
            before = part(self.used.get(name))
            now_counts, old_counts = ([part(one).get(count) or 0 for count in COUNTS] for one in (now, before))
            if all(new >= old for new, old in zip(now_counts, old_counts)):
                now_counts = [new - old for new, old in zip(now_counts, old_counts)]
            if not any(now_counts):
                continue  # an earlier answer used this model, and this one did not
            fields = dict(zip(("input", "output", "cache_read", "cache_write", "cost_usd"), now_counts))
            fields["cost_usd"] = round(fields["cost_usd"], 8)  # a difference of floats has digits that mean nothing
            if now.get("contextWindow"):
                fields["context"] = now["contextWindow"]
            # The name can say how large the context is, as in `claude-x[1m]`. A message has only the name.
            if name.split("[")[0] == self.model.split("[")[0] and sum(self.last.values()) > 0:
                fields["held"] = sum(self.last.values())
            self.talk.put("usage", model=name, **fields)
        self.used = models
        self.remember()

    async def ask(self, line, request):
        """Asks about a call, and gives Claude Code the answer."""
        service, questions = self.talk.service, self.talk.questions
        call, name = request.get("tool_use_id") or line.get("request_id") or "", request.get("tool_name") or ""
        fields = {"id": call, "name": name, "input": part(request.get("input"))}
        service.numbers += 1
        question = Question(service.numbers, encoded({"talk": self.talk.id, **fields}) + b"\n")
        service.questions.append(question)
        questions[call] = question
        try:
            self.talk.put("question", **fields)
            service.asked.ring()
            while question.allowed is None:
                await question.answered.wait()
            self.talk.put("decision", id=call, allowed=question.allowed)
        finally:
            if question in service.questions:
                service.questions.remove(question)
            if questions.get(call) is question:
                del questions[call]
        self.respond(line, {"behavior": "allow", "updatedInput": fields["input"]} if question.allowed else
                     {"behavior": "deny", "message": question.words or "The user does not allow this call."})

    async def pass_on(self, line, request):
        """Passes a message of MCP to the machine, and gives Claude Code the answer."""
        message = part(request.get("message"))
        try:
            answer = await self.talk.tools.send(message)
        except Refused as error:
            if message.get("method") == "tools/call":  # the model reads this one
                answer = {"result": {"content": [{"type": "text", "text": str(error)}], "isError": True}}
            else:
                answer = {"error": {"code": -32000, "message": str(error)}}
        if message.get("id") is None:  # Claude Code waits for an answer to a notification too
            answer = {"result": {}, "id": 0}
        self.respond(line, {"mcp_response": {**answer, "jsonrpc": "2.0", "id": message.get("id") or 0}})


# 9P2000.L, by which cosmic mounts the files. A message is its size in 4 bytes, its type, its tag in 2 bytes and its fields.
# https://github.com/chaos/diod/blob/master/protocol.md describes it. A client that asks for the version WORDED, as cosmic does,
# gets each failure with its words, as an Rerror of 9P2000.u.

VERSION, WORDED = "9P2000.L", "9P2000.L.cosmic"
LEAST, MOST, HEAD = 4096, (1 << 20) + 4096, 24
NOFID = 0xFFFFFFFF
Rlerror, Tlopen, Tgetattr, Tsetattr, Treaddir, Tfsync, Tunlinkat = 7, 12, 24, 26, 40, 50, 76
Tversion, Tattach, Rerror, Tflush, Twalk, Tread, Twrite, Tclunk = 100, 104, 107, 108, 110, 116, 118, 120
FIELDS = {Tlopen: "<II", Tgetattr: "<IQ", Tsetattr: "<IIIIIqqqqq", Treaddir: "<IqI", Tread: "<IqI", Twrite: "<IqI", Tclunk: "<I", Tfsync: "<I"}


class Garbled(Exception):
    """Bytes that are no message. Nothing after them can be read."""


def packed(text):
    data = text.encode("utf-8", "surrogateescape")
    return struct.pack("<H", len(data)) + data


def unpacked(body, at):
    """Returns the string at `at`, and where the next field begins."""
    size, = struct.unpack_from("<H", body, at)
    if at + 2 + size > len(body):
        raise Garbled
    return body[at + 2:at + 2 + size].decode("utf-8", "surrogateescape"), at + 2 + size


def qid(path, node):
    """Returns what stands for the file: its kind, a version, and a number that no other path has."""
    number = hashlib.blake2b("/".join(path).encode("utf-8", "surrogateescape"), digest_size=8).digest()
    return struct.pack("<BI", 0x80 if isinstance(node, Folder) else 0, 0) + number


class Fid:
    """A number of the client that stands for a file."""

    def __init__(self, path, root):
        self.path, self.root = path, root
        self.open, self.entries, self.reads, self.writes, self.appends, self.lacks = None, None, False, False, False, False


class Session:
    """The requests of one connection."""

    def __init__(self, root, writer):
        self.root, self.writer, self.msize, self.version = root, writer, LEAST, None
        self.fids, self.waiting = {}, {}  # the files by their fids, and the reads that wait by their tags, each a fid and a task

    def reply(self, kind, tag, body=b""):
        self.writer.write(struct.pack("<IBH", len(body) + 7, kind, tag) + body)

    def refuse(self, tag, error):
        if isinstance(error, sqlite3.Error):
            error = Refused(f"the database: {error}")
        if self.version == WORDED:
            words = str(error).encode("utf-8", "replace")[:1024].decode("utf-8", "ignore")
            self.reply(Rerror, tag, packed(words) + struct.pack("<I", error.number))
        else:
            self.reply(Rlerror, tag, struct.pack("<I", error.number or errno.EIO))

    def find(self, path):
        node = self.root
        for name in path:
            node = node.find(name) if isinstance(node, Folder) else None
            if not node:
                raise refused(errno.ENOENT)
        return node

    def take(self, kind, tag, body):
        """Answers one request. Only a read can wait, and it holds up nothing."""
        try:
            if kind == Tversion:
                self.release()
                size, = struct.unpack_from("<I", body)
                asked, size = unpacked(body, 4)[0], min(size, MOST)
                known = WORDED if asked == WORDED else VERSION if f"{asked}.".startswith(f"{VERSION}.") else None
                self.version, self.msize = known if size >= LEAST else None, max(size, LEAST)
                self.reply(kind + 1, tag, struct.pack("<I", size) + packed(self.version or "unknown"))
            elif not self.version:
                raise refused(errno.EPROTO)
            elif kind == Tflush:
                waits = self.waiting.pop(struct.unpack("<H", body)[0], None)
                if waits:
                    waits[1].cancel()
                self.reply(kind + 1, tag)
            elif kind == Tattach:
                self.attach(tag, body)
            elif kind == Twalk:
                self.walk(tag, body)
            elif kind == Tunlinkat:
                self.remove(tag, body)
            elif kind in FIELDS:
                number, *fields = struct.unpack_from(FIELDS[kind], body)
                if number not in self.fids:
                    raise refused(errno.EBADF)
                data = body[struct.calcsize(FIELDS[kind]):]
                # Linux sends a Tfsync with the flag `datasync`, and older ones without it.
                if len(data) != (fields[1] if kind == Twrite else 0) and not (kind == Tfsync and len(data) == 4):
                    raise Garbled
                self.answer(kind, tag, number, self.fids[number], fields, data)
            else:
                raise refused(errno.EOPNOTSUPP)
        except (Refused, sqlite3.Error) as error:
            self.refuse(tag, error)
        except UnicodeError:  # a name that is not UTF-8
            self.refuse(tag, refused(errno.EINVAL))
        except struct.error:
            raise Garbled

    def attach(self, tag, body):
        number, sign_in = struct.unpack_from("<II", body)
        _, at = unpacked(body, 8)
        name, _ = unpacked(body, at)
        if number in self.fids or sign_in != NOFID:
            raise refused(errno.EBADF)
        path = tuple(filter(None, name.split("/")))
        node = self.find(path)
        self.fids[number] = Fid(path, path)
        self.reply(Tattach + 1, tag, qid(path, node))

    def walk(self, tag, body):
        number, new, count = struct.unpack_from("<IIH", body)
        fid = self.fids.get(number)
        names, at = [], 10
        for _ in range(count):
            name, at = unpacked(body, at)
            names.append(name)
        if at != len(body) or count > 16:
            raise Garbled
        if not fid or (new != number and new in self.fids) or (new == number and fid.open):
            raise refused(errno.EBADF)
        path, qids = fid.path, []
        for name in names:
            if name in ("", ".") or "/" in name or "\0" in name or len(name) > 255:
                raise refused(errno.EINVAL)
            path = path + (name,) if name != ".." else path if path == fid.root else path[:-1]
            try:
                qids.append(qid(path, self.find(path)))
            except Refused:
                if not qids or self.version == WORDED:
                    raise
                break  # the names that are there say how far it came
        else:
            self.fids[new] = Fid(path, fid.root)
        self.reply(Twalk + 1, tag, struct.pack("<H", len(qids)) + b"".join(qids))

    def remove(self, tag, body):
        number, = struct.unpack_from("<I", body)
        name, at = unpacked(body, 4)
        if at + 4 != len(body):
            raise Garbled
        if number not in self.fids:
            raise refused(errno.EBADF)
        node = self.find(self.fids[number].path)
        if not isinstance(node, Folder):
            raise refused(errno.ENOTDIR)
        if not node.remove:
            raise refused(errno.EPERM)
        node.remove(name)
        self.reply(Tunlinkat + 1, tag)

    def answer(self, kind, tag, number, fid, fields, data):
        if kind == Tclunk:
            # The fid goes even if the close fails.
            del self.fids[number]
            self.shut(fid, True)
            self.reply(kind + 1, tag)
        elif kind == Tgetattr:
            self.reply(kind + 1, tag, self.attributes(fid))
        elif kind == Tlopen:
            self.opens(tag, fid, fields[0])
        elif kind in (Tread, Twrite) and fields[0] < 0:
            # By such a write, cosmic says before its Tclunk that what it wrote is a part.
            fid.lacks = fid.lacks or kind == Twrite
            raise refused(errno.EINVAL)
        elif kind == Treaddir and fid.entries is not None:
            self.list(tag, fid, *fields)
        elif kind == Tread and fid.open and fid.reads:
            self.read(tag, fid, fields[0], min(fields[1], self.msize - HEAD))
        elif kind == Twrite and fid.open and fid.writes:
            try:
                fid.open.write(None if fid.appends else fields[0], data)
            except (Refused, sqlite3.Error):
                fid.lacks = True
                raise
            self.reply(kind + 1, tag, struct.pack("<I", len(data)))
        elif kind == Tfsync:
            if fid.open:
                fid.open.sync()
            self.reply(kind + 1, tag)
        elif kind == Tsetattr and fields[0] & 8 and fid.open and fields[4] >= 0:
            fid.open.resize(fields[4])
            self.reply(kind + 1, tag)
        else:
            raise refused(errno.EBADF if kind in (Tread, Twrite, Treaddir) else errno.EOPNOTSUPP)

    def attributes(self, fid):
        node = self.find(fid.path)
        if isinstance(node, Folder):
            mode, links, size = 0o40755, 2, 0
        else:
            mode, links = 0o100000 | node.mode, 1
            size = fid.open.size() if isinstance(fid.open, Whole) else node.size()
        when = divmod(node.modified(), 10**9)
        return struct.pack("<Q", 0x7FF) + qid(fid.path, node) + struct.pack(
            "<III15Q", mode, os.geteuid(), os.getegid(), links, 0, size, 4096, (size + 511) // 512, *when, *when, *when, 0, 0, 0, 0)

    def opens(self, tag, fid, flags):
        if fid.open or fid.entries is not None:
            raise refused(errno.EBADF)
        node, access = self.find(fid.path), flags & 3
        if isinstance(node, Folder):
            if access:
                raise refused(errno.EISDIR)
            fid.entries = []
        else:
            if flags & 0x10000:  # O_DIRECTORY
                raise refused(errno.ENOTDIR)
            if access in (1, 2) and not node.mode & 0o200:
                raise refused(errno.EACCES)
            fid.reads, fid.writes, fid.appends = access != 1, access in (1, 2), bool(flags & 0x400)
            fid.open = node.opens(fid.reads, fid.writes, fid.writes and bool(flags & 0x200))
        self.reply(Tlopen + 1, tag, qid(fid.path, node) + struct.pack("<I", self.msize - HEAD))

    def list(self, tag, fid, start, count):
        if start == 0:
            node, fid.entries = self.find(fid.path), []
            for number, name in enumerate(sorted(node.names()), 1):
                path, its = fid.path + (name,), node.find(name)
                if its:
                    fid.entries.append(qid(path, its) + struct.pack("<QB", number, 4 if isinstance(its, Folder) else 8) + packed(name))
        room, out = min(count, self.msize - HEAD), b""
        for entry in fid.entries[max(start, 0):]:
            if len(out) + len(entry) > room:
                break
            out += entry
        self.reply(Treaddir + 1, tag, struct.pack("<I", len(out)) + out)

    def read(self, tag, fid, at, count):
        data = fid.open.read(at, count)
        if data is None:
            self.waiting[tag] = fid, asyncio.ensure_future(self.wait(tag, at, count, fid.open.read_again, fid.open.news, fid.open.news.wait()))
        else:
            self.reply(Tread + 1, tag, struct.pack("<I", len(data)) + data)

    async def wait(self, tag, at, count, read_again, bell, news):
        """Answers a read once there is something. Who cancels this answers in its place."""
        try:
            while True:
                await news
                data = read_again(at, count)
                if data is not None:
                    self.reply(Tread + 1, tag, struct.pack("<I", len(data)) + data)
                    break
                news = bell.wait()
        except (Refused, sqlite3.Error) as error:
            self.refuse(tag, error)
        self.waiting.pop(tag, None)

    def shut(self, fid, whole):
        for tag in [tag for tag, waits in self.waiting.items() if waits[0] is fid]:
            self.waiting.pop(tag)[1].cancel()
            self.refuse(tag, refused(errno.EBADF))
        if fid.open:
            fid.open.close(whole and not fid.lacks)

    def release(self):
        """Lets go of all that is open, as the connection ends or begins again."""
        for _, task in self.waiting.values():
            task.cancel()
        fids, self.fids, self.waiting = self.fids, {}, {}
        for fid in fids.values():
            with contextlib.suppress(Refused, sqlite3.Error):
                self.shut(fid, False)

    async def run(self, reader):
        try:
            while True:
                size, kind, tag = struct.unpack("<IBH", await reader.readexactly(7))
                if not 7 <= size <= self.msize:
                    return
                self.take(kind, tag, await reader.readexactly(size - 7))
        except (Garbled, OSError, asyncio.IncompleteReadError):
            pass  # this connection is over, and the others go on
        finally:
            self.release()
            self.writer.close()


async def serve(root, path, ready=lambda: None):
    """Serves the files of the folder `root` at the Unix socket `path`, until a signal comes."""
    loop, over, writers = asyncio.get_running_loop(), asyncio.Event(), set()

    async def connected(reader, writer):
        writers.add(writer)
        await Session(root, writer).run(reader)
        writers.discard(writer)

    for number in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        if signal.getsignal(number) != signal.SIG_IGN:  # nohup has SIGHUP ignored
            loop.add_signal_handler(number, over.set)
    with socket.socket(socket.AF_UNIX) as other:
        try:
            other.connect(str(path))
            raise SystemExit(f"{path}: another service is there already")
        except (FileNotFoundError, ConnectionRefusedError):
            pass
        except OSError as error:
            raise SystemExit(f"{path}: {error}")
    with contextlib.suppress(FileNotFoundError):
        path.unlink()
    server = await asyncio.start_unix_server(connected, path, limit=1 << 20)
    ready()
    await over.wait()
    server.close()
    for writer in list(writers):
        writer.transport.abort()
    with contextlib.suppress(FileNotFoundError):
        path.unlink()


async def main(watcher):
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "cosmic"
    for name in ("", "agent", "srv"):
        (state / name).mkdir(0o700, parents=True, exist_ok=True)
    path, host = state / "srv/claude.sock", socket.gethostname().partition(".")[0]

    def ready():
        print(f"Claude Code is served at {path}. To have it at /n/{host} of another computer, run there:\n\n"
              "    mkdir -p ~/.local/state/cosmic/srv\n"
              f"    ssh -N -o StreamLocalBindUnlink=yes -L ~/.local/state/cosmic/srv/{host}.sock:{path} {host}\n\n"
              f"and in cosmic sh: mount ~/.local/state/cosmic/srv/{host}.sock /n/{host}\n", flush=True)

    service = Service(state / "agent/claude.db", watcher)
    try:
        await serve(service.root, path, ready)
    finally:
        await service.end()


# What each file is. It is the text of cosmic's own service, and a test compares the two.
README = """\
An agent that answers texts: each conversation with it is a folder.

# Files

    clone        the `ctl` of a new conversation: each open takes an id, which the first line has. The conversation is
                 kept from the first setting, file or text on. Without one, it is gone when the service ends
    archive/     the conversations that `archive` took out of the listing. `ID/` has their files too
    ID/ctl       the settings and the commands
    ID/status    a JSON object. `state` is `idle`, `works`, or `waits` while a call waits for a yes. `turn` is the
                 number of the last text in the log. `waiting` is how many texts wait for their turn
    ID/as/NAME   a `cons` for the one called NAME, which is any name. The log has the name as `by`. A later read gives
                 the answer to the last text of that name, so writers that share a conversation do not get each
                 other's answers. Nothing checks the name
    ID/mcp       for the program that gives the agent the tools of a machine, once the setting `tools` has `machine`.
                 That program opens it to read and to write before it writes the text, and is an MCP server: a JSON
                 object on each line, the requests in what it reads, and its answers in what it writes. A read waits.
                 A second program that opens the file takes its place, and the first one then reads the end. Without
                 such a program, a call fails, and says why
    ID/cons      takes a text for the agent, and gives the answer as it comes, then the end. The text is whole when
                 the writer closes the file or reads from it. The read fails if the answer did. A program that
                 only reads gets the answer to the last text that came by `cons` since the service started
    ID/files/    the images of the conversation. Takes a file with any name. A text with the Markdown image link
                 `![](files/shot.png)` gives the agent that image, so write the file first. The agent gets what the
                 file has when its turn comes to the text, so give each image a new name. An image that a tool gives
                 the agent is here too, and `log` has such a link to it
    ID/log       all that happened, a JSON object on each line. It only grows, and ends as any file does
    ID/event     a read waits until `log` has grown to N bytes, and gives {"file":"log","size":N} on a line. It ends if
                 the conversation is deleted
    event        a read waits for the next change of a conversation, and gives {"id":ID,"op":"new"} on a line. An `op` is
                 `new`, `del`, `closed` after `archive`, and `open` once a text has brought it back
    confirm      the calls that wait for a yes, of all conversations: a JSON object {talk, id, name, input} on each
                 line, where `talk` is the conversation. A read then waits for the next call. Takes `allow ID CALL` and
                 `deny ID CALL WORDS`. The first answer counts. After a write, a read gives the calls that still wait
                 again

`rm -r ID` ends the answer, and deletes the conversation with its log. It cannot be undone. What the agent itself keeps
elsewhere stays.

A read of `event` or `confirm` waits, so a `grep -r` over them does not end. A conversation goes on when nobody reads. It
has one answer at a time, and more texts wait for their turn.

# The lines of ID/ctl

A read gives the id, then a line `NAME VALUE` for each setting, with no VALUE if it has none. A write takes such lines too, without the id. A setting counts from the next answer that begins, also for a text that waits.

    model NAME      the model that answers, in the agent's own words. The agent chooses if it is empty
    effort NAME     how much the agent thinks, in its own words for that
    tools WORDS     `own` is the tools that the agent brings, and `none` is no tools. `machine` is those of the
                    program that has `ID/mcp` open. An agent can take fewer of these words
    dir PATH        the folder where the agent works, on its own computer

A write takes these commands too, which have no words:

    stop            ends the answer. The texts that wait get none
    clear           ends the answer as `stop` does, and the agent forgets the conversation. The log keeps it
    archive         takes the conversation out of the listing. The next text brings it back

# The lines of ID/log

Each has `line` (from 1), `turn` (the number of the text that it is about, from 1), `at` (the time) and `kind`:

    ask {text, by}                   a text for the agent, once its turn comes. `by` is there if the writer gave a
                                     name. A text that `stop` took away is here too, with an `end` right after it
    reply {text}                     a piece of the answer
    call {id, name, input}           the agent uses a tool
    question {id, name, input}       the call `id` waits for `allow` or `deny`
    decision {id, allowed}           someone wrote `allow` or `deny` for it
    result {id, text, is_error}      what the tool gave
    usage {model, input, output, cache_read, cache_write, cost_usd, context, held}
                                     what the answer used of one model, in tokens and in dollars at the list price,
                                     and how many tokens the model can hold. `held` is how many the conversation has
                                     after the last request. What is not known is left out. An
                                     answer that used more models has a line for each. One that ended early can
                                     have none
    end {why}                        the answer is over. `why` is there only if it failed or was stopped

# Examples

Start a conversation, and ask. Open `clone` once, to read the id and to write the settings:

    { read id; echo effort high >&0; } <> clone
    echo 'What is in this folder?' > $id/cons
    cat $id/cons

Follow a conversation without polling: open `event`, read `log` to its end, and read on from there after each line of
`event`.
"""

if __name__ == "__main__":
    argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter).parse_args()
    asyncio.run(main(Watcher()))
