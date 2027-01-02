--- Test instruments, as the core provides them (core/testing.h). Every
--- core has every member, but only the checked core's instruments
--- instrument: in any other, each raises "only the checked core has
--- test instruments". The exceptions are the raw calls a sandbox's own
--- setup makes (`mount`, `umount2`, [`pivot_root`], `unshare`, `setns`, `chroot`), the
--- socket calls ([`abstract_listen`], [`abstract_connect`],
--- [`unbound_socket`], [`path_connect`], [`loopback_reach`]), [`path_attribute`], [`path_watch`],
--- [`sysv_make`], [`sysv_remove`],
--- [`vector_kernel`], [`with_thread`], [`start_memory`],
--- [`process_seen`], [`swap_call`] and [`entropy_source`], which are
--- real in every core. `configuration` says which core is running,
--- "sanitized" for the checked one.
--- @kind binding

local record testing
  --- The running core's configuration: "sanitized" for the checked one.
  configuration: string

  --- Grants the next `after` growing allocations and refuses every one
  --- past them, until [`allow_allocations`]: a refused one raises "not
  --- enough memory" wherever Lua asked for it. The core's own C heap
  --- (core/memory.h) draws from the same count, and a refusal there is
  --- the NULL its caller must handle. With `once`, only the one
  --- allocation after them is refused (and, when it is Lua's, the retry
  --- Lua makes of it after a collection), and every later one granted, so what
  --- code does after it handles a refusal runs as it would.
  fail_allocations: function(after: integer, once?: boolean)

  --- Grants every allocation again, and returns how many were refused
  --- since [`fail_allocations`], Lua's and the C heap's together, and how
  --- many were granted.
  allow_allocations: function(): integer, integer

  --- How many statements are prepared and not yet finalized, across
  --- every database the store searches.
  open_statements: function(): integer

  --- Counts every open descriptor, excluding the census's own directory
  --- descriptor. Uses /proc/self/fd on Linux and /dev/fd on macOS; raises
  --- when the directory cannot be enumerated.
  open_descriptors: function(): integer

  --- Sets SO_NOSIGPIPE on a socket, to test a received or inherited
  --- channel that did not come from this core. False, error and errno
  --- on failure; false and ENOSYS where the platform has no option.
  socket_sigpipe: function(fd: integer, enabled: boolean): (true) | (false, string, integer)

  --- Empties this process's capability bounding set, so that a program it
  --- executes has none, as root too, and is held to files' modes. False, error and errno on failure; false and
  --- ENOSYS off Linux.
  drop_capabilities: function(): (true) | (false, string, integer)

  --- Sends repeated rights above the public batch limit, to test cleanup
  --- against a hostile sender. Count is 1 through 253; false, error and
  --- errno on a runtime failure. Only the checked core implements it.
  socket_send_rights: function(fd: integer, descriptor: integer, count: integer): (true) | (false, string, integer)

  --- The bytes, then the blocks, live on the core's own C heap: what
  --- its C allocated through core/memory.h and has not yet freed, and
  --- what zstd allocates through it.
  c_heap: function(): integer, integer

  --- Arms the fault point `point` (core/fault.h) to fail once, after
  --- letting `skip` calls through it (default 0); with no `point`,
  --- disarms. Either way, returns whether the point armed before was
  --- left unfired. Each point makes
  --- its call report a failure of its own shape instead of
  --- being made. "readdir_d_type" is passed once per entry [`sys.readdir`]
  --- or [`sys.linked_names`] lists, and makes that entry's type unknown,
  --- as a filesystem that does not say leaves it, so the entry is asked
  --- with an lstat.
  --- "renameat" fails a rename and "write" a [`sys.write`] as a full disk
  --- would (ENOSPC), and "pread" a [`sys.pread`] as a failing disk would
  --- (EIO). "rename_new" has a [`sys.rename_new`] go without the host's
  --- own move, as on a file system that lacks it, and "rename_new_no_link"
  --- fails it (EOPNOTSUPP), as on one that takes no hard link in its
  --- place either. "spawn_pair_room" leaves an unveiled start no room to record
  --- its init, as a nested start that took the last would (core/spawn.c).
  --- "map_root" refuses a start by root of a user namespace not the host's
  --- the map of its root, as the kernel does once it gave CAP_SETFCAP up,
  --- so the child's user stays unmapped and its start fails
  --- (core/sandbox_root.c).
  --- "TIOCSWINSZ" fails a [`sys.setwinsize`] (EIO), and "restore_dumpable"
  --- a start as this process is made dumpable, or not, again (EPERM,
  --- core/spawn.c), as "abandon_start" does, leaving its sandbox to be
  --- reaped by a later start or wait. While databases are recorded ([`record_databases`]), "database_write" fails a
  --- write of SQLite's as a full disk would, and "database_sync", "database_truncate" and "database_delete" fail one
  --- sync, truncation and removal as a broken one would.
  fail_at: function(point?: string, skip?: integer): boolean

  --- Arms the fault point `point` as [`fail_at`] does, to swap the files that the paths `one` and `other` name
  --- (RENAME_EXCHANGE), once, rather than to fail: the call it guards then goes on. It stands for a program that
  --- writes beside this one at the worst moment. [`fail_at()`] disarms it, and returns whether it was left unfired. A swap
  --- the kernel refuses leaves both names as they were. Two points fail nothing, and are for this alone, each passed
  --- once per path of an unveiled start: "grant_walked", as this process has walked the path to its file
  --- (core/spawn_root.c), in the order the paths were given, and "bind_opened", as the child holds that file and has made
  --- no place for it (core/sandbox_root.c), in the order they are placed, a shorter place first. Raises off Linux.
  exchange_at: function(point: string, one: string, other: string, skip?: integer)

  --- The most bytes the Lua allocator and the core's own C heap
  --- (core/memory.h and AWS-LC's blocks; not sqlite's or libc's
  --- own) gained together since the mark was reset, and what they have
  --- gained now, which is below 0 where more was freed than made; with
  --- `reset`, or on the first call, the mark starts again from 0. It
  --- counts through the state's allocator, so it needs no hook.
  heap_peak: function(reset?: boolean): integer, integer

  --- How many stores of a request's own roots (`opts.roots`, `opts.ca`) core/trust.c has read, each the first time
  --- those exact roots were asked for, or again once dropped for newer ones.
  chosen_reads: function(): integer

  --- How many certificates the store core/trust.c keeps for `pem`, a request's own roots as PEM, holds, or nil where it
  --- makes none: no certificate, a block that is not one, or PEM it cannot read to the end.
  chosen_store: function(pem: string): integer?

  --- The running executable's path, as the core finds it for itself
  --- when given a buffer of `room` bytes (1 to 4096), or nil when it
  --- says the path does not fit.
  executable_path: function(room: integer): string?

  --- Whether `text`, a /proc/<pid>/mountinfo, lists the filesystem on
  --- `device` ("major:minor", as its third field writes it) as mounted
  --- with local_lock "flock" or "all" among the filesystem's own
  --- options: what [`sys.flock_kind`] asks of an NFS file's mount.
  mountinfo_local_flock: function(text: string, device: string): boolean

  --- The int8 dot product that [`cosmic.vector`]'s `"int8"` corpus scores
  --- with, real in every core: "generic", or on x86_64 "avx512_vnni" or
  --- "avx_vnni", the widest the CPU has until told otherwise. Given a
  --- name, switches to it and returns it; raises on an unknown name or
  --- one this CPU lacks. The sums are exact integers, so no kernel
  --- changes a result: this is for tests that compare them.
  vector_kernel: function(name?: string): string

  --- Where AWS-LC seeds its random generator, real in every core: "os"
  --- (the kernel's getrandom or getentropy, which every cosmic build
  --- uses) or "cpu jitter" (AWS-LC's jitter entropy, which
  --- internal/build/vendor_libs.zig turns off). For a test that holds the seed to the kernel's.
  entropy_source: function(): string

  --- Calls `f` while this process has a second thread, which does
  --- nothing but wait for `f` to end, every signal blocked; it has ended
  --- by the time this returns `f`'s results or raises what `f` raised.
  --- Real in every core, for a test of what a second thread refuses
  --- (`fork`).
  with_thread: function<T>(f: function(): T): T

  --- The bytes another process of the user reads of this one's start,
  --- real in every core: Linux's /proc/self/environ, or macOS's
  --- KERN_PROCARGS2 of its own pid (its arguments, then its
  --- environment). For a test that a secret moved off that memory
  --- (Env.hide, cosmic/env.tl) is no longer there. Nil, why and the
  --- errno where it cannot be read.
  start_memory: function(): (string) | (nil, string, integer)

  --- What this process learns of the process `pid` by asking the system,
  --- real in every core: the path of its program (macOS's proc_pidpath,
  --- Linux's /proc/<pid>/exe), or nil, why and the errno; and whether a
  --- listing of every pid (proc_listallpids, Linux's /proc) names it. For
  --- a test that a Seatbelt profile hides other processes.
  process_seen: function(pid: integer): string?, string?, integer?, boolean

  --- Puts these in the place of the functions of the same names of
  --- [`cosmic.sys`], until [`release_waits`]; real in every core. Raises where some are in place
  --- already. For [`cosmic.clock.testing`]. Code that took one of the
  --- functions in a local before keeps the host's.
  hold_waits: function(
    clock_gettime: function(clock: integer): (integer) | (nil, string, integer),
    nanosleep: function(ns: integer): (true) | (false, string, integer),
    poll: function(fds: {integer}, events: {integer}, timeout_ms: integer): ({integer}) | (nil, string, integer),
    epoll_wait: function(epfd: integer, timeout_ms: integer): ({integer}) | (nil, string, integer))

  --- The last call of a system table that failed because this system has
  --- no such call, as a page has no `mkfifo`, since the last time this was
  --- asked: real in the core of wasm, and nil in every other, where a
  --- kernel's ENOSYS is that kernel's to explain. With it, whether cosmic goes
  --- on without that call, as without `copy_file_range`.
  absent_call: function(): string?, boolean

  --- Puts back the functions [`hold_waits`] took out.
  release_waits: function()

  --- With true, every database opened from here goes through a VFS that notes what SQLite changes on disk; with
  --- false, none any more, and what was noted is dropped (core/database_record.c).
  record_databases: function(on: boolean)

  --- What SQLite changed on disk since the last call, in order, as [`string.pack`]'s "<c1 i8 i8 i8 s4" writes each
  --- change: its kind, the file's device and inode, a number and bytes. "c" is a file made, of the permission bits
  --- and the path given; "w" bytes written at an offset; "t" a size set; "s" a sync, and "l" one that failed, so that
  --- what it was to keep is lost; "d" the file at a path removed, with its directory synced where the number is not 0.
  database_changes: function(): string
  --- Puts `call` in the place of [`cosmic.sys`]'s own function `name`, and returns the one that was there, which the
  --- caller puts back; real in every core. Raises where there is none. Code that took the function in a local before
  --- keeps the host's.
  swap_call: function(name: string, call: any): any

  --- Whether this process has a child it has not reaped, running or
  --- ended; real in every core. It reaps none.
  has_child: function(): boolean

  --- The calls a sandbox's own setup makes, made raw in every core (not
  --- instruments), so a test can ask whether a program inside one is
  --- refused them: each returns true, or false, a message and the
  --- errno, and ENOSYS off Linux.

  --- mount(2): `source`, `fstype` and `data` may be nil, for none, and
  --- `flags` is Linux's MS_* bits.
  mount: function(source: string?, target: string, fstype: string?, flags: integer,
    data?: string): (true) | (false, string, integer)

  --- umount2(2), with Linux's MNT_* and UMOUNT_* `flags`.
  umount2: function(target: string, flags: integer): (true) | (false, string, integer)

  --- pivot_root(2): `new_root` becomes the root of the mount namespace,
  --- and the old one is mounted at `put_old`, beneath it.
  pivot_root: function(new_root: string, put_old: string): (true) | (false, string, integer)

  --- unshare(2), with Linux's CLONE_* `flags`.
  unshare: function(flags: integer): (true) | (false, string, integer)

  --- setns(2): joins the namespace descriptor `fd` refers to, of the
  --- CLONE_NEW* kind `nstype` names, or of any kind for 0.
  setns: function(fd: integer, nstype: integer): (true) | (false, string, integer)

  --- chroot(2), then chdir("/") where it succeeds.
  chroot: function(path: string): (true) | (false, string, integer)

  --- A unix stream socket listening at the Linux abstract name `name`
  --- (1 to 107 bytes; the call puts the leading NUL before them): its descriptor, which the
  --- caller closes; or nil, a message and the errno. cosmic.net
  --- reaches no abstract name, so this is how a test plays a host
  --- service (D-Bus, X11) a sandboxed program must not reach.
  abstract_listen: function(name: string): (integer) | (nil, string, integer)

  --- Connects a unix stream socket to the abstract name `name` and
  --- closes it again; or, given `fd`, connects that unbound unix stream
  --- socket ([`unbound_socket`]), which stays the caller's: true, or
  --- false, a message and the errno.
  abstract_connect: function(name: string, fd?: integer): (true) | (false, string, integer)

  --- A socket made and left unbound, close-on-exec: `kind` "unix" is a
  --- unix stream socket, "tcp" and "udp" an IPv4 one. A test hands it to
  --- a program whose promises let it make no socket, to ask what holds
  --- a descriptor handed in. Its descriptor, which the caller closes; or
  --- nil, a message and the errno (ENOSYS off Linux).
  unbound_socket: function(kind: string): (integer) | (nil, string, integer)

  --- Connects the unbound unix stream socket `fd` ([`unbound_socket`]),
  --- which stays the caller's, to the socket file at `path`: true, or
  --- false, a message and the errno (ENOSYS off Linux).
  path_connect: function(fd: integer, path: string): (true) | (false, string, integer)

  --- Reaches port `port` of 127.0.0.1 through the IPv4 socket `fd`
  --- ([`unbound_socket`]), which stays the caller's: a stream socket
  --- connects, a datagram socket sends one byte. True, or false, a
  --- message and the errno (ENOSYS off Linux).
  loopback_reach: function(fd: integer, port: integer): (true) | (false, string, integer)

  --- getxattr(2) with no room for the value: true where the file at `path`
  --- has the extended attribute `name`, or false, a message and the errno
  --- (ENOSYS off Linux).
  path_attribute: function(path: string, name: string): (true) | (false, string, integer)

  --- Makes an inotify(7) watch of the file at `path` and closes it again:
  --- true, or false, a message and the errno (ENOSYS off Linux).
  path_watch: function(path: string): (true) | (false, string, integer)

  --- Makes a System V object for this user alone: of `kind` "shm" shared
  --- memory, "sem" a semaphore, "msg" a message queue. Its id, which the
  --- caller hands [`sysv_remove`], since it outlives the process; or nil, a
  --- message and the errno.
  sysv_make: function(kind: string): (integer) | (nil, string, integer)

  --- Removes the System V object of `kind` that [`sysv_make`] made: true,
  --- or false, a message and the errno.
  sysv_remove: function(kind: string, id: integer): (true) | (false, string, integer)
end

return testing
