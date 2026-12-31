#!/usr/bin/env python3
"""A disk for a cosmic machine whose files are not a folder of this computer: a tree, served in 9P2000.L.

    python3 tree.py SOCKET        serves a tree in memory at the Unix socket SOCKET
    python3 tree.py --offer NAME  offers it to the host as NAME.disk, in the sockets folder

A program that has files of its own (a service, a database, a list)
gives them to the machine as a tree: an object with the methods below.
This file speaks 9P2000.L for it, as doc/guides/disk.md says. Each file
is read and written whole: an open reads all of the file, writes change
a copy in memory, and fsync or the last clunk give the copy to the tree.
The root's extended attribute "cosmic.disk" says `whole` and `error`, so
the machine reports the words of a save that failed.

A tree has these methods (a node is any object of the tree):

  root()                       the root node
  lookup(dir, name)            the node of `name` in `dir`, or raise Refused(ENOENT)
  entries(dir)                 [(name, node)] of `dir`
  stat(node)                   a Stat
  read(node)                   (bytes, base): the file, and what save gets back
  save(node, data, base)       stores the file, and returns the next base;
                               raise Failed(words) where it cannot
  create(dir, name)            a new empty file (save makes it)
  mkdir(dir, name)             a new directory
  remove(dir, name)            removes the node at `name`
  rename(dir, name, into, to)  moves the node, and replaces what is at `to`
  lock                         a lock that each message holds

Memory, below, is a tree; disk.py serves a folder with the same parts:
the messages of 9P (pack, unpack, Server), listen, and offer. A program
offers a socket to a host of the page (doc/guides/host.md) by listening
at NAME.sock in the sockets folder, ~/.local/state/cosmic-host/sockets.

Standard library only; Python 3.9 or later.
"""

import atexit
import errno
import json
import os
import signal
import socket
import struct
import sys
import threading
import time

VERSION = "9P2000.L"
NOFID = 0xFFFFFFFF
MOST = 1 << 24
SOCKETS = "~/.local/state/cosmic-host/sockets"

# Linux's numbers of the errnos, which 9P2000.L sends; EIO for any other.
LINUX = {
    "EPERM": 1, "ENOENT": 2, "EINTR": 4, "EIO": 5, "EBADF": 9, "EAGAIN": 11, "ENOMEM": 12,
    "EACCES": 13, "EBUSY": 16, "EEXIST": 17, "EXDEV": 18, "ENOTDIR": 20, "EISDIR": 21,
    "EINVAL": 22, "EFBIG": 27, "ENOSPC": 28, "EROFS": 30, "ENAMETOOLONG": 36, "ENOSYS": 38,
    "ENOTEMPTY": 39, "ELOOP": 40, "ENODATA": 61, "EPROTO": 71, "EOPNOTSUPP": 95,
}
EPERM, ENOENT, EIO, EBADF, EACCES, EEXIST, ENOTDIR, EISDIR, EINVAL = 1, 2, 5, 9, 13, 17, 20, 21, 22
ELOOP, ENOTEMPTY, ENODATA, EPROTO, EOPNOTSUPP = 40, 39, 61, 71, 95

# Linux's flags of an open.
O_ACCMODE, O_CREAT, O_EXCL, O_TRUNC, O_APPEND = 0o3, 0o100, 0o200, 0o1000, 0o2000
# Tsetattr's fields.
SET_MODE, SET_SIZE, SET_ATIME, SET_MTIME, SET_ATIME_SET, SET_MTIME_SET = 0x1, 0x8, 0x10, 0x20, 0x80, 0x100
# Tlock's types and answers.
RDLCK, WRLCK, UNLCK = 0, 1, 2
LOCK_SUCCESS, LOCK_BLOCKED = 0, 1

# What the root's "cosmic.disk" says: files are whole, and a failure has words.
ABOUT = b"whole\nerror\n"

# The format of each message after its head, by its type. Twalk and Rwalk
# have lists, and are made by hand.
FORMATS = {
    7: "I", 8: "I", 9: "IIQQQQQQI", 12: "II", 13: "BIQI", 14: "IsIII", 15: "BIQI",
    16: "IssI", 17: "BIQ", 18: "IsIII", 19: "BIQ", 20: "IIs", 21: "", 22: "I", 23: "s",
    24: "IQ", 25: "QBIQIIIQQQQQQQQQQQQQQQ", 26: "IIIIIQQQQQ", 27: "", 30: "IIs", 31: "Q",
    40: "IQI", 41: "S", 50: "I", 51: "", 52: "IBIQQIs", 53: "B", 54: "IBQQIs", 55: "BQQIs",
    72: "IsII", 73: "BIQ", 74: "IsIs", 75: "", 76: "IsI", 77: "", 100: "Is", 101: "Is",
    102: "IssI", 103: "BIQ", 104: "IIssI", 105: "BIQ", 108: "H", 109: "", 116: "IQI",
    117: "S", 118: "IQS", 119: "I", 120: "I", 121: "", 122: "I", 123: "",
}


def pack(fmt, values):
    """Returns `values` packed as `fmt` says: s is a string of 2 bytes' length, S of 4."""
    out = []
    for code, value in zip(fmt, values):
        if code in "sS":
            data = value.encode() if isinstance(value, str) else value
            out.append(struct.pack("<H" if code == "s" else "<I", len(data)) + data)
        else:
            out.append(struct.pack("<" + code, value))
    return b"".join(out)


def unpack(fmt, body):
    """Returns the values in `body` as `fmt` says, and the bytes after them."""
    values, at = [], 0
    for code in fmt:
        if code in "sS":
            size = 2 if code == "s" else 4
            (length,) = struct.unpack_from("<H" if size == 2 else "<I", body, at)
            data = body[at + size:at + size + length]
            if len(data) != length:
                raise ValueError("cut")
            values.append(data.decode("utf-8", "surrogateescape") if code == "s" else data)
            at += size + length
        else:
            values.append(struct.unpack_from("<" + code, body, at)[0])
            at += struct.calcsize("<" + code)
    return values, body[at:]


def frame(kind, tag, body):
    return struct.pack("<IBH", len(body) + 7, kind, tag) + body


def receive(conn, count):
    """Returns `count` bytes of `conn`, or None at its end."""
    parts = []
    while count > 0:
        part = conn.recv(min(count, 1 << 20))
        if not part:
            return None
        parts.append(part)
        count -= len(part)
    return b"".join(parts)


class Refused(Exception):
    """A request that is answered with Rlerror of Linux's errno `ecode`."""

    def __init__(self, ecode):
        super().__init__(f"errno {ecode}")
        self.ecode = ecode


class Failed(Exception):
    """A change that the tree could not make: EIO, with `words` in cosmic.error."""

    def __init__(self, words):
        super().__init__(words)
        self.words = words


def linux(error):
    """Returns Linux's errno for the OSError `error`."""
    return LINUX.get(errno.errorcode.get(error.errno or 0, ""), EIO)


def log(words):
    print(f"{os.path.basename(sys.argv[0] or 'tree.py')}: {words}", file=sys.stderr, flush=True)


class Server:
    """One connection, one session of 9P2000.L. A kind of server gives answer(kind, values, rest), which
    returns the type of the reply and its values, and end(), which lets go of the session's fids and locks."""

    def __init__(self, conn):
        self.conn = conn
        self.msize = 8192
        # The words of the last change that failed, which the root's "cosmic.error" has.
        self.error = ""

    def answer(self, kind, values, rest):
        raise Refused(EOPNOTSUPP)

    def end(self):
        pass

    def reply(self, kind, tag, values):
        if kind == 111:
            body = struct.pack("<H", len(values)) + b"".join(struct.pack("<BIQ", *q) for q in values)
        else:
            body = pack(FORMATS[kind], values)
        self.conn.sendall(frame(kind, tag, body))

    def serve(self):
        """Answers each message on the connection, one after another, until it ends."""
        agreed = False
        try:
            while True:
                head = receive(self.conn, 4)
                if head is None:
                    return
                (size,) = struct.unpack("<I", head)
                if size < 7 or size > MOST:
                    return
                rest = receive(self.conn, size - 4)
                if rest is None:
                    return
                kind, tag = struct.unpack_from("<BH", rest)
                body = rest[3:]
                if kind == 100:  # Tversion: a new version starts the session again.
                    msize, version = unpack("Is", body)[0]
                    self.end()
                    # The answer is at most what the client asked for; a message too small for a walk is refused.
                    self.msize = min(msize, MOST)
                    agreed = version.startswith(VERSION) and self.msize >= 4096
                    self.reply(101, tag, [self.msize, VERSION if agreed else "unknown"])
                    continue
                try:
                    if not agreed:
                        raise Refused(EPROTO)
                    if kind == 110:
                        fid, newfid, count = struct.unpack_from("<IIH", body)
                        names, at = [], 10
                        for _ in range(count):
                            (length,) = struct.unpack_from("<H", body, at)
                            names.append(body[at + 2:at + 2 + length].decode("utf-8", "surrogateescape"))
                            at += 2 + length
                        values, extra = [fid, newfid], names
                    elif kind in FORMATS and kind % 2 == 0:
                        values, extra = unpack(FORMATS[kind], body)
                    else:
                        raise Refused(EOPNOTSUPP)
                    answers, answer = self.answer(kind, values, extra)
                    self.reply(answers, tag, answer)
                except Refused as refused:
                    self.reply(7, tag, [refused.ecode])
                except Failed as failed:
                    self.error = failed.words
                    self.reply(7, tag, [EIO])
                except OSError as error:
                    self.reply(7, tag, [linux(error)])
                except (ValueError, struct.error):
                    self.reply(7, tag, [EINVAL])
        except OSError:
            return
        finally:
            self.end()
            self.conn.close()


def serve(server):
    """Runs `server`, a Server, on a thread of its own."""
    threading.Thread(target=server.serve, daemon=True).start()


def listening(path):
    """A listener at the Unix socket `path`, in place of a socket file that is there. Only this user can connect.
    A path too long for a socket is bound by its name, from its folder."""
    if os.path.exists(path):
        os.unlink(path)
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    if len(os.fsencode(path)) < 100:
        listener.bind(path)
    else:
        here = os.getcwd()
        os.chdir(os.path.dirname(path) or ".")
        try:
            listener.bind(os.path.basename(path))
        finally:
            os.chdir(here)
    os.chmod(path, 0o600)
    listener.listen()
    return listener


def listen(make, path):
    """Serves each connection to the Unix socket `path` with make(conn), a Server. Says `path` when it listens."""
    listener = listening(path)
    print(path, flush=True)
    while True:
        conn, _ = listener.accept()
        serve(make(conn))


def offer(names, folder=None):
    """Offers `names` ({name: take(conn)}) to the hosts of the page until the program ends: listens at
    NAME.sock in the sockets folder, `folder` or SOCKETS, and calls take for each connection there. take
    must return soon. A host has each name while its socket file is there, also one that starts later.
    The folder must be private to this user, as each socket in it goes to the page."""
    folder = os.path.expanduser(folder or SOCKETS)
    os.makedirs(folder, 0o700, exist_ok=True)
    st = os.stat(folder)
    if st.st_uid != os.getuid() or st.st_mode & 0o022:
        raise PermissionError(f"{folder} is not private to this user")
    # All are bound before any connection is served, as a long path binds from its folder.
    listeners = []
    for name, take in names.items():
        path = os.path.join(folder, name + ".sock")
        listeners.append((listening(path), take))
        atexit.register(lambda path=path: os.path.exists(path) and os.unlink(path))

    def accept(listener, take):
        while True:
            conn, _ = listener.accept()
            take(conn)

    for listener, take in listeners:
        threading.Thread(target=accept, args=(listener, take), daemon=True).start()
    # So that the socket files go also at a SIGTERM, but not where SIGTERM is ignored, as nohup has it.
    if threading.current_thread() is threading.main_thread() and signal.getsignal(signal.SIGTERM) == signal.SIG_DFL:
        def end(*_):
            signal.signal(signal.SIGTERM, signal.SIG_IGN)  # a second one, as to the whole group, ends nothing more
            sys.exit()

        signal.signal(signal.SIGTERM, end)
    log(f"offers {' and '.join(names)} in {folder}")
    while True:
        time.sleep(3600)


# -- a tree


class Stat:
    def __init__(self, ino, is_dir, size=0, mtime_ns=0, mode=None):
        self.ino = ino
        self.is_dir = is_dir
        self.size = size
        self.mtime_ns = mtime_ns or time.time_ns()
        self.mode = mode if mode is not None else (0o40755 if is_dir else 0o100644)

    def qid(self):
        return (0x80 if self.is_dir else 0, (self.mtime_ns // 1000) & 0xFFFFFFFF, self.ino)


class Fid:
    def __init__(self, node, parent=None, name=""):
        self.node = node
        self.parent = parent    # (dir node, name) where the walk came from, for a create
        self.name = name
        self.entries = None
        self.data = None        # the file, as this fid has it, once open
        self.base = None        # what the tree said with the data it read
        self.dirty = False
        self.appends = False
        self.xattr = None       # the bytes of an extended attribute


class Session(Server):
    """A session of the tree `tree`: its fids, and the answer to each message, each with the tree's lock."""

    def __init__(self, tree, conn):
        super().__init__(conn)
        self.tree = tree
        self.fids = {}

    def fid(self, number):
        f = self.fids.get(number)
        if f is None:
            raise Refused(EBADF)
        return f

    def flush(self, f):
        """Gives the tree what `f` wrote."""
        if f.dirty and f.data is not None:
            f.base = self.tree.save(f.node, bytes(f.data), f.base)
            f.dirty = False

    def clunk(self, number):
        f = self.fids.pop(number, None)
        if f is not None:
            self.flush(f)

    def end(self):
        with self.tree.lock:
            for number in list(self.fids):
                try:
                    self.clunk(number)
                except (Refused, Failed, OSError) as e:
                    log(f"a write was lost at the end of a session: {e}")

    def answer(self, kind, values, rest):
        with self.tree.lock:
            return self.answer_held(kind, values, rest)

    def answer_held(self, kind, values, rest):
        tree = self.tree
        if kind == 108:  # Tflush
            return 109, []
        if kind == 104:  # Tattach
            fid, _afid, _uname, aname, _n = values
            if aname.startswith("cosmic."):
                raise Refused(EOPNOTSUPP)
            self.fids.pop(fid, None)
            root = tree.root()
            self.fids[fid] = Fid(root)
            return 105, list(tree.stat(root).qid())
        if kind == 102:  # Tauth
            raise Refused(EOPNOTSUPP)
        if kind == 120:  # Tclunk: the fid goes, also where its save fails.
            self.fid(values[0])
            self.clunk(values[0])
            return 121, []
        f = self.fid(values[0])
        if kind == 110:  # Twalk
            newfid, names = values[1], rest
            node, parent, name, qids = f.node, f.parent, f.name, []
            for n in names:
                if n in ("", ".", "..") or "/" in n:
                    if not qids:
                        raise Refused(EINVAL)
                    return 111, qids
                try:
                    if not tree.stat(node).is_dir:
                        raise Refused(ENOTDIR)
                    child = tree.lookup(node, n)
                except Refused:
                    if not qids:
                        raise
                    return 111, qids
                parent, name, node = (node, n), n, child
                qids.append(tree.stat(node).qid())
            if newfid != values[0]:
                self.fids.pop(newfid, None)
            self.fids[newfid] = Fid(node, parent, name)
            return 111, qids
        if kind == 30:  # Txattrwalk
            name = values[2]
            if f.node is not tree.root():
                raise Refused(ENODATA)
            if name == "cosmic.disk":
                data = ABOUT
            elif name == "cosmic.error":
                data = self.error.encode()
            else:
                raise Refused(ENODATA)
            x = Fid(f.node)
            x.xattr = data
            self.fids.pop(values[1], None)
            self.fids[values[1]] = x
            return 31, [len(data)]
        if kind == 8:  # Tstatfs
            return 9, [0x01021997, 4096, 1 << 20, 1 << 19, 1 << 19, 1 << 20, 1 << 19, 0, 255]
        if kind == 24:  # Tgetattr
            st = tree.stat(f.node)
            size = len(f.data) if f.data is not None else st.size
            sec, ns = st.mtime_ns // 10**9, st.mtime_ns % 10**9
            nlink = 2 if st.is_dir else 1
            return 25, [0x7FF, *st.qid(), st.mode, os.getuid(), os.getgid(), nlink, 0,
                        size, 4096, (size + 511) // 512, sec, ns, sec, ns, sec, ns, 0, 0, 0, 0]
        if kind == 26:  # Tsetattr: a size changes the file; a mode or a time is kept as it is.
            valid, size = values[1], values[5]
            if valid & SET_SIZE:
                if tree.stat(f.node).is_dir:
                    raise Refused(EISDIR)
                if f.data is None:
                    data, base = tree.read(f.node)
                    data = bytearray(data[:size].ljust(size, b"\0"))
                    tree.save(f.node, bytes(data), base)
                else:
                    del f.data[size:]
                    f.data.extend(b"\0" * (size - len(f.data)))
                    f.dirty = True
            return 27, []
        if kind == 12:  # Tlopen
            return 13, [*self.open(f, values[1]), 0]
        if kind == 14:  # Tlcreate: the fid is the new file's after it.
            _, name, flags, _mode, _gid = values
            if not tree.stat(f.node).is_dir:
                raise Refused(ENOTDIR)
            node = tree.create(f.node, name)
            f.parent, f.name, f.node = (f.node, name), name, node
            f.data, f.base, f.dirty, f.entries = bytearray(), None, True, None
            f.appends = bool(flags & O_APPEND)
            return 15, [*tree.stat(node).qid(), 0]
        if kind == 72:  # Tmkdir
            return 73, list(tree.stat(tree.mkdir(f.node, values[1])).qid())
        if kind == 40:  # Treaddir
            if f.entries is None or values[1] == 0:
                f.entries = sorted(tree.entries(f.node), key=lambda e: e[0])
            out, at, room = [], values[1], values[2]
            for name, node in f.entries[values[1]:]:
                st = tree.stat(node)
                data = name.encode("utf-8", "surrogateescape")
                entry = struct.pack("<BIQQBH", *st.qid(), at + 1, 4 if st.is_dir else 8, len(data)) + data
                if sum(map(len, out)) + len(entry) > room:
                    break
                out.append(entry)
                at += 1
            return 41, [b"".join(out)]
        if kind == 116:  # Tread
            data = f.xattr if f.xattr is not None else f.data
            if data is None:
                raise Refused(EBADF)
            at, count = values[1], min(values[2], self.msize - 24)
            return 117, [bytes(data[at:at + count])]
        if kind == 118:  # Twrite
            if f.data is None:
                raise Refused(EBADF)
            at, data = (len(f.data) if f.appends else values[1]), values[2]
            if at > len(f.data):
                f.data.extend(b"\0" * (at - len(f.data)))
            f.data[at:at + len(data)] = data
            f.dirty = True
            return 119, [len(data)]
        if kind == 50:  # Tfsync
            self.flush(f)
            return 51, []
        if kind == 76:  # Tunlinkat
            tree.remove(f.node, values[1])
            return 77, []
        if kind == 74:  # Trenameat
            into = self.fid(values[2])
            tree.rename(f.node, values[1], into.node, values[3])
            return 75, []
        if kind == 52:  # Tlock: nothing here shares the files, so each lock is had.
            return 53, [LOCK_SUCCESS]
        if kind == 54:  # Tgetlock
            _, _type, start, length, proc_id, client_id = values
            return 55, [UNLCK, start, length, proc_id, client_id]
        raise Refused(EOPNOTSUPP)

    def open(self, f, flags):
        st = self.tree.stat(f.node)
        if st.is_dir:
            f.entries = None
            return st.qid()
        if flags & O_TRUNC:
            f.data, f.base = bytearray(), self.tree.read(f.node)[1]
            f.dirty = True
        else:
            data, f.base = self.tree.read(f.node)
            f.data, f.dirty = bytearray(data), False
        f.appends = bool(flags & O_APPEND)
        return st.qid()


def serving(tree):
    """The take(conn) of `tree`, for offer: it serves the connection as a session of the tree."""
    return lambda conn: serve(Session(tree, conn))


class Memory:
    """A tree in memory: a directory is a dict of its nodes, and a file is a bytearray. A file whose name ends
    with `.json` holds only JSON, and a save says why it does not, as a tree of a service would. (cosmic keeps a
    temporary file, and a new one whose name begins with `.`, until a rename names it: the save of the named
    file is the one that fails.)"""

    def __init__(self):
        self.lock = threading.Lock()
        self.top = {}
        self.inos = {}

    def ino(self, node):
        return self.inos.setdefault(id(node), len(self.inos) + 1)

    def root(self):
        return self.top

    def lookup(self, folder, name):
        if name not in folder:
            raise Refused(ENOENT)
        return folder[name]

    def entries(self, folder):
        return list(folder.items())

    def stat(self, node):
        return Stat(self.ino(node), isinstance(node, dict), 0 if isinstance(node, dict) else len(node))

    def read(self, node):
        if isinstance(node, dict):
            raise Refused(EISDIR)
        return bytes(node), None

    def save(self, node, data, base):
        for name in [name for folder in self.folders() for name, n in folder.items() if n is node][:1]:
            if name.endswith(".json"):
                try:
                    json.loads(bytes(data) or b"null")
                except ValueError as e:
                    raise Failed(f"{name} is not JSON: {e}") from None
        node[:] = data
        return None

    def folders(self):
        out, todo = [], [self.top]
        while todo:
            folder = todo.pop()
            out.append(folder)
            todo += [n for n in folder.values() if isinstance(n, dict)]
        return out

    def create(self, folder, name):
        if name in folder:
            raise Refused(EEXIST)
        folder[name] = bytearray()
        return folder[name]

    def mkdir(self, folder, name):
        if name in folder:
            raise Refused(EEXIST)
        folder[name] = {}
        return folder[name]

    def remove(self, folder, name):
        node = self.lookup(folder, name)
        if isinstance(node, dict) and node:
            raise Refused(ENOTEMPTY)
        del folder[name]

    def rename(self, folder, name, into, to):
        node = self.lookup(folder, name)
        if isinstance(into.get(to), dict) and into[to]:
            raise Refused(ENOTEMPTY)
        del folder[name]
        into[to] = node


def main():
    words = sys.argv[1:]
    tree = Memory()
    if len(words) == 1 and not words[0].startswith("--"):
        listen(lambda conn: Session(tree, conn), words[0])
    elif len(words) == 2 and words[0] == "--offer":
        offer({words[1] + ".disk": serving(tree)})
    else:
        sys.exit("usage: tree.py SOCKET | tree.py --offer NAME")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
