#!/usr/bin/env python3
"""A disk for a cosmic machine: a folder of this computer, served in 9P2000.L.

    python3 disk.py FOLDER SOCKET        serves FOLDER at the Unix socket SOCKET
    python3 disk.py FOLDER --offer NAME  offers FOLDER to the host as NAME.disk, in the sockets folder

`cosmic machine --disk SOCKET` then has the folder at /n/NAME. With
--offer, a host or `cosmic machine --to` gives it to the app of
use.cosmic.as, which has it at /n/NAME too. doc/guides/disk.md is the
protocol. This server has only the standard library of Python 3.9 or
later, and none of the extensions of cosmic. Its messages of 9P, and the
way to offer it, are those of tree.py, next to this file.

Locks are kept here, for the clients of this server: a whole-file
Tlock (start 0, length 0) is a flock, and any other is a POSIX lock of
a range. So two clients of SQLite agree, but a program of this
computer that opens the files itself does not see them.
"""

import os
import stat
import struct
import sys
import threading

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))

from tree import (  # noqa: E402
    EBADF, EINVAL, ELOOP, ENODATA, ENOTDIR, EOPNOTSUPP, Refused, Server, linux, listen, offer, serve,
)

# Linux's flags of an open.
O_ACCMODE, O_CREAT, O_EXCL, O_TRUNC, O_APPEND = 0o3, 0o100, 0o200, 0o1000, 0o2000
AT_REMOVEDIR = 0x200
# Tsetattr's fields.
SET_MODE, SET_SIZE, SET_ATIME, SET_MTIME, SET_ATIME_SET, SET_MTIME_SET = 0x1, 0x8, 0x10, 0x20, 0x80, 0x100
# Tlock's types and answers.
RDLCK, WRLCK, UNLCK = 0, 1, 2
LOCK_SUCCESS, LOCK_BLOCKED = 0, 1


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


class Session(Server):
    """One connection: its fids, and the answer to each message."""

    def __init__(self, root, conn):
        super().__init__(conn)
        self.root = root
        self.fids = {}

    def end(self):
        for number in list(self.fids):
            self.clunk(number)
        LOCKS.release(id(self))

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


def main():
    words = sys.argv[1:]
    if len(words) == 2 and not words[1].startswith("--"):
        root = os.path.abspath(words[0])
        listen(lambda conn: Session(root, conn), words[1])
    elif len(words) == 3 and words[1] == "--offer":
        root = os.path.abspath(words[0])
        offer({words[2] + ".disk": lambda conn: serve(Session(root, conn))})
    else:
        sys.exit("usage: disk.py FOLDER SOCKET | disk.py FOLDER --offer NAME")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
