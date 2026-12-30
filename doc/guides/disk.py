#!/usr/bin/env python3
"""A disk for a cosmic machine: a folder of this computer, served in 9P2000.L.

    python3 disk.py FOLDER SOCKET        serves FOLDER at the Unix socket SOCKET
    python3 disk.py FOLDER --offer NAME  offers FOLDER as NAME.disk at host.sock

`cosmic machine --disk SOCKET` then has the folder at /n/NAME. With
--offer, a host or `cosmic machine --to` gives it to the app of
use.cosmic.as, which has it at /n/NAME too. doc/guides/disk.md is the
protocol. This server has only the standard library of Python 3.9 or
later, and none of the extensions of cosmic.

Locks are kept here, for the clients of this server: a whole-file
Tlock (start 0, length 0) is a flock, and any other is a POSIX lock of
a range. So two clients of SQLite agree, but a program of this
computer that opens the files itself does not see them.
"""

import errno
import json
import os
import socket
import stat
import struct
import sys
import threading

VERSION = "9P2000.L"
NOFID = 0xFFFFFFFF
MOST = 1 << 24

# Linux's numbers of the errnos, which 9P2000.L sends; EIO for any other.
LINUX = {
    "EPERM": 1, "ENOENT": 2, "EINTR": 4, "EIO": 5, "EBADF": 9, "EAGAIN": 11, "ENOMEM": 12,
    "EACCES": 13, "EBUSY": 16, "EEXIST": 17, "EXDEV": 18, "ENOTDIR": 20, "EISDIR": 21,
    "EINVAL": 22, "EFBIG": 27, "ENOSPC": 28, "EROFS": 30, "ENAMETOOLONG": 36, "ENOSYS": 38,
    "ENOTEMPTY": 39, "ELOOP": 40, "ENODATA": 61, "EPROTO": 71, "EOPNOTSUPP": 95,
}
ENOENT, EIO, EBADF, ENOTDIR, EINVAL, ELOOP, ENODATA, EOPNOTSUPP = 2, 5, 9, 20, 22, 40, 61, 95

# Linux's flags of an open.
O_ACCMODE, O_CREAT, O_EXCL, O_TRUNC, O_APPEND = 0o3, 0o100, 0o200, 0o1000, 0o2000
AT_REMOVEDIR = 0x200
# Tsetattr's fields.
SET_MODE, SET_SIZE, SET_ATIME, SET_MTIME, SET_ATIME_SET, SET_MTIME_SET = 0x1, 0x8, 0x10, 0x20, 0x80, 0x100
# Tlock's types and answers.
RDLCK, WRLCK, UNLCK = 0, 1, 2
LOCK_SUCCESS, LOCK_BLOCKED = 0, 1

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


class Refused(Exception):
    """A request that is answered with Rlerror of Linux's errno `ecode`."""

    def __init__(self, ecode):
        self.ecode = ecode


def linux(error):
    """Returns Linux's errno for the OSError `error`."""
    return LINUX.get(errno.errorcode.get(error.errno or 0, ""), EIO)


def qid(st):
    kind = 0x80 if stat.S_ISDIR(st.st_mode) else 0x02 if stat.S_ISLNK(st.st_mode) else 0
    return (kind, int(st.st_mtime_ns) & 0xFFFFFFFF, st.st_ino)


class Fid:
    def __init__(self, path):
        self.path = path
        self.fd = None
        self.appends = False
        self.entries = None


class Locks:
    """The flocks and the POSIX locks of ranges, of all clients, by the file."""

    def __init__(self):
        self.mutex = threading.Lock()
        # (dev, ino) -> list of [owner, type, start, end]; end None is to the end.
        self.ranges = {}
        # (dev, ino) -> {owner: type}
        self.flocks = {}

    @staticmethod
    def overlaps(start, end, other_start, other_end):
        return (end is None or other_start < end) and (other_end is None or start < other_end)

    def conflict(self, key, owner, kind, start, end):
        for other, other_kind, other_start, other_end in self.ranges.get(key, []):
            if other != owner and (kind == WRLCK or other_kind == WRLCK) and \
                    self.overlaps(start, end, other_start, other_end):
                return other, other_kind, other_start, other_end
        return None

    def set_range(self, key, owner, kind, start, end):
        with self.mutex:
            if kind != UNLCK and self.conflict(key, owner, kind, start, end):
                return False
            kept = []
            for held in self.ranges.get(key, []):
                other, other_kind, other_start, other_end = held
                if other != owner or not self.overlaps(start, end, other_start, other_end):
                    kept.append(held)
                    continue
                # What the new range does not cover stays.
                if other_start < start:
                    kept.append([owner, other_kind, other_start, start])
                if end is not None and (other_end is None or other_end > end):
                    kept.append([owner, other_kind, end, other_end])
            if kind != UNLCK:
                kept.append([owner, kind, start, end])
            self.ranges[key] = kept
            return True

    def get_range(self, key, owner, kind, start, end):
        with self.mutex:
            return self.conflict(key, owner, kind, start, end)

    def set_flock(self, key, owner, kind):
        with self.mutex:
            held = self.flocks.setdefault(key, {})
            if kind == UNLCK:
                held.pop(owner, None)
                return True
            for other, other_kind in held.items():
                if other != owner and (kind == WRLCK or other_kind == WRLCK):
                    return False
            held[owner] = kind
            return True

    def release(self, session):
        """Lets go of every lock of `session`."""
        with self.mutex:
            for key in self.ranges:
                self.ranges[key] = [held for held in self.ranges[key] if held[0][0] != session]
            for held in self.flocks.values():
                for owner in [owner for owner in held if owner[0] == session]:
                    del held[owner]


LOCKS = Locks()


class Session:
    """One connection: its fids, and the answer to each message."""

    def __init__(self, root, conn):
        self.root = root
        self.conn = conn
        self.fids = {}
        self.msize = 8192

    def path_of(self, fid_number):
        fid = self.fids.get(fid_number)
        if fid is None:
            raise Refused(EBADF)
        return fid

    def inside(self, path, name):
        """Returns the path of `name` in the directory `path`. A link is not a way out of the folder: the client
        reads it and walks where it leads."""
        if name in ("", ".", "..") or "/" in name or "\0" in name:
            raise Refused(EINVAL)
        if path != self.root and os.path.islink(path):
            raise Refused(ENOTDIR)
        return os.path.join(path, name)

    def unlinked(self, path):
        """Returns `path`, which must not be a link, as a call that would follow it could lead out of the folder."""
        if path != self.root and os.path.islink(path):
            raise Refused(ELOOP)
        return path

    def clunk(self, number):
        fid = self.fids.pop(number, None)
        if fid is not None and fid.fd is not None:
            os.close(fid.fd)

    def answer(self, kind, values, rest):
        """Returns the type of the reply and its values."""
        if kind == 108:  # Tflush: each answer goes before the next message is read.
            return 109, []
        if kind == 104:  # Tattach
            fid, _afid, _uname, aname, _n_uname = values
            # The extensions of cosmic are not here, so a client goes without them.
            if aname.startswith("cosmic."):
                raise Refused(EOPNOTSUPP)
            self.clunk(fid)
            self.fids[fid] = Fid(self.root)
            return 105, list(qid(os.lstat(self.root)))
        if kind == 102:  # Tauth: this disk needs none.
            raise Refused(EOPNOTSUPP)
        if kind == 120:  # Tclunk
            self.path_of(values[0])
            self.clunk(values[0])
            return 121, []
        fid = self.path_of(values[0])
        if kind == 110:  # Twalk
            newfid, names = values[1], rest
            path, qids = fid.path, []
            for name in names:
                try:
                    path = self.inside(path, name)
                    qids.append(qid(os.lstat(path)))
                except (OSError, Refused) as error:
                    if not qids:
                        raise Refused(linux(error) if isinstance(error, OSError) else error.ecode)
                    return 111, qids
            if newfid != values[0]:
                self.clunk(newfid)
            self.fids[newfid] = Fid(path)
            return 111, qids
        if kind == 8:  # Tstatfs
            fs = os.statvfs(self.root)
            return 9, [0x01021997, fs.f_bsize, fs.f_blocks, fs.f_bfree, fs.f_bavail, fs.f_files,
                       fs.f_ffree, 0, 255]
        if kind == 24:  # Tgetattr
            st = os.lstat(fid.path)
            return 25, [0x7FF, *qid(st), st.st_mode, st.st_uid, st.st_gid, st.st_nlink, 0,
                        st.st_size, 4096, (st.st_size + 511) // 512,
                        int(st.st_atime_ns) // 10**9, int(st.st_atime_ns) % 10**9,
                        int(st.st_mtime_ns) // 10**9, int(st.st_mtime_ns) % 10**9,
                        int(st.st_ctime_ns) // 10**9, int(st.st_ctime_ns) % 10**9, 0, 0, 0, 0]
        if kind == 26:  # Tsetattr
            _, valid, mode, _uid, _gid, size, atime, atime_ns, mtime, mtime_ns = values
            if valid & SET_MODE:
                os.chmod(self.unlinked(fid.path), mode & 0o7777)
            if valid & SET_SIZE:
                os.truncate(self.unlinked(fid.path), size)
            if valid & (SET_ATIME | SET_MTIME):
                st = os.lstat(fid.path)
                at = atime * 10**9 + atime_ns if valid & SET_ATIME_SET else st.st_atime_ns
                mt = mtime * 10**9 + mtime_ns if valid & SET_MTIME_SET else st.st_mtime_ns
                os.utime(fid.path, ns=(at, mt), follow_symlinks=False)
            return 27, []
        if kind == 12:  # Tlopen
            return 13, [*self.open(fid, values[1]), 0]
        if kind == 14:  # Tlcreate: the fid is the new file's after it.
            _, name, flags, mode, _gid = values
            path = self.inside(fid.path, name)
            os.close(os.open(path, os.O_CREAT | (os.O_EXCL if flags & O_EXCL else 0) | os.O_RDONLY | os.O_NOFOLLOW,
                             mode & 0o7777))
            fid.path = path
            return 15, [*self.open(fid, flags & ~(O_CREAT | O_EXCL)), 0]
        if kind == 72:  # Tmkdir
            path = self.inside(fid.path, values[1])
            os.mkdir(path, values[2] & 0o7777)
            return 73, list(qid(os.lstat(path)))
        if kind == 16:  # Tsymlink
            path = self.inside(fid.path, values[1])
            os.symlink(values[2], path)
            return 17, list(qid(os.lstat(path)))
        if kind == 22:  # Treadlink
            return 23, [os.readlink(fid.path)]
        if kind == 40:  # Treaddir: the offset of an entry is the number of those before it, and itself.
            if fid.entries is None or values[1] == 0:
                fid.entries = sorted(os.listdir(self.unlinked(fid.path)))
            out, at = [], values[1]
            for name in fid.entries[values[1]:]:
                try:
                    st = os.lstat(os.path.join(fid.path, name))
                except OSError:
                    at += 1
                    continue
                kind_of = 4 if stat.S_ISDIR(st.st_mode) else 10 if stat.S_ISLNK(st.st_mode) else 8
                data = name.encode("utf-8", "surrogateescape")
                entry = struct.pack("<BIQQBH", *qid(st), at + 1, kind_of, len(data)) + data
                if sum(map(len, out)) + len(entry) > values[2]:
                    break
                out.append(entry)
                at += 1
            return 41, [b"".join(out)]
        if kind == 116:  # Tread
            if fid.fd is None:
                raise Refused(EBADF)
            return 117, [os.pread(fid.fd, min(values[2], self.msize - 24), values[1])]
        if kind == 118:  # Twrite: a file opened to append writes at its end.
            if fid.fd is None:
                raise Refused(EBADF)
            data = values[2]
            if fid.appends:
                return 119, [os.write(fid.fd, data)]
            return 119, [os.pwrite(fid.fd, data, values[1])]
        if kind == 50:  # Tfsync
            if fid.fd is not None:
                os.fsync(fid.fd)
            return 51, []
        if kind == 76:  # Tunlinkat
            path = self.inside(fid.path, values[1])
            (os.rmdir if values[2] & AT_REMOVEDIR else os.unlink)(path)
            return 77, []
        if kind == 122:  # Tremove: the fid goes, also if the removal fails.
            path = fid.path
            self.clunk(values[0])
            (os.rmdir if os.path.isdir(path) and not os.path.islink(path) else os.unlink)(path)
            return 123, []
        if kind == 74:  # Trenameat
            into = self.path_of(values[2])
            os.rename(self.inside(fid.path, values[1]), self.inside(into.path, values[3]))
            return 75, []
        if kind == 20:  # Trename
            into = self.path_of(values[1])
            os.rename(fid.path, self.inside(into.path, values[2]))
            return 21, []
        if kind in (52, 54):  # Tlock, Tgetlock
            st = os.lstat(fid.path)
            key = (st.st_dev, st.st_ino)
            if kind == 52:
                _, lock_type, _flags, start, length, proc_id, client_id = values
            else:
                _, lock_type, start, length, proc_id, client_id = values
            owner = (id(self), proc_id, client_id)
            end = None if length == 0 else start + length
            if kind == 54:
                held = None if start == 0 and length == 0 else LOCKS.get_range(key, owner, lock_type, start, end)
                if held is None:
                    return 55, [UNLCK, start, length, proc_id, client_id]
                return 55, [held[1], held[2], 0 if held[3] is None else held[3] - held[2], held[0][1], ""]
            if start == 0 and length == 0:
                got = LOCKS.set_flock(key, owner, lock_type)
                # SQLite lets go of its locks so, as a POSIX lock of the whole file.
                if lock_type == UNLCK:
                    LOCKS.set_range(key, owner, UNLCK, 0, None)
            else:
                got = LOCKS.set_range(key, owner, lock_type, start, end)
            return 53, [LOCK_SUCCESS if got else LOCK_BLOCKED]
        # Txattrwalk: this server has no extended attributes.
        if kind == 30:
            raise Refused(ENODATA)
        raise Refused(EOPNOTSUPP)

    def open(self, fid, flags):
        """Opens the file of `fid` as Linux's `flags` say, and returns its qid."""
        st = os.lstat(fid.path)
        if stat.S_ISDIR(st.st_mode):
            fid.entries = None
            return qid(st)
        if not stat.S_ISREG(st.st_mode):
            raise Refused(EOPNOTSUPP)
        access = flags & O_ACCMODE
        mode = os.O_RDWR if access == 2 else os.O_WRONLY if access == 1 else os.O_RDONLY
        if flags & O_TRUNC:
            mode |= os.O_TRUNC
        if fid.fd is not None:
            os.close(fid.fd)
        fid.fd = os.open(fid.path, mode | os.O_NOFOLLOW | (os.O_APPEND if flags & O_APPEND else 0))
        fid.appends = bool(flags & O_APPEND)
        return qid(os.fstat(fid.fd))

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
                    for number in list(self.fids):
                        self.clunk(number)
                    LOCKS.release(id(self))
                    # The answer is at most what the client asked for; a message too small for a walk is refused.
                    self.msize = min(msize, MOST)
                    agreed = version.startswith(VERSION) and self.msize >= 4096
                    self.reply(101, tag, [self.msize, VERSION if agreed else "unknown"])
                    continue
                try:
                    if not agreed:
                        raise Refused(71)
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
                except OSError as error:
                    self.reply(7, tag, [linux(error)])
                except (ValueError, struct.error):
                    self.reply(7, tag, [EINVAL])
        except OSError:
            return
        finally:
            for number in list(self.fids):
                self.clunk(number)
            LOCKS.release(id(self))
            self.conn.close()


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


def serve(root, conn):
    threading.Thread(target=Session(root, conn).serve, daemon=True).start()


def listen(root, path):
    if os.path.exists(path):
        os.unlink(path)
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(path)
    os.chmod(path, 0o600)
    listener.listen()
    print(path, flush=True)
    while True:
        conn, _ = listener.accept()
        serve(root, conn)


def offer(root, name):
    """Offers the disk as NAME.disk at host.sock, and serves each connection that the host opens."""
    path = os.path.expanduser("~/.local/state/cosmic-host/host.sock")
    control = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    control.connect(path)
    control.sendall((json.dumps({"offers": [name + ".disk"]}) + "\n").encode())
    print(name + ".disk", flush=True)
    for line in control.makefile("rb"):
        asked = json.loads(line)
        if "open" not in asked:
            continue
        conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        conn.connect(path)
        conn.sendall((json.dumps({"opened": asked["open"]}) + "\n").encode())
        serve(root, conn)


def main():
    words = sys.argv[1:]
    if len(words) == 2 and not words[1].startswith("--"):
        listen(os.path.abspath(words[0]), words[1])
    elif len(words) == 3 and words[1] == "--offer":
        offer(os.path.abspath(words[0]), words[2])
    else:
        sys.exit("usage: disk.py FOLDER SOCKET | disk.py FOLDER --offer NAME")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
