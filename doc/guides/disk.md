# serve a disk to a machine

A disk is a Unix socket that speaks 9P2000.L, the file protocol of Plan 9
as Linux has it. A cosmic machine mounts each disk at `/n/NAME`, as Plan 9
does. Its programs then use the files as any others: they read and write
at any offset, make, rename and remove files, lock them, and keep SQLite
databases in them. This guide says how to give a machine a disk, and what
a server of a disk answers. [disk.py](disk.py) is a complete server, in
Python with only its standard library.

## give a machine a disk

`cosmic machine --disk PATH` gives the machine one more disk, and you can
repeat it. `PATH` is one of these:

- a socket `NAME.sock`, which another program serves;
- a volume `NAME.db` ([`cosmic.volume`]). The machine starts a
  `cosmic disk` for it, which serves the volume at a socket of its own;
- a folder. Each `NAME.db` and `NAME.sock` in it is a disk. The machine
  looks at the folder each second: a disk that comes is mounted, and a
  disk that goes is taken away. Programs that run already see the change
  too, at their next use of a path in `/n`.

```text
cosmic disk notes.db notes.sock
cosmic machine --disk notes.sock
```

`cosmic disk FILE.db [SOCKET]` serves a volume until its standard input
ends. It prints where it listens. The socket has mode 0600.

## serve or mount a disk in a program

A Teal program does the same with [`cosmic.disk`]:

- `Disk.serve(SOCKET, volume)` serves a volume that it opened;
- `Directory.listen(SOCKET, at)` serves files that its functions say, as
  [`cosmic.directory`] has them;
- `Disk.mount(SOCKET, DIRECTORY)` mounts any disk, for the program and
  the programs that it starts.

## give the app a disk

The app of use.cosmic.as on a Mac has two folders of disks:

- the folder `n` in the folder of the environment. Put `NAME.db` or
  `NAME.sock` there;
- the names that programs offer to the host. A program offers a disk by
  listening at `NAME.disk.sock` in the sockets folder,
  `~/.local/state/cosmic-host/sockets` ([host.md](host.md#more-sockets)).
  When the app opens it, the bytes of the connection are 9P2000.L.

In both cases the app has the disk at `/n/NAME` while the machine runs.

```text
python3 disk.py ~/notes --offer notes
```

## the protocol

A disk speaks a part of 9P2000.L. Each message is its size in 4 bytes
(the size counts itself), its type in 1 byte, its tag in 2 bytes, and
its fields. Integers are little-endian. A string is its length in 2
bytes and its bytes. A qid is a type of 1 byte, a version of 4 bytes and
a path of 8 bytes. The path is the number of the file: the client keeps
it as the number of the open file, so it must stay the same while the
file lives.

An error is `Rlerror` with Linux's errno. Send Linux's numbers, also on
a Mac: `ENOENT` is 2, `EEXIST` is 17, `EOPNOTSUPP` is 95.

### the messages

The client asks one message at a time on a connection, and waits for its
answer. Each process of the client has a connection of its own. So a
server can answer the messages of a connection one after another, as
disk.py does.

| message | what the client asks |
| --- | --- |
| `Tversion` | `msize` and `9P2000.L`. Answer with your `msize`, at most the client's. A new `Tversion` starts the session again. |
| `Tattach` | the root, at fid 0, with the attach name `""`. |
| `Twalk` | at most 16 names. 0 names makes a copy of the fid. |
| `Tgetattr` | all the fields. The client reads mode, size, nlink, mtime and ctime. |
| `Tsetattr` | the mode, the size, or the mtime. |
| `Tlopen` | Linux's flags: `O_RDONLY` 0, `O_WRONLY` 1, `O_RDWR` 2, `O_TRUNC` 0o1000, `O_APPEND` 0o2000, `O_DIRECTORY` 0o200000. |
| `Tlcreate` | a file, with `O_CREAT` and `O_EXCL`. The fid is the new file's, open, after it. |
| `Tmkdir`, `Tsymlink`, `Treadlink` | directories and links. |
| `Tmknod` | a named pipe. A server can refuse it. |
| `Treaddir` | the names of a directory. The offset of the next call is that of the last entry. `.` and `..` can be there or not. |
| `Tread`, `Twrite` | at any offset. A fid opened with `O_APPEND` writes at the end, whatever the offset. |
| `Tfsync` | a sync. Linux adds a field `datasync` of 4 bytes, and the client of cosmic does not. |
| `Tunlinkat`, `Trenameat` | removes and renames. `AT_REMOVEDIR` is 0x200. A rename replaces what is at the new name. |
| `Tlock`, `Tgetlock` | locks; see below. |
| `Txattrwalk` | the extensions of cosmic; see below. Answer `ENODATA` to have none. |
| `Tclunk` | the end of a fid. |

A server can answer `EOPNOTSUPP` to all others, such as `Tauth`, `Tlink`
and `Txattrcreate`. The client of cosmic does not send `Tread` on a
directory, `Tremove`, or `Tflush`.

### the session

One connection is one session. Its fids and its locks belong to it. When
the connection ends, the server clunks its fids and lets go of its
locks, also those that the program did not let go of, because it was
killed.

### locks

The client sends two kinds of `Tlock`. Neither has the flag that waits:
answer `LOCK_BLOCKED` (1) at once, and the client asks again.

- A lock of the whole file, start 0 and length 0, is a flock: a shared
  lock is `RDLCK` (0), and an exclusive one is `WRLCK` (1).
- Any other is a POSIX lock of a range, for SQLite. SQLite locks the
  bytes of its unix VFS: PENDING at 0x40000000, RESERVED at the byte
  after it, and 510 bytes of SHARED after that. The owner is the pair of
  `proc_id` and `client_id`: each connection of SQLite has a `proc_id`
  of its own.

`Tgetlock` of a `WRLCK` on the byte RESERVED asks whether any holds
RESERVED. Answer with the type of the lock that is in the way, or
`UNLCK` (2) for none.

An `UNLCK` of the whole file lets go of both kinds for its owner, as
SQLite's unix VFS lets go of all its locks so. Two kinds of lock in one
table work too: a lock of the whole file then keeps SQLite out. disk.py
keeps the two apart, as cosmic does.

### SQLite on a disk

SQLite works on a disk with a rollback journal, the default: two
programs on two machines can write one database at once. A program that
is killed leaves a hot journal, and the next program rolls it back.

A write-ahead log needs memory that both programs share, and a socket
cannot carry that. So `PRAGMA journal_mode=WAL` works only after
`PRAGMA locking_mode=EXCLUSIVE`, for one program at a time.

### the extensions of cosmic

All of them use messages of 9P2000.L, and all are optional. A server
without them is a disk all the same.

- The extended attribute `"cosmic.disk"` of the root holds lines that say
  what the server does. `error`: it has `cosmic.error`. `whole`: each
  file is read and written whole, as the files of [`cosmic.directory`].
  `env NAME`: the server wants the variable NAME of each session.
- The extended attribute `cosmic.error` holds the words of the last
  write, fsync, clunk or rename that failed with no errno. Such a
  failure is `EIO`. A program then reads the words as its error, such as
  `no such command: bad`.
- The attach names of cosmic make other kinds of connection:
  - `"cosmic.env"`, and a line `NAME=VALUE` for each variable that the
    server wants: the files for those values.
  - `"cosmic.stream"`, a line of the path of a named pipe, and the lines of
    the variables. After `Rattach`, the connection is the bytes of the
    stream, and no messages.
  - `"cosmic.changes"`. After `Rattach`, the server sends the byte `c`
    after each change of a file. The client then asks again what it
    watches.

  In a line, a backslash is `\\` and a newline is `\n`. A server without
  these answers `EOPNOTSUPP` to an attach name that begins with
  `cosmic.`. Then a program cannot watch the files of the disk, and a
  named pipe of the disk does not open.

### limits

A message has at most 16 MiB. The client asks for an `msize` of 1 MiB
and 4 KiB more. A socket of a disk has mode 0600 in a folder of this
user: the server does not ask who connects.

## the disk in Python

[disk.py](disk.py) serves a folder of this computer. It needs Python 3.9
or later, and no package:

```text
python3 disk.py FOLDER SOCKET
python3 disk.py FOLDER --offer NAME
```

The first serves the folder at the socket, for `cosmic machine --disk
SOCKET`. The second listens at `NAME.disk.sock` in the sockets folder, for
the app.

It has none of the extensions of cosmic. It keeps the locks itself, for
its clients. So two machines that run SQLite on one database of the
folder agree, but a program of this computer that opens the database
directly does not see their locks.

## a tree in Python

[tree.py](tree.py) serves files that are not a folder of this computer,
such as the records of a service. A program gives it a tree: an object
with `lookup`, `entries`, `stat`, `read`, `save`, `create`, `mkdir`,
`remove` and `rename`, as the head of tree.py says. Each file is read and
written whole, and the disk says `whole` and `error`. So a save that the
tree refuses with `Failed(words)` fails in the machine with those words.
On such a disk, the machine keeps a temporary file, and a new file whose
name begins with `.`, until a rename gives it another name. The tree then
gets the whole file under that name, as an editor meant it, and never
sees the temporary one.

```text
python3 tree.py SOCKET
python3 tree.py --offer NAME
```

These serve a tree in memory, in which a file named `*.json` holds only
JSON. A program of its own imports tree.py and offers its tree with the
other names that it offers:

```text
import tree
tree.offer({"notes.disk": tree.serving(Notes()), "agent-notes": serve_agent})
```

`offer` listens at `NAME.sock` in the sockets folder for each name, so a
host that starts later has them too. disk.py uses the messages of tree.py,
its `listen` and its `offer`.

[`cosmic.directory`]: ../../cosmic/directory.tl
[`cosmic.disk`]: ../../cosmic/disk.tl
[`cosmic.volume`]: ../../cosmic/volume.tl
