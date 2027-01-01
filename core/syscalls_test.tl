--- The syscall table's contract, binding by binding, as core/syscalls.h
--- states it: an argument no correct program passes raises, and a
--- failure a correct caller meets at runtime comes back as `nil` (for a
--- value) or `false` (for an effect), then the error, then the errno.
---
--- Each test calls the C through [`cosmic.sys`] directly rather than
--- through the typed modules above it, so a binding is held to its own
--- promise and not to whatever a wrapper makes of it; so too core/process.h's
--- calls and `digest` and `hmac`, through the raw tables the store hands
--- [`cosmic.child`] and [`cosmic.hash`]. [`sys.exit`] is the one binding with
--- no test here: it ends the process the test runs in.

local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Address = require("cosmic.relay.address")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")
local type raw_process = require("internal.cosmic.process")
local Fake = require("cosmic.fake")
local SyscallsFixture = require("internal.build.syscalls_fixture")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.syscalls_fake")

--- What the syscall table is tested on: /proc. A fake program
--- ([`cosmic.fake`]) is what a child here runs, reading nothing of the system's. The cases
--- that start this program itself to run a chunk, or unveil a child's
--- root -- which a worker that declares neither `lua` nor `nests`
--- cannot (see core/syscalls_tool_test.tl) -- are
--- core/syscalls_tool_test.tl's, and the one that reads the program's
--- own path core/artifact_fd_tool_test.tl's.
Test.policy{
  profiles = { "proc" },
  loopback = { "127.0.0.1" },
}

local process = require("internal.cosmic.process")
local fork_status_of = require("internal.build.fork_fixture").status_of
local cipher = require("internal.cosmic.cipher")
local hash = require("internal.cosmic.hash")

--- A fake program built under `tmp` from internal/build/syscalls_fake.tl, which runs
--- the case its first argument names: a static executable that reads
--- only itself, so one confined needs nothing of the system's own.
local function probe_in(tmp: string): string
  return (assert(Fake.build(tmp .. "/fake", "internal.build.syscalls_fake")))
end

--- Asserts `value, message, number` is the failure shape: `nil` or
--- `false` first, a non-empty message, then a positive errno. The call
--- under test goes last, so every value it returns arrives here.
local function failed(value: any, message: any, number: any)
  assert(value == nil or value == false,
    "a failure must lead with nil or false, not " .. tostring(value))
  assert(type(message) == "string" and message ~= "",
    "a failure must say what went wrong")
  assert(math.type(number) == "integer" and (number as integer) > 0, -- checked: cast_refused
    "a failure must carry its errno, not " .. tostring(number))
end

--- How many values `f` answers when called with `...`: untyped Lua counts them, since a call that answers one of
--- several lists is no value to the checker until its values are bound.
local answers <const> = assert(load("local f = ... return select('#', f(select(2, ...)))", "=answers"))

--- `failed`, and the errno is `errno` in particular.
local function failed_with(errno: integer, value: any, message: any, number: any, _stage?: any)
  failed(value, message, number)
  assert(number == errno, "expected errno " .. tostring(errno) .. ", got " .. tostring(number))
end

--- The file at `path`, or "" where it cannot be read.
local function read_file(path: string): string
  local got, _ = Fs.read(path)
  return (got) or ""
end

--- Asserts calling `fn` with `...` raises rather than returning.
local function raises(fn: any, ...: any): string
  local ok, why = pcall(fn as function(...: any): (any...), ...) -- checked: cast_refused
  assert(not ok, "a degenerate argument must raise")
  return tostring(why)
end

local create = SyscallsFixture.create

--- core_path names the core this process runs, by its real path, and opens nothing: no descriptor is left open past
--- the ones open before it.
local function test_core_path_names_the_running_core_and_opens_nothing()
  local before = assert(sys.dup(0))
  assert(sys.close(before))
  local core = assert(sys.core_path())
  assert(core:sub(1, 1) == "/" and sys.realpath(core) == core, core)
  local st = assert(sys.stat(core))
  assert(st.kind == "file", core)
  local after = assert(sys.dup(0))
  assert(sys.close(after))
  assert(after == before, "a descriptor was left open: " .. tostring(before) .. " then " .. tostring(after))
end

local function test_open_and_close(tmp: string)
  local fd = create(tmp .. "/a")
  local closed, trouble = sys.close(fd)
  assert(closed == true, trouble)
  do
    local got, got_why, got_errno = sys.close(fd)
    failed(got, got_why, got_errno)
  end
end

--- `fd_status` shows O_NONBLOCK as `set_nonblocking` sets it, so a caller can
--- put back what it found, and a closed descriptor fails with its errno.
local function test_fd_status_shows_what_set_nonblocking_set(tmp: string)
  local fd = assert(sys.open(tmp .. "/mode", sys.O_CREAT | sys.O_RDWR, 420))
  assert(((assert(sys.fd_status(fd))) & sys.O_NONBLOCK) == 0)
  assert(sys.set_nonblocking(fd, true))
  assert(((assert(sys.fd_status(fd))) & sys.O_NONBLOCK) ~= 0)
  assert(sys.set_nonblocking(fd, false))
  assert(((assert(sys.fd_status(fd))) & sys.O_NONBLOCK) == 0)
  assert(sys.close(fd))
  local flags, why, errno = sys.fd_status(fd)
  assert(flags == nil and why ~= "" and errno == sys.EBADF, tostring(why))
end

local function test_open_refuses_a_missing_path(tmp: string)
  do
    local got, got_why, got_errno = sys.open(tmp .. "/missing", sys.O_RDONLY)
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
end

local function test_open_exclusive_refuses_an_existing_file(tmp: string)
  local _, _ = sys.close(create(tmp .. "/a"))
  do
    local got, got_why, got_errno = sys.open(tmp .. "/a", sys.O_CREAT | sys.O_EXCL | sys.O_WRONLY)
    failed_with(sys.EEXIST, got, got_why, got_errno)
  end
end

local function test_open_raises_on_a_path_that_is_not_a_string()
  raises(sys.open, {}, sys.O_RDONLY) -- checked: literal_needs_type
end

local function test_write_read_and_seek(tmp: string)
  local fd = create(tmp .. "/a")
  assert(sys.write(fd, "hello, world") == 12)
  assert(sys.lseek(fd, 0, sys.SEEK_SET) == 0)
  assert(sys.read(fd, 5) == "hello")
  assert(sys.read(fd, 100) == ", world")
  assert(sys.read(fd, 100) == "", "end of file is an empty string")
  assert(sys.lseek(fd, 0, sys.SEEK_END) == 12)
  assert(sys.lseek(fd, -5, sys.SEEK_CUR) == 7)
  local _, _ = sys.close(fd)
end

--- A write from an index of its string, and of at most a count, writes
--- that part as it stands; one past the end writes nothing.
local function test_write_from_an_index_and_of_a_count(tmp: string)
  local fd = create(tmp .. "/a")
  assert(sys.write(fd, "hello, world", 8) == 5)
  assert(sys.write(fd, "hello, world", 1, 5) == 5)
  assert(sys.write(fd, "hello, world", 6, 100) == 7)
  assert(sys.write(fd, "hello, world", 13) == 0)
  assert(sys.write(fd, "hello, world", 3, 0) == 0)
  assert(sys.write(fd, "abc", nil, 2) == 2)
  assert(sys.pread(fd, 100, 0) == "worldhello, worldab")
  raises(sys.write, fd, "abc", 0)
  raises(sys.write, fd, "abc", 5)
  raises(sys.write, fd, "abc", -1)
  raises(sys.write, fd, "abc", 1, -1)
  raises(sys.write, fd, "abc", math.maxinteger)
  raises(sys.write, fd, "abc", math.mininteger)
  raises(sys.write, fd, "abc", 1.5)
  assert(sys.write(fd, "xyz", nil, nil) == 3)
  assert(sys.write(fd, "xyz", 2, math.maxinteger) == 2)
  assert(sys.pread(fd, 100, 19) == "xyzyz")
  local _, _ = sys.close(fd)
end

local function test_read_zero_bytes_is_an_empty_string(tmp: string)
  local fd = create(tmp .. "/a")
  assert(sys.read(fd, 0) == "")
  local _, _ = sys.close(fd)
end

local function test_read_and_write_fail_on_a_closed_descriptor(tmp: string)
  local fd = create(tmp .. "/a")
  local _, _ = sys.close(fd)
  do
    local got, got_why, got_errno = sys.read(fd, 1)
    failed(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.write(fd, "x")
    failed(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.pread(fd, 1, 0)
    failed(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.lseek(fd, 0, sys.SEEK_SET)
    failed(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.fstat(fd)
    failed(got, got_why, got_errno)
  end
end

local function test_read_raises_on_a_negative_count(tmp: string)
  local fd = create(tmp .. "/a")
  raises(sys.read, fd, -1)
  raises(sys.pread, fd, -1, 0)
  raises(sys.pread, fd, 1, -1)
  local _, _ = sys.close(fd)
end

local function test_pread_reads_at_an_offset_without_moving(tmp: string)
  local fd = create(tmp .. "/a")
  local _, _ = sys.write(fd, "0123456789")
  assert(sys.pread(fd, 3, 4) == "456")
  assert(sys.pread(fd, 10, 8) == "89", "a read past the end is short")
  assert(sys.pread(fd, 1, 100) == "")
  assert(sys.lseek(fd, 0, sys.SEEK_CUR) == 10, "pread leaves the offset alone")
  local _, _ = sys.close(fd)
end

--- copy_file_range moves both offsets past what it copied, says 0 at the end of the file it reads, and gives a failure
--- its errno; a system without it says ENOSYS.
local function test_copy_file_range_copies_from_and_to_the_offsets(tmp: string)
  local from, to = create(tmp .. "/from"), create(tmp .. "/to")
  assert(sys.write(from, "0123456789"))
  assert(sys.write(to, "ab"))
  assert(sys.lseek(from, 4, sys.SEEK_SET))
  raises(sys.copy_file_range, from, to, -1)
  local copied, why, errno = sys.copy_file_range(from, to, 3)
  if copied == nil and errno == sys.ENOSYS then
    assert(why ~= "")
  else
    assert(copied == 3, tostring(why))
    assert(sys.lseek(from, 0, sys.SEEK_CUR) == 7 and sys.lseek(to, 0, sys.SEEK_CUR) == 5)
    -- Past what is left, and past an int.
    assert(sys.copy_file_range(from, to, 1 << 40) == 3)
    assert(sys.copy_file_range(from, to, 1 << 40) == 0, "the end of the file")
    assert(sys.pread(to, 100, 0) == "ab456789")
    local reader = assert(sys.open(tmp .. "/to", sys.O_RDONLY))
    local none, trouble, number = sys.copy_file_range(from, reader, 1)
    failed_with(sys.EBADF, none, trouble, number)
    assert(sys.close(reader))
  end
  assert(sys.close(from))
  assert(sys.close(to))
end

local function test_a_read_larger_than_any_buffer(tmp: string)
  local fd = create(tmp .. "/a")
  local big = string.rep("0123456789abcdef", 16384)
  assert(sys.write(fd, big) == #big)
  assert(sys.pread(fd, #big + 1, 0) == big)
  local _, _ = sys.close(fd)
end

local function test_fstat_and_stat_describe_a_file(tmp: string)
  local fd = create(tmp .. "/a")
  local _, _ = sys.write(fd, "abc")
  local by_fd = assert(sys.fstat(fd))
  local _, _ = sys.close(fd)
  local by_path = assert(sys.stat(tmp .. "/a"))
  for _, st in ipairs({ by_fd, by_path }) do
    assert(st.kind == "file")
    assert(st.size == 3)
    assert(st.nlink == 1)
    assert(st.mtime > 0 and st.mtime_ns >= 0 and st.mtime_ns < 1000000000)
  end
  assert(by_fd.ino == by_path.ino and by_fd.dev == by_path.dev)
  assert(by_fd.uid == by_path.uid and by_fd.gid == by_path.gid)
end

local function test_stat_and_lstat_describe_a_directory(tmp: string)
  -- The runner's tmp is reached through a link, so lstat of a
  -- directory is asked of one made here.
  local dir = tmp .. "/d"
  assert(sys.mkdir(dir))
  assert(assert(sys.stat(dir)).kind == "dir")
  assert(assert(sys.lstat(dir)).kind == "dir")
end

--- Leaves a socket file at `path`: a listener's, moved there, so its
--- close -- which removes the file it made only while its name is
--- still that file -- leaves it.
local function socket_file(path: string)
  local listening = path .. ".listening"
  local listener = assert(Net.listen(Net.unix(listening)))
  assert(sys.rename(listening, path))
  assert(listener:close())
end

--- A socket file, a named pipe and a device are each named for what
--- they are, by the mode's type and the same words on every system,
--- rather than lumped together as "other". No test reaches "block", or
--- a device in a listing: a worker is given no block device, and no
--- directory of the system's to list.
local function test_stat_names_a_socket_a_fifo_and_a_device(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local socket = tmp .. "/socket"
  socket_file(socket)
  local found = assert(sys.lstat(socket)).kind
  assert(found == "socket", found)
  assert(sys.mkfifo(tmp .. "/fifo"))
  found = assert(sys.stat(tmp .. "/fifo")).kind
  assert(found == "fifo", found)
  found = assert(sys.stat("/dev/null")).kind
  assert(found == "char", found)
  local fd = assert(sys.open("/dev/null", sys.O_RDONLY))
  local st = sys.fstat(fd)
  local _, _ = sys.close(fd)
  assert(st ~= nil and st.kind == "char")
end

local function test_stat_and_lstat_refuse_a_missing_path(tmp: string)
  do
    local got, got_why, got_errno = sys.stat(tmp .. "/missing")
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.lstat(tmp .. "/missing")
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
end

--- Each time is whole seconds and the nanoseconds after them, as a
--- Stat reports it; nil seconds leave that time alone, and naming
--- neither, nanoseconds without seconds, or nanoseconds outside
--- [0, 1e9) are mistakes that raise.
local function test_utimensat_sets_either_time_to_the_nanosecond(tmp: string)
  local path = tmp .. "/f"
  assert(sys.close(create(path)))
  assert(sys.utimensat(path, 5, 6, 7, 8))
  local st = assert(sys.stat(path))
  assert(st.atime == 5 and st.atime_ns == 6 and st.mtime == 7 and st.mtime_ns == 8)
  assert(sys.utimensat(path, nil, nil, -1, 999999999))
  st = assert(sys.stat(path))
  assert(st.mtime == -1 and st.mtime_ns == 999999999, tostring(st.mtime) .. "." .. tostring(st.mtime_ns))
  assert(st.atime == 5 and st.atime_ns == 6)
  assert(sys.utimensat(path, 9))
  st = assert(sys.stat(path))
  assert(st.atime == 9 and st.atime_ns == 0 and st.mtime == -1)
  raises(sys.utimensat, path)
  raises(sys.utimensat, path, nil, nil, nil, nil)
  raises(sys.utimensat, path, nil, 5, 7)
  raises(sys.utimensat, path, 1, 1000000000)
  raises(sys.utimensat, path, nil, nil, 1, -1)
  do
    local got, got_why, got_errno = sys.utimensat(tmp .. "/missing", nil, nil, 0)
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
  -- Setting a time is a change of status, which no call can set back:
  -- the change time is the present's, not the modification time given.
  local before = assert(sys.clock_gettime(sys.CLOCK_REALTIME)) // 1000000000 - 1
  assert(sys.utimensat(path, nil, nil, 7, 8))
  st = assert(sys.stat(path))
  assert(st.mtime == 7 and st.ctime >= before and st.ctime_ns >= 0 and
      st.ctime_ns < 1000000000, tostring(st.ctime) .. "." .. tostring(st.ctime_ns))
end

local function test_mkdir_and_rmdir(tmp: string)
  local made, trouble = sys.mkdir(tmp .. "/d")
  assert(made == true, trouble)
  assert(assert(sys.stat(tmp .. "/d")).kind == "dir")
  do
    local got, got_why, got_errno = sys.mkdir(tmp .. "/d")
    failed_with(sys.EEXIST, got, got_why, got_errno)
  end
  local removed, remove_trouble = sys.rmdir(tmp .. "/d")
  assert(removed == true, remove_trouble)
  do
    local got, got_why, got_errno = sys.rmdir(tmp .. "/d")
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
end

local function test_mkdir_takes_a_mode(tmp: string)
  assert(sys.mkdir(tmp .. "/d", 448))
  assert((assert(sys.stat(tmp .. "/d")).mode & 511) == 448)
end

local function test_rmdir_refuses_a_directory_with_entries(tmp: string)
  assert(sys.mkdir(tmp .. "/d"))
  local _, _ = sys.close(create(tmp .. "/d/a"))
  do
    local got, got_why, got_errno = sys.rmdir(tmp .. "/d")
    failed_with(sys.ENOTEMPTY, got, got_why, got_errno)
  end
end

local function test_unlink(tmp: string)
  local _, _ = sys.close(create(tmp .. "/a"))
  local removed, trouble = sys.unlink(tmp .. "/a")
  assert(removed == true, trouble)
  do
    local got, got_why, got_errno = sys.unlink(tmp .. "/a")
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
end

local function test_rename_replaces_the_destination(tmp: string)
  local fd = create(tmp .. "/a")
  local _, _ = sys.write(fd, "new")
  local _, _ = sys.close(fd)
  local _, _ = sys.close(create(tmp .. "/b"))
  local moved, trouble = sys.rename(tmp .. "/a", tmp .. "/b")
  assert(moved == true, trouble)
  do
    local got, got_why, got_errno = sys.stat(tmp .. "/a")
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
  assert(assert(sys.stat(tmp .. "/b")).size == 3)
  do
    local got, got_why, got_errno = sys.rename(tmp .. "/a", tmp .. "/c")
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
end

local function test_rename_new_replaces_nothing(tmp: string)
  local fd = create(tmp .. "/a")
  local _, _ = sys.write(fd, "new")
  local _, _ = sys.close(fd)
  local _, _ = sys.close(create(tmp .. "/b"))
  assert(sys.symlink("nowhere", tmp .. "/link"))
  for _, there in ipairs({ "/b", "/link" }) do
    local got, got_why, got_errno = sys.rename_new(tmp .. "/a", tmp .. there)
    failed_with(sys.EEXIST, got, got_why, got_errno)
  end
  assert(assert(sys.stat(tmp .. "/a")).size == 3 and assert(sys.stat(tmp .. "/b")).size == 0)
  local moved, trouble = sys.rename_new(tmp .. "/a", tmp .. "/c")
  assert(moved == true, trouble)
  assert(assert(sys.stat(tmp .. "/c")).size == 3)
  -- Only the host's own move takes a directory: links cannot stand in for it.
  assert(sys.mkdir(tmp .. "/dir", 448))
  moved, trouble = sys.rename_new(tmp .. "/dir", tmp .. "/moved")
  assert(moved == true, trouble)
  do
    local got, got_why, got_errno = sys.rename_new(tmp .. "/a", tmp .. "/d")
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
end

local function test_chmod(tmp: string)
  local _, _ = sys.close(create(tmp .. "/a"))
  local changed, trouble = sys.chmod(tmp .. "/a", 384)
  assert(changed == true, trouble)
  assert((assert(sys.stat(tmp .. "/a")).mode & 511) == 384)
  do
    local got, got_why, got_errno = sys.chmod(tmp .. "/missing", 384)
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
end

--- chown sets a path's owner and group -- here to what they are, which
--- any owner may -- or leaves either at -1; an id past a 32-bit one's
--- range raises.
local function test_chown(tmp: string)
  local _, _ = sys.close(create(tmp .. "/a"))
  local own = assert(sys.stat(tmp .. "/a"))
  local changed, trouble = sys.chown(tmp .. "/a", own.uid, own.gid)
  assert(changed == true, trouble)
  assert(sys.chown(tmp .. "/a", -1, -1))
  local after = assert(sys.stat(tmp .. "/a"))
  assert(after.uid == own.uid and after.gid == own.gid)
  do
    local got, got_why, got_errno = sys.chown(tmp .. "/missing", own.uid, own.gid)
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
  raises(sys.chown, tmp .. "/a", -2, own.gid)
  raises(sys.chown, tmp .. "/a", own.uid, 4294967295)
end

--- link gives a file a second name that shares its inode and bytes; a name
--- already there is EEXIST, a missing source ENOENT. A link at the source is
--- itself linked, not followed.
local function test_link_names_a_file_twice(tmp: string)
  local fd = assert(create(tmp .. "/a"))
  assert(sys.write(fd, "bytes"))
  local _, _ = sys.close(fd)
  assert(sys.link(tmp .. "/a", tmp .. "/b"))
  local first, second = assert(sys.stat(tmp .. "/a")), assert(sys.stat(tmp .. "/b"))
  assert(first.ino == second.ino and first.dev == second.dev and first.nlink == 2, tostring(first.nlink))
  do
    local got, got_why, got_errno = sys.link(tmp .. "/a", tmp .. "/b")
    failed_with(sys.EEXIST, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.link(tmp .. "/missing", tmp .. "/c")
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
  assert(sys.symlink("a", tmp .. "/ln"))
  assert(sys.link(tmp .. "/ln", tmp .. "/ln2"))
  assert(assert(sys.lstat(tmp .. "/ln2")).kind == "link")
end

--- futimens sets the file a descriptor is open on, whatever its name has
--- become, and leaves the time it is not given.
local function test_futimens_sets_the_file_the_descriptor_holds(tmp: string)
  local path = tmp .. "/f"
  local fd = assert(sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, 0x180))
  assert(sys.rename(path, tmp .. "/moved"))
  assert(sys.futimens(fd, 1000, 7, nil, nil))
  assert(sys.futimens(fd, nil, nil, 2000))
  local st = assert(sys.stat(tmp .. "/moved"))
  assert(st.atime == 1000 and st.atime_ns == 7, tostring(st.atime) .. "." .. tostring(st.atime_ns))
  assert(st.mtime == 2000 and st.mtime_ns == 0, tostring(st.mtime) .. "." .. tostring(st.mtime_ns))
  raises(sys.futimens, fd, nil, nil, nil, nil)
  raises(sys.futimens, fd, nil, nil, 2000, 1000000000)
  assert(sys.close(fd))
  local set, _, errno = sys.futimens(fd, nil, nil, 2000)
  assert(not set and errno == sys.EBADF, tostring(errno))
end

--- lchown acts on a link itself, to what its owner is, or leaves either at
--- -1; an id past a 32-bit one's range raises.
local function test_lchown_changes_the_link_not_its_target(tmp: string)
  local _, _ = sys.close(create(tmp .. "/a"))
  assert(sys.symlink("a", tmp .. "/ln"))
  local own = assert(sys.lstat(tmp .. "/ln"))
  assert(sys.lchown(tmp .. "/ln", own.uid, own.gid))
  assert(sys.lchown(tmp .. "/ln", -1, -1))
  local after = assert(sys.lstat(tmp .. "/ln"))
  assert(after.uid == own.uid and after.gid == own.gid)
  do
    local got, got_why, got_errno = sys.lchown(tmp .. "/missing", own.uid, own.gid)
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
  raises(sys.lchown, tmp .. "/ln", -2, own.gid)
  -- As root the link takes another owner while its target keeps its own: a
  -- call that followed the link would change the target instead.
  if sys.getuid() == 0 then
    assert(sys.lchown(tmp .. "/ln", 12345, 12345))
    local link = assert(sys.lstat(tmp .. "/ln"))
    local target = assert(sys.stat(tmp .. "/a"))
    assert(link.uid == 12345 and link.gid == 12345)
    assert(target.uid == own.uid and target.gid == own.gid)
  end
end

--- dumpable returns whether this process may be dumped, 0, 1 or 2,
--- and sets it to 0 or 1 first where asked; any other value raises. Off
--- Linux it is ENOSYS.
local function test_dumpable()
  local now, trouble, errno = sys.dumpable()
  if now == nil then
    assert(errno == sys.ENOSYS, trouble)
    return
  end
  assert(now == 0 or now == 1 or now == 2, tostring(now))
  if now ~= 2 then assert(sys.dumpable(now) == now) end
  raises(sys.dumpable, 2)
  raises(sys.dumpable, -1)
end

local function test_readdir_lists_entries_without_dot_and_dot_dot(tmp: string)
  assert(sys.mkdir(tmp .. "/d"))
  local _, _ = sys.close(create(tmp .. "/d/a"))
  local _, _ = sys.close(create(tmp .. "/d/.hidden"))
  assert(sys.mkdir(tmp .. "/d/sub"))
  local entries = assert(sys.readdir(tmp .. "/d"))
  local count = 0
  for _ in pairs(entries) do
    count = count + 1
  end
  assert(count == 3, "three entries, got " .. tostring(count))
  assert(entries[".hidden"] == "file" and entries["a"] == "file")
  assert(entries["sub"] == "dir", "each entry says what it is")
  assert(next((assert(sys.readdir(tmp .. "/d/sub")))) == nil)
end

--- A directory under `tmp` holding a file, a directory, a named pipe,
--- a socket file where `socket` says, and a link to each of the first two
--- and to nothing.
local function linked_directory(tmp: string, socket: boolean): string
  local d = tmp .. "/d"
  assert(sys.mkdir(d))
  local _, _ = sys.close(create(d .. "/file"))
  assert(sys.mkdir(d .. "/sub"))
  assert(sys.mkfifo(d .. "/fifo"))
  if socket then socket_file(d .. "/socket") end
  assert(sys.symlink("file", d .. "/to_file"))
  assert(sys.symlink("sub", d .. "/to_dir"))
  assert(sys.symlink("missing", d .. "/dangling"))
  return d
end

--- Checks what readdir returns for [`linked_directory`].
local function names_links_as_links(entries: {string:sys.Kind}, what: string, socket: boolean)
  assert(entries["file"] == "file" and entries["sub"] == "dir", what)
  assert(entries["fifo"] == "fifo", what .. ": a named pipe: " .. tostring(entries["fifo"]))
  if socket then
    assert(entries["socket"] == "socket", what .. ": a socket file: " .. tostring(entries["socket"]))
  end
  assert(entries["to_file"] == "link", what .. ": a link to a file: " .. tostring(entries["to_file"]))
  assert(entries["to_dir"] == "link", what .. ": a link to a directory: " .. tostring(entries["to_dir"]))
  assert(entries["dangling"] == "link", what .. ": a dangling link: " .. tostring(entries["dangling"]))
end

local function test_readdir_names_a_link_as_a_link_whatever_it_leads_to(tmp: string)
  names_links_as_links(assert(sys.readdir(linked_directory(tmp, false))), "readdir", false)
end

--- A socket file in a listing is named a socket.
local function test_readdir_names_a_socket_file_a_socket(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local d = linked_directory(tmp, true)
  names_links_as_links(assert(sys.readdir(d)), "readdir", true)
end

local function test_readdir_refuses_a_missing_path_and_a_file(tmp: string)
  do
    local got, got_why, got_errno = sys.readdir(tmp .. "/missing")
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
  local _, _ = sys.close(create(tmp .. "/a"))
  do
    local got, got_why, got_errno = sys.readdir(tmp .. "/a")
    failed_with(sys.ENOTDIR, got, got_why, got_errno)
  end
end

--- The directories of a directory, and its files of more than one name, whatever they are; no link, and no file of one
--- name.
local function test_linked_names_lists_directories_and_files_of_more_names(tmp: string)
  local d = linked_directory(tmp, false)
  assert(sys.link(d .. "/fifo", d .. "/.fifo-too"))
  assert(sys.link(d .. "/file", tmp .. "/file-too"))
  local found = assert(sys.linked_names(d))
  assert(table.concat(found.dirs, " ") == "sub" and found.untold == 0, table.concat(found.dirs, " "))
  local names: mut {string} = {}
  for _, file in ipairs(found.files) do
    names[#names + 1] = file.name
    local st = assert(sys.lstat(d .. "/" .. file.name))
    assert(file.dev == st.dev and file.ino == st.ino and file.nlink == 2, file.name)
  end
  table.sort(names)
  assert(table.concat(names, " ") == ".fifo-too fifo file", table.concat(names, " "))
end

--- A name the table holds true is left out, whatever it is.
local function test_linked_names_does_not_ask_a_name_to_skip(tmp: string)
  local d = linked_directory(tmp, false)
  assert(sys.link(d .. "/fifo", tmp .. "/fifo-too"))
  assert(sys.link(d .. "/file", tmp .. "/file-too"))
  local found = assert(sys.linked_names(d, { fifo = true, sub = true, none = true, file = false }))
  assert(#found.dirs == 0 and #found.files == 1 and found.files[1]!.name == "file", tostring(#found.files))
end

--- Nor is one in a directory that may not be searched, where asking it would fail.
local function test_linked_names_leaves_a_name_to_skip_that_cannot_be_asked(tmp: string)
  if sys.geteuid() == 0 then Test.skip("root searches every directory") end
  assert(sys.mkdir(tmp .. "/shut"))
  local _, _ = sys.close(create(tmp .. "/shut/a"))
  assert(sys.chmod(tmp .. "/shut", 256))
  local skipped, why = sys.linked_names(tmp .. "/shut", { a = true })
  assert(sys.chmod(tmp .. "/shut", 448))
  assert(skipped ~= nil, why)
  assert(skipped.untold == 0, "the skipped name was asked: " .. tostring(skipped.untold))
end

local function test_linked_names_refuses_a_missing_path_and_a_file(tmp: string)
  local got, got_why, got_errno = sys.linked_names(tmp .. "/missing")
  failed_with(sys.ENOENT, got, got_why, got_errno)
  local _, _ = sys.close(create(tmp .. "/a"))
  got, got_why, got_errno = sys.linked_names(tmp .. "/a")
  failed_with(sys.ENOTDIR, got, got_why, got_errno)
end

--- A directory that may be read but not searched tells its directories alone, and that it could not tell more.
local function test_linked_names_tells_of_a_directory_it_cannot_search(tmp: string)
  if sys.geteuid() == 0 then Test.skip("root searches every directory") end
  assert(sys.mkdir(tmp .. "/d"))
  assert(sys.mkdir(tmp .. "/d/sub"))
  local _, _ = sys.close(create(tmp .. "/d/a"))
  assert(sys.chmod(tmp .. "/d", 256))
  local found, why = sys.linked_names(tmp .. "/d")
  assert(sys.chmod(tmp .. "/d", 448))
  assert(found ~= nil, why)
  assert(found.untold == sys.EACCES and #found.files == 0 and found.dirs[1] == "sub", tostring(found.untold))
end

local function test_chdir_and_getcwd(tmp: string)
  local before = assert(sys.getcwd())
  local resolved = assert(sys.realpath(tmp))
  local moved, trouble = sys.chdir(tmp)
  -- Put the directory back before anything below can raise: every test
  -- after this one runs in this same process.
  local here = sys.getcwd()
  local _, _ = sys.chdir(before)
  assert(moved == true, trouble)
  assert(here == resolved, tostring(here) .. " is not " .. resolved)
  assert(sys.getcwd() == before)
  do
    local got, got_why, got_errno = sys.chdir(tmp .. "/missing")
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
end

local function test_realpath_resolves_dot_and_dot_dot(tmp: string)
  assert(sys.mkdir(tmp .. "/d"))
  local resolved = assert(sys.realpath(tmp))
  assert(resolved:sub(1, 1) == "/", "the resolved path is absolute")
  assert(sys.realpath(tmp .. "/./d/..") == resolved)
  do
    local got, got_why, got_errno = sys.realpath(tmp .. "/missing")
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
end

local function test_mkdtemp_makes_a_fresh_directory(tmp: string)
  local a = assert(sys.mkdtemp(tmp .. "/t-XXXXXX"))
  local b = assert(sys.mkdtemp(tmp .. "/t-XXXXXX"))
  assert(a ~= b, "two directories from one template are distinct")
  assert(a:match("^" .. tmp:gsub("%p", "%%%0") .. "/t%-......$") ~= nil)
  assert(assert(sys.stat(a)).kind == "dir")
end

local function test_mkdtemp_refuses_a_bad_template(tmp: string)
  raises(sys.mkdtemp, tmp .. "/no-placeholder")
  raises(sys.mkdtemp, "XXXXX")
  do
    local got, got_why, got_errno = sys.mkdtemp(tmp .. "/missing/t-XXXXXX")
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
  raises(sys.mkdtemp, string.rep("x", 1 << 16) .. "XXXXXX")
end

--- It returns only when it fails, which is the one way a test can
--- call it and still report.
local function test_execve_fails_for_a_missing_program(tmp: string)
  failed_with(sys.ENOENT, sys.execve(tmp .. "/missing", { "missing" }, {}))
end

--- The numbers that it gives the program name again what they did, closed on exec as before, and no copy stays open.
local function test_a_failed_execve_puts_its_descriptors_back(tmp: string)
  local missing = tmp .. "/missing"
  local one = assert(sys.open(tmp .. "/one", sys.O_RDWR | sys.O_CREAT, 0x180))
  local two = assert(sys.open(tmp .. "/two", sys.O_RDWR | sys.O_CREAT, 0x180))
  local free = assert(sys.dup(one))
  assert(sys.close(free))
  local first, second = assert(sys.fstat(one)).ino, assert(sys.fstat(two)).ino
  failed_with(sys.ENOENT, sys.execve(missing, { "missing" }, {}, { [one] = two, [two] = one, [free] = one }))
  assert(assert(sys.fstat(one)).ino == first and assert(sys.fstat(two)).ino == second)
  assert(sys.fd_flags(one) == sys.FD_CLOEXEC and sys.fd_flags(two) == sys.FD_CLOEXEC)
  do
    local got, got_why, got_errno = sys.fstat(free)
    failed_with(sys.EBADF, got, got_why, got_errno)
  end
  failed_with(sys.EBADF, sys.execve(missing, { "missing" }, {}, { [one] = two, [two] = free }))
  assert(assert(sys.fstat(one)).ino == first)
  assert(sys.dup(one) == free)
  raises(sys.execve, missing, { "missing" }, {}, { [256] = one }) -- checked: literal_needs_type
  raises(sys.execve, missing, { "missing" }, {}, { [-1] = one }) -- checked: literal_needs_type
  raises(sys.execve, missing, { "missing" }, {}, { [3] = -1 }) -- checked: literal_needs_type
  for _, fd in ipairs({ one, two, free }) do
    assert(sys.close(fd))
  end
end

--- Every argv entry and environment name and value is a string already:
--- a number converted where it lay would leave argv pointing at a string
--- nothing holds.
local function test_execve_raises_on_an_entry_that_is_not_a_string(tmp: string)
  local missing = tmp .. "/missing"
  raises(sys.execve, missing, { "missing", 1 }, {}) -- checked: literal_needs_type
  raises(sys.execve, missing, { "missing", 1.5 }, {}) -- checked: literal_needs_type
  raises(sys.execve, missing, { "missing" }, { NAME = 1 })
  raises(sys.execve, missing, { "missing" }, { [1] = "value" })
  raises(sys.execve, missing, { "missing" }, { ["A=B"] = "value" })
  raises(sys.execve, missing, { "missing", "a\0b" }, {}) -- checked: literal_needs_type
end

--- A failed execve leaves this process as it was: SIGPIPE, which it hands
--- the new program at the default, is ignored again here.
local function test_a_failed_execve_keeps_sigpipe_ignored(tmp: string)
  assert(process.ignore_sigpipe())
  failed_with(sys.ENOENT, sys.execve(tmp .. "/missing", { "missing" }, {}))
  local fd = sys.open("/proc/self/status", sys.O_RDONLY)
  if fd == nil then
    Test.skip("this host has no /proc/self/status to ask")
    return
  end
  local status = assert(sys.read(fd, 1 << 16))
  local _, _ = sys.close(fd)
  local ignored = assert(status:match("SigIgn:%s*(%x+)"), status)
  local mask = math.tointeger(tonumber(ignored, 16)) or 0
  assert((mask & (1 << (sys.SIGPIPE - 1))) ~= 0,
    "SIGPIPE is ignored again: " .. ignored)
end

--- A count is what a read may return, not what it allocates: one far
--- past any memory reads a small file, a pipe, and a file that says it
--- is empty (/proc's) whole.
local function test_a_read_of_a_huge_count_answers_what_there_is(tmp: string)
  local fd = create(tmp .. "/a")
  assert(sys.write(fd, "small") == 5)
  assert(sys.pread(fd, 1 << 50, 0) == "small")
  assert(sys.pread(fd, 1 << 50, 2) == "all")
  assert(sys.pread(fd, 1 << 50, 5) == "")
  assert(sys.lseek(fd, 1, sys.SEEK_SET) == 1)
  assert(sys.read(fd, 1 << 50) == "mall")
  assert(sys.read(fd, 1 << 50) == "")
  local _, _ = sys.close(fd)

  local ends = assert(sys.pipe())
  assert(sys.write(ends.writer, "piped") == 5)
  assert(sys.read(ends.reader, 1 << 50) == "piped")
  local _, _ = sys.close(ends.reader)
  local _, _ = sys.close(ends.writer)

  local proc = sys.open("/proc/self/status", sys.O_RDONLY)
  if proc == nil then
    Test.skip("this host has no /proc/self/status to read")
    return
  end
  local st = assert(sys.fstat(proc))
  local text = assert(sys.read(proc, 1 << 50))
  local _, _ = sys.close(proc)
  assert(st.size < #text, "the file says it holds less than it does")
  assert(text:find("SigIgn:", 1, true) ~= nil, text)
end

--- Whether `fd` is closed on exec, as the descriptor's own flags say.
local function closed_on_exec(fd: integer): boolean
  local flags = assert(sys.fd_flags(fd))
  return (flags & sys.FD_CLOEXEC) ~= 0
end

--- `stream_pair` gives two connected sockets, each closed on exec, that carry bytes both ways.
local function test_stream_pair_carries_bytes_both_ways()
  local pair = assert(process.stream_pair())
  local a, b = assert(pair[1]), assert(pair[2])
  assert(closed_on_exec(a) and closed_on_exec(b), "both ends are closed on exec")
  assert(sys.write(a, "there") == 5)
  assert(sys.read(b, 64) == "there")
  assert(sys.write(b, "back") == 4)
  assert(sys.read(a, 64) == "back")
  assert(sys.close(a))
  assert(sys.read(b, 64) == "", "the other end reads the end of the stream")
  assert(sys.close(b))
end

--- A copy names what its original does and is closed on exec; `dup2`
--- points a descriptor at another's file, which is how a caller takes
--- over its own standard output for a while: what `print` writes from C
--- lands there too, and the descriptor stays open across exec.
local function test_dup_and_dup2_redirect_a_descriptor(tmp: string)
  local ends = assert(sys.pipe())
  local copy = assert(sys.dup(ends.writer))
  assert(copy ~= ends.writer)
  assert(sys.write(copy, "copied") == 6)
  assert(sys.read(ends.reader, 64) == "copied")
  assert(closed_on_exec(copy), "a copy is closed on exec")

  local path = tmp .. "/out"
  local file = create(path)
  local saved = assert(sys.dup(1))
  local redirected, trouble = pcall(function(): string
    assert(sys.dup2(file, 1))
    assert(not closed_on_exec(1), "a descriptor dup2 made is left open across exec")
    print("printed")
    return ""
  end)
  assert(sys.dup2(saved, 1))
  local _, _ = sys.close(saved)
  assert(redirected, trouble)
  assert(sys.pread(file, 64, 0) == "printed\n")
  local before = closed_on_exec(file)
  assert(sys.dup2(file, file))
  assert(closed_on_exec(file) == before, "dup2 of a descriptor onto itself changes nothing")
  local _, _ = sys.close(file)

  local _, _ = sys.close(copy)
  do
    local got, got_why, got_errno = sys.fd_flags(copy)
    failed_with(sys.EBADF, got, got_why, got_errno)
  end
  local gone, dup_trouble, errno = sys.dup(copy)
  assert(gone == nil and dup_trouble ~= "" and errno == sys.EBADF, dup_trouble)
  local ok, dup2_trouble, dup2_errno = sys.dup2(copy, ends.writer)
  assert(ok == false and dup2_trouble ~= "" and dup2_errno == sys.EBADF, dup2_trouble)
  assert(sys.write(ends.writer, "kept") == 4)
  assert(sys.read(ends.reader, 64) == "kept")
  local _, _ = sys.close(ends.reader)
  local _, _ = sys.close(ends.writer)
end

--- A child has a descriptor table of its own, though it starts on this
--- process's memory on Linux: the descriptors closed and moved to hand
--- its program the ones asked for, and a later step that fails, leave
--- every one of this process's as it was.
local function test_a_child_s_descriptors_are_its_own(tmp: string)
  local probe = probe_in(tmp)
  local held: mut {integer} = {}
  local target = 0
  for i = 1, 4 do
    local fd = create(tmp .. "/held" .. tostring(i))
    held[i] = fd
    if fd > target then target = fd end
  end
  -- Handed above all of them, so the child closes every one on its way.
  target = target + 2
  local report = create(tmp .. "/report")
  local pid = assert(process.spawn({ path = probe,
    argv = { probe, "append", "/dev/fd/" .. tostring(target), "mapped" }, fds = { [target] = report } }))
  assert(assert(process.waitpid(pid, false)).code == 0)
  assert(assert(sys.pread(report, 64, 0)) == "mapped\n")
  do
    local got, got_why, got_errno, got_stage = process.spawn({ path = probe, argv = { probe }, cwd = tmp .. "/missing",
    fds = { [target] = report } })
    failed_with(sys.ENOENT, got, got_why, got_errno, got_stage)
  end
  for _, fd in ipairs(held) do
    assert(sys.fstat(fd) ~= nil, "a descriptor the child closed is still open here")
    local _, _ = sys.close(fd)
  end
  assert(sys.fstat(report) ~= nil)
  local _, _ = sys.close(report)
end

--- A descriptor this process holds open across exec reaches a child
--- only where the child is handed it: one below the highest handed and
--- one above it are closed there, and one handed as its own number is
--- open.
local function test_a_child_is_handed_only_the_descriptors_asked_for(tmp: string)
  local probe = probe_in(tmp)
  local report = create(tmp .. "/report")
  local below, handed, kept, above = 110, 120, 121, 130
  for _, fd in ipairs({ below, handed, kept, above }) do
    do
      local got, got_why, got_errno = sys.fd_flags(fd)
      failed_with(sys.EBADF, got, got_why, got_errno)
    end
    assert(sys.dup2(report, fd))
    assert(not closed_on_exec(fd))
  end
  local pid = assert(process.spawn({ path = probe, argv = { probe, "handed-only", tostring(below), tostring(above),
    tostring(handed), tostring(kept) }, fds = { [handed] = report, [kept] = kept } }))
  local status = assert(process.waitpid(pid, false))
  assert(status.code == 0, tostring(status.code))
  assert(assert(sys.pread(report, 64, 0)) == "handed\nkept\n")
  for _, fd in ipairs({ below, handed, kept, above, report }) do
    local _, _ = sys.close(fd)
  end
end

--- A program named by a relative path is found from the directory its
--- child is given, absolute or relative, as exec in that directory
--- finds it.
local function test_a_relative_program_is_found_from_the_child_s_directory(tmp: string)
  assert(sys.mkdir(tmp .. "/bin", 0x1c0))
  assert(Fake.place(probe_in(tmp), tmp .. "/bin/probe"))
  local function status_of(path: string, cwd: string): integer
    local pid = assert(process.spawn({ path = path, argv = { path, "exit", "3" }, cwd = cwd }))
    return assert(process.waitpid(pid, false)).code
  end
  assert(status_of("probe", tmp .. "/bin") == 3)
  assert(status_of("./probe", tmp .. "/bin") == 3)
  assert(status_of("bin/probe", tmp) == 3)
  local before = assert(sys.getcwd())
  assert(sys.chdir(tmp))
  -- Put the directory back before anything below can raise: every test
  -- after this one runs in this same process.
  local pid, trouble = process.spawn({ path = "../bin/probe", argv = { "probe", "exit", "3" }, cwd = "bin" })
  local _, _ = sys.chdir(before)
  assert(pid ~= nil, trouble)
  assert(assert(process.waitpid(pid, false)).code == 3)
end

--- Two descriptors handed crosswise, each the other's number, reach the
--- child each at the number asked: neither move overwrites the source
--- the other reads.
local function test_descriptors_handed_crosswise_are_each_where_asked(tmp: string)
  local probe = probe_in(tmp)
  local first, second = 140, 141
  local files: mut {integer: integer} = {}
  for _, fd in ipairs({ first, second }) do
    do
      local got, got_why, got_errno = sys.fd_flags(fd)
      failed_with(sys.EBADF, got, got_why, got_errno)
    end
    local file = create(tmp .. "/" .. tostring(fd))
    files[fd] = file
    assert(sys.dup2(file, fd))
  end
  local pid = assert(process.spawn({ path = probe, argv = { probe, "write-fds", tostring(first), "first",
    tostring(second), "second" }, fds = { [first] = second, [second] = first } }))
  assert(assert(process.waitpid(pid, false)).code == 0)
  local first_file, second_file = files[first], files[second]
  assert(first_file and second_file, "both descriptors were made")
  assert(assert(sys.pread(first_file, 64, 0)) == "second\n")
  assert(assert(sys.pread(second_file, 64, 0)) == "first\n")
  for fd, file in pairs(files) do
    local _, _ = sys.close(fd)
    local _, _ = sys.close(file)
  end
end

--- A child is put in a process group of its own only where asked.
local function test_a_child_s_process_group_is_its_own_where_asked(tmp: string)
  local probe = probe_in(tmp)
  local own = assert(sys.getpgid(0))
  for _, grouped in ipairs({ true, false }) do
    local pid = assert(process.spawn({ path = probe, argv = { probe, "sleep", "10000" },
      process_group = grouped }))
    local group = assert(sys.getpgid(pid))
    assert(sys.kill(pid, sys.SIGKILL))
    assert(assert(process.waitpid(pid, false)).signal == sys.SIGKILL)
    assert(group == (if grouped then pid else own end), tostring(group))
  end
end

--- A program that cannot be executed fails the start with exec's own
--- errno.
local function test_a_start_fails_with_the_errno_exec_failed_with(tmp: string)
  local plain = tmp .. "/plain"
  local _, _ = sys.close(create(plain))
  do
    local got, got_why, got_errno, got_stage = process.spawn({ path = plain, argv = { plain } })
    failed_with(sys.EACCES, got, got_why, got_errno, got_stage)
  end
  do
    local got, got_why, got_errno, got_stage = process.spawn({ path = tmp .. "/missing", argv = { "missing" } })
    failed_with(sys.ENOENT, got, got_why, got_errno, got_stage)
  end
end

--- Every signal is blocked while a child starts, so none runs a handler
--- of this process's in the memory the two share; its program starts
--- with this process's own mask all the same, catching nothing, and
--- ignoring nothing this process does not.
local function test_a_child_starts_with_this_process_s_signal_mask(tmp: string)
  local probe = probe_in(tmp)
  local status = sys.open("/proc/self/status", sys.O_RDONLY)
  if status == nil then
    Test.skip("this host has no /proc/self/status to ask")
    return
  end
  local own = assert(sys.read(status, 65536))
  local _, _ = sys.close(status)
  local output = create(tmp .. "/status")
  local pid = assert(process.spawn({ path = probe, argv = { probe, "cat", "/proc/self/status" },
    stdout = output }))
  assert(assert(process.waitpid(pid, false)).code == 0)
  local child = assert(sys.pread(output, 65536, 0))
  local _, _ = sys.close(output)
  local function mask(text: string, name: string): integer
    return math.tointeger(tonumber(assert(text:match(name .. ":%s*(%x+)")), 16)) as integer -- checked: cast_refused
  end
  assert(mask(child, "SigBlk") == mask(own, "SigBlk"), child)
  -- This process was started by one too, so a mask its start leaked
  -- would be its own as well: SIGTERM (15), which nothing that starts a
  -- test blocks, would be blocked in both.
  assert((mask(own, "SigBlk") & (1 << 14)) == 0, own)
  assert(mask(child, "SigCgt") == 0, child)
  assert((mask(child, "SigIgn") & ~mask(own, "SigIgn")) == 0, child)
end

local function test_cpu_count_is_at_least_one()
  local count = sys.cpu_count()
  assert(math.type(count) == "integer" and count >= 1)
end

--- The processors a Linux list such as "0-3,5" names.
local function processors(list: string): {integer:boolean}
  local named: mut {integer:boolean} = {}
  for first, last in list:gmatch("(%d+)%-?(%d*)") do
    local from = assert(math.tointeger(tonumber(first)))
    for cpu = from, assert(math.tointeger(tonumber(if last ~= "" then last else first end))) do
      named[cpu] = true
    end
  end
  return named
end

--- On Linux the count is the processors of the process's affinity that are online, as /proc/self/status and
--- /sys/devices/system/cpu/online list them, not every one online: a run under taskset counts what it was given.
local function test_cpu_count_is_the_affinity_on_linux()
  if assert(sys.uname()).sysname ~= "Linux" then
    Test.skip("only Linux counts processors by affinity")
    return
  end
  local status, _ = Fs.read("/proc/self/status")
  local list = (status or ""):match("\nCpus_allowed_list:%s*([%d,%-]+)")
  local online_text, _ = Fs.read("/sys/devices/system/cpu/online")
  local online = (online_text or ""):match("^%s*([%d,%-]+)")
  if list == nil then
    Test.skip("this /proc does not list the processors allowed")
    return
  end
  -- A sandbox without /sys has the allowed alone, the same on a host with every possible processor online.
  local up: {integer:boolean}? = if online ~= nil then processors(online) else nil end
  local allowed = 0
  for cpu in pairs(processors(list)) do
    if up == nil or up[cpu] == true then allowed = allowed + 1 end
  end
  local said = list .. " allowed, " .. (online or "unread") .. " online"
  assert(sys.cpu_count() == allowed, tostring(sys.cpu_count()) .. " counted where " .. said)
end

--- On macOS and Linux the memory available is a count of bytes, at least a megabyte and less than any machine
--- holds; on Linux no more than /proc/meminfo's MemTotal, where the worker's /proc has it.
local function test_memory_available_is_a_plausible_count_of_bytes()
  local bytes, why = sys.memory_available()
  assert(bytes ~= nil, why)
  assert(math.type(bytes) == "integer" and bytes >= (1 << 20) and bytes < (1 << 50), tostring(bytes))
  local meminfo, _ = Fs.read("/proc/meminfo")
  local kilobytes = math.tointeger(tonumber(("\n" .. (meminfo or "")):match("\nMemTotal:%s*(%d+) kB")))
  if kilobytes ~= nil then assert(bytes <= kilobytes * 1024, tostring(bytes) .. " past MemTotal") end
end

local function test_purge_delay_takes_a_delay_and_refuses_one_out_of_range()
  for _, bad in ipairs({ -1, 3600001, math.maxinteger }) do
    local raised, message = pcall(function() local _, _ = sys.purge_delay(bad) end)
    assert(not raised and tostring(message):find("not 0 to 3600000", 1, true) ~= nil, tostring(message))
  end
  local first, why, number = sys.purge_delay(10)
  if assert(sys.uname()).sysname ~= "Linux" then
    assert(first == nil and number == sys.ENOSYS, why)
    return
  end
  assert(first ~= nil, why)
  assert(sys.purge_delay(20) == 10, "the delay set is the one the next call finds")
  assert(sys.purge_delay(first) == 20)
end

local function test_memory_census_counts_external_strings_the_lua_count_leaves_out()
  collectgarbage("collect")
  local before = assert(sys.memory_census())
  assert(before.lua <= before.allocated, "the objects are part of the allocator's blocks")
  assert(before.allocated <= before.in_use, "malloc's blocks hold the allocator's")
  assert(before.in_use <= before.committed, "malloc's committed memory holds its blocks")
  assert(before.resident > 0)
  -- table.concat past a buffer's first block makes an external string:
  -- the collector's count leaves it out, the allocator's does not.
  local parts: mut {string} = {}
  local piece = string.rep("x", 8192)
  for _ = 1, 1024 do parts[#parts + 1] = piece end
  local text = table.concat(parts)
  parts = {}
  collectgarbage("collect")
  local after = assert(sys.memory_census())
  assert(#text == (8 << 20))
  assert(after.allocated - before.allocated >= (8 << 20), tostring(after.allocated - before.allocated))
  assert(after.lua - before.lua < (1 << 20), tostring(after.lua - before.lua))
  assert(after.lua <= after.allocated and after.allocated <= after.in_use, "the order holds with the string alive")
  text = ""
  collectgarbage("collect")
  local freed = assert(sys.memory_census())
  -- A checked run's hook keeps what it parses of a check the first time the check is crossed, here the first reads of
  -- `after`, so a few bytes stay between the two counts; a page of slack holds the 8 MiB the string gave back.
  local gave = after.allocated - freed.allocated
  assert(gave >= (8 << 20) - 4096, "the string's bytes went back as it was collected: " .. tostring(gave))
end

local function test_uname_reports_nonempty_sysname_and_machine()
  local names = assert(sys.uname())
  assert(answers(sys.uname) == 1, "uname answers with one record")
  assert(#names.sysname > 0, "sysname is nonempty")
  assert(#names.machine > 0, "machine is nonempty")
  assert(#names.release > 0, "release is nonempty")
  assert(#names.version > 0, "version is nonempty")
  -- Stable across a call: this is the running host, not a moving target.
  local again = assert(sys.uname())
  assert(again.sysname == names.sysname and again.machine == names.machine and again.release == names.release and
    again.version == names.version)
  -- Linux's /proc says the same, where this worker's /proc has /proc/sys (an unsandboxed run).
  local release, _ = Fs.read("/proc/sys/kernel/osrelease")
  if release ~= nil then assert(release == names.release .. "\n", release) end
  local version, _ = Fs.read("/proc/sys/kernel/version")
  if version ~= nil then assert(version == names.version .. "\n", version) end
end

--- On Darwin `getifaddrs` lists the loopback interface's 127.0.0.1/8 and
--- every address in numeric form with no zone, a link-local one without
--- the interface index the kernel writes into its second group; elsewhere
--- it fails ENOSYS.
local function test_getifaddrs_lists_the_loopback_on_darwin_and_fails_enosys_elsewhere()
  local listed, why, errno = sys.getifaddrs()
  if assert(sys.uname()).sysname ~= "Darwin" then
    assert(listed == nil and why ~= "" and errno == sys.ENOSYS, tostring(why))
    return
  end
  assert(listed ~= nil, why)
  local loopback = false
  for _, entry in ipairs(listed) do
    local shown = entry.name .. " " .. entry.address .. "/" .. tostring(entry.prefix)
    assert(#entry.name > 0 and (entry.family == "ipv4" or entry.family == "ipv6"), shown)
    local bytes = Address.parse(entry.address)
    assert(bytes ~= nil and #bytes == (if entry.family == "ipv4" then 4 else 16 end), shown)
    assert(entry.prefix >= 0 and entry.prefix <= #bytes * 8, shown)
    if #bytes == 16 and bytes[1] == 0xfe and (bytes[2] & 0xc0) == 0x80 then
      assert(bytes[3] == 0 and bytes[4] == 0, "a link-local address keeps its scope: " .. shown)
    end
    if entry.address == "127.0.0.1" then
      assert(entry.loopback and entry.up and entry.prefix == 8 and entry.family == "ipv4", shown)
      loopback = true
    end
  end
  assert(loopback, "127.0.0.1 is listed")
end

--- C reads a path up to its first NUL, so a call handed "<dir>\0/x"
--- would act on "<dir>" -- a different file from the one named. Every
--- path-taking call refuses such a path with EINVAL instead, and the
--- file the truncated path names is never touched.
local function test_every_path_call_refuses_an_embedded_nul(tmp: string)
  local file = tmp .. "/file"
  local _, _ = sys.close(create(file))
  local nul = file .. "\0/../escaped"
  do
    local got, got_why, got_errno = sys.open(nul, sys.O_RDONLY)
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.open_temporary(nul)
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.stat(nul)
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.lstat(nul)
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.mkdir(tmp .. "/made\0x")
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  assert(sys.stat(tmp .. "/made") == nil, "mkdir acted on the truncated path")
  do
    local got, got_why, got_errno = sys.rmdir(tmp .. "\0x")
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.unlink(nul)
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.rename(nul, tmp .. "/moved")
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.rename(file, tmp .. "/moved\0x")
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.rename_new(nul, tmp .. "/moved")
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.rename_new(file, tmp .. "/moved\0x")
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.chmod(nul, 511)
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.chown(nul, -1, -1)
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.readdir(tmp .. "\0x")
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.chdir(tmp .. "\0x")
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.realpath(nul)
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.mkdtemp(tmp .. "/t\0-XXXXXX")
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.symlink(nul, tmp .. "/link")
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.symlink(file, tmp .. "/link\0x")
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.readlink(nul)
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.utimensat(nul, 0, 0)
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.access(nul, 0)
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.mkfifo(tmp .. "/pipe\0x")
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  -- execve, like spawn, refuses a NUL by raising, before it allocates;
  -- the program named is not there, so one that did not would fail
  -- rather than run it.
  local program = tmp .. "/program"
  raises(sys.execve, tmp .. "\0/program", { "program" }, {}) -- checked: literal_needs_type
  raises(sys.execve, program, { "program", "-c\0x" }, {}) -- checked: literal_needs_type
  raises(sys.execve, program, { "program" }, { A = "b\0c" })
  -- spawn refused a NUL before this rule existed, by raising, and
  -- [`cosmic.child`] relies on that; it never truncates either way.
  raises(process.spawn, { path = tmp .. "\0/program", argv = { "program" } })
  raises(process.spawn, { path = program, argv = { "program" }, cwd = tmp .. "\0x" })
  -- The file the truncated paths name is exactly as it was.
  local st = assert(sys.stat(file))
  assert(st.kind == "file" and (st.mode & 511) == 420)
  assert(sys.stat(tmp .. "/moved") == nil and sys.lstat(tmp .. "/link") == nil)
end

local function test_environ_agrees_with_getenv()
  local all = sys.environ()
  local seen = 0
  for name, value in pairs(all) do
    assert(sys.getenv(name) == value, name)
    seen = seen + 1
  end
  assert(seen > 0, "the tests run with some environment")
  assert(sys.getenv("COSMIC_TEST_A_NAME_NOTHING_SETS") == nil)
end

local function test_getpid_is_stable_and_positive()
  local pid = sys.getpid()
  assert(pid > 0)
  assert(sys.getpid() == pid)
end

--- A process's group is its own group's by pid as by 0; a pid no
--- process has is refused, and one no pid can be raises.
local function test_getpgid_names_a_process_group()
  local group = assert(sys.getpgid(0))
  assert(group > 0 and sys.getpgid(sys.getpid()) == group)
  do
    local got, got_why, got_errno = sys.getpgid(2147483647)
    failed_with(sys.ESRCH, got, got_why, got_errno)
  end
  raises(sys.getpgid, -1)
  raises(sys.getpgid, 2147483648)
end

local function test_getuid_owns_what_the_process_creates(tmp: string)
  local path = tmp .. "/mine"
  assert(sys.mkdir(path))
  local st = assert(sys.stat(path))
  assert(st.uid == sys.getuid(), tostring(st.uid) .. " " .. tostring(sys.getuid()))
end

--- The effective user and group are those /proc/self/status lists second
--- (its Uid and Gid lines), and are the real ones for a program that is not
--- setuid or setgid; where there is no such file, each is at least an id.
local function test_geteuid_and_getegid_answer_the_effective_ids()
  local uid, gid = sys.geteuid(), sys.getegid()
  assert(math.type(uid) == "integer" and uid >= 0, tostring(uid))
  assert(math.type(gid) == "integer" and gid >= 0, tostring(gid))
  local status = read_file("/proc/self/status")
  if status == "" then Test.skip("this host has no /proc/self/status to read the ids from") end
  assert(status:match("\nUid:%s+%d+%s+(%d+)") == tostring(uid), status)
  assert(status:match("\nGid:%s+%d+%s+(%d+)") == tostring(gid), status)
end

--- The parent is a process other than this one, and is the pid the
--- kernel lists as PPid where there is a /proc.
local function test_getppid_names_the_parent_process()
  local parent = sys.getppid()
  assert(math.type(parent) == "integer" and parent >= 0 and parent ~= sys.getpid(), tostring(parent))
  local status = read_file("/proc/self/status")
  if status == "" then Test.skip("this host has no /proc/self/status to read the parent from") end
  assert(status:match("\nPPid:%s+(%d+)") == tostring(parent), status)
end

--- A process's program has a whole path; a process that is gone has none,
--- and a pid that is none raises.
local function test_process_path_is_whole_and_of_a_process_that_runs()
  local own, why = sys.process_path(sys.getpid())
  assert(own ~= nil and own:sub(1, 1) == "/", tostring(why))
  local none, _, errno = sys.process_path(2147483647)
  assert(none == nil and (errno == sys.ESRCH or errno == sys.ENOENT), tostring(errno))
  Test.raises(function() local _, _, _ = sys.process_path(0) end, "a pid is a positive integer")
end

--- The real group and the supplementary groups are those Linux's
--- /proc/self/status lists (its Gid line's first, its Groups line, each
--- in its own order); where there is no such file, each is at least an
--- id.
local function test_getgid_and_getgroups_answer_the_groups_the_process_runs_with()
  local gid = sys.getgid()
  local groups = assert(sys.getgroups())
  assert(math.type(gid) == "integer" and gid >= 0, tostring(gid))
  for _, group in ipairs(groups) do
    assert(math.type(group) == "integer" and group >= 0, tostring(group))
  end
  local status = read_file("/proc/self/status")
  if status == "" then Test.skip("this host has no /proc/self/status to list groups from") end
  assert(status:match("\nGid:%s+(%d+)") == tostring(gid), status)
  local listed: mut {string} = {}
  for group in (status:match("\nGroups:([^\n]*)") or ""):gmatch("%d+") do
    listed[#listed + 1] = group
  end
  local answered: mut {string} = {}
  for i, group in ipairs(groups) do
    answered[i] = tostring(group)
  end
  assert(table.concat(answered, " ") == table.concat(listed, " "),
    table.concat(answered, " ") .. " | " .. table.concat(listed, " "))
end

--- `setrlimit` holds the process to a soft limit `getrlimit` then
--- returns, which it can raise again to the hard one; it refuses a soft
--- limit above a finite hard one, and a negative limit, a resource past
--- an int or not a resource at all. Where the hard one is none, as
--- macOS's RLIMIT_NOFILE's is, a soft one of none is the system's to
--- refuse or to bound (macOS may do either), so it is only given back.
local function test_setrlimit_holds_the_process_to_what_getrlimit_answers()
  local limits = assert(sys.getrlimit(sys.RLIMIT_NOFILE))
  assert(limits.soft > 0 and limits.soft <= limits.hard, tostring(limits.soft) .. " " .. tostring(limits.hard))
  local lower = limits.soft - 1
  assert(sys.setrlimit(sys.RLIMIT_NOFILE, lower, limits.hard))
  local lowered = assert(sys.getrlimit(sys.RLIMIT_NOFILE))
  assert(lowered.soft == lower and lowered.hard == limits.hard, tostring(lowered.soft) .. " " .. tostring(lowered.hard))
  assert(sys.setrlimit(sys.RLIMIT_NOFILE, limits.soft, limits.hard))
  assert(assert(sys.getrlimit(sys.RLIMIT_NOFILE)).soft == limits.soft)
  if limits.hard ~= math.maxinteger then
    do
      local got, got_why, got_errno = sys.setrlimit(sys.RLIMIT_NOFILE, limits.hard + 1, limits.hard)
      failed_with(sys.EINVAL, got, got_why, got_errno)
    end
    assert(assert(sys.getrlimit(sys.RLIMIT_NOFILE)).soft == limits.soft, "a refusal moved it")
  else
    local unbounded, why, errno = sys.setrlimit(sys.RLIMIT_NOFILE, math.maxinteger, limits.hard)
    assert(unbounded or errno == sys.EINVAL, why)
    assert(sys.setrlimit(sys.RLIMIT_NOFILE, limits.soft, limits.hard))
  end
  do
    local got, got_why, got_errno = sys.getrlimit(99999)
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.setrlimit(99999, 1, 1)
    failed_with(sys.EINVAL, got, got_why, got_errno)
  end
  raises(sys.setrlimit, sys.RLIMIT_NOFILE, -1, limits.hard)
  raises(sys.setrlimit, sys.RLIMIT_NOFILE, limits.soft, -1)
  raises(sys.getrlimit, (1 << 32) + sys.RLIMIT_NOFILE)
  raises(sys.setrlimit, (1 << 32) + sys.RLIMIT_NOFILE, limits.soft, limits.hard)
end

local function test_clocks_read_and_the_monotonic_one_advances()
  assert(assert(sys.clock_gettime(sys.CLOCK_REALTIME)) > 0)
  local before = assert(sys.clock_gettime(sys.CLOCK_MONOTONIC))
  local slept, trouble = sys.nanosleep(2000000)
  assert(slept == true, trouble)
  local after = assert(sys.clock_gettime(sys.CLOCK_MONOTONIC))
  assert(after - before >= 2000000, "slept " .. tostring((after - before)) .. "ns")
end

local function test_the_cpu_clocks_read_and_a_sleep_does_not_advance_them()
  for _, which in ipairs({ sys.CLOCK_PROCESS_CPUTIME_ID, sys.CLOCK_THREAD_CPUTIME_ID }) do
    assert(which ~= sys.CLOCK_REALTIME and which ~= sys.CLOCK_MONOTONIC)
    local before = assert(sys.clock_gettime(which))
    local sum = 0
    for i = 1, 200000 do
      sum = sum + i % 7
    end
    assert(sum >= 0)
    local worked = assert(sys.clock_gettime(which))
    assert(worked > before, "no CPU time passed: " .. tostring(before) .. " then " .. tostring(worked))
    local wall = assert(sys.clock_gettime(sys.CLOCK_MONOTONIC))
    assert(sys.nanosleep(20000000))
    local rested = assert(sys.clock_gettime(which))
    local slept = assert(sys.clock_gettime(sys.CLOCK_MONOTONIC)) - wall
    assert(slept >= 20000000 and rested - worked < slept // 4, "a sleep of " .. tostring(slept) .. " ns used " .. tostring(rested - worked))
  end
end

local function test_clock_gettime_refuses_an_unknown_clock()
  do
    local got, got_why, got_errno = sys.clock_gettime(12345)
    failed(got, got_why, got_errno)
  end
end

local function test_nanosleep_raises_on_a_negative_duration()
  raises(sys.nanosleep, -1)
  assert(sys.nanosleep(0))
end

local function test_isatty_is_false_for_a_file_and_a_bad_descriptor(tmp: string)
  local fd = create(tmp .. "/a")
  assert(sys.isatty(fd) == false)
  local _, _ = sys.close(fd)
  assert(sys.isatty(fd) == false)
end

--- Entry `i` of what a poll returns.
local function revent(revents: {integer}, i: integer): integer
  local answer = revents[i]
  assert(answer, "the poll answers for descriptor " .. tostring(i))
  return answer
end

--- The raw binding refuses a name it does not know; [`cosmic.hash`]'s
--- tests check the known ones.
local function test_digest_and_hmac_raise_on_an_unknown_algorithm()
  raises(hash.digest, "sha0", "abc")
  raises(hash.hmac, "sha0", "key", "abc")
end

--- The raw binding refuses an algorithm name it does not know, however
--- it is spelled, a known name with a NUL and more after it too;
--- [`cosmic.cipher`]'s tests check the known ones.
local function test_seal_and_open_raise_on_an_unknown_algorithm()
  local key, nonce = string.rep("k", 32), string.rep("n", 12)
  raises(cipher.seal, "aes-256-gcm", key, nonce, "message")
  raises(cipher.seal, "ChaCha20-Poly1305", key, nonce, "message")
  raises(cipher.seal, "", key, nonce, "message")
  raises(cipher.seal, "chacha20-poly1305\0junk", key, nonce, "message")
  raises(cipher.open, "chacha20-poly1305\0", key, nonce, string.rep("s", 16))
  raises(cipher.open, "aes-256-gcm", key, nonce, string.rep("s", 16))
end

--- A pid past what an int holds is refused, not truncated, by the
--- calls that take one, and so is pid 0, which would name this
--- process's own group.
local function test_a_pid_past_an_int_raises()
  raises(sys.kill, 2147483648, 0)
  raises(process.waitpid, 2147483648, true)
  raises(process.waitpid, 0, true)
end

--- The inits of the sandboxes this process started and has not seen
--- the end of: a list of pids, on every system, empty where none runs --
--- as on one with no sandbox, or once a sandbox's program is reaped.
local function test_sandbox_inits_lists_the_inits_still_running()
  local before = process.sandbox_inits()
  assert(type(before) == "table")
  for _, pid in ipairs(before) do
    assert(math.type(pid) == "integer" and pid > 0)
  end
  local names = assert(sys.uname())
  if names.sysname ~= "Linux" then assert(#before == 0) end
end

--- Of a /proc/<pid>/uid_map or gid_map's text, whether it maps `id`
--- inside: what `maps_id` is checked against.
local function listed_in_map(text: string, id: integer): boolean
  for line in text:gmatch("[^\n]+") do
    local inside, _, count = line:match("^%s*(%d+)%s+(%d+)%s+(%d+)")
    local first, many = math.tointeger(tonumber(inside)), math.tointeger(tonumber(count))
    if first ~= nil and many ~= nil and id >= first and id < first + many then return true end
  end
  return false
end

--- `maps_id` returns whether this process's user namespace maps an id
--- as a user and as a group, as its maps list them: false with EINVAL
--- where either does not; off Linux, ENOSYS. An id no namespace can
--- map, -1 or past 32 bits, raises.
local function test_maps_id_answers_as_the_namespace_maps_list()
  local names = assert(sys.uname())
  local users, groups = read_file("/proc/self/uid_map"), read_file("/proc/self/gid_map")
  for _, id in ipairs({ 0, 1, sys.getuid(), 65532, 65534, 4294967294 }) do
    local ok, why, errno = process.maps_id(id)
    if names.sysname ~= "Linux" then
      assert(not ok and errno == sys.ENOSYS, why)
    elseif listed_in_map(users, id) and listed_in_map(groups, id) then
      assert(ok, tostring(id) .. ": " .. tostring(why))
    else
      failed(ok, why, errno)
      assert(errno == sys.EINVAL, tostring(id) .. ": " .. tostring(why))
    end
  end
  raises(process.maps_id, -1)
  raises(process.maps_id, 4294967295)
end

--- `may_map_ids` returns whether this process is root holding
--- CAP_SETGID (6) and CAP_SETUID (7) in effect, and, for a child that makes
--- a namespace, CAP_SETFCAP (31), as /proc/self/status says: false with
--- EPERM where it is not; off Linux, ENOSYS.
local function test_may_map_ids_answers_as_the_status_says()
  local names = assert(sys.uname())
  for _, namespace in ipairs({ true, false }) do
    local ok, why, errno = process.may_map_ids(namespace)
    if names.sysname ~= "Linux" then
      assert(not ok and errno == sys.ENOSYS, why)
    else
      local status = read_file("/proc/self/status")
      local effective = assert(status:match("\nUid:%s+%d+%s+(%d+)"), status)
      local caps = assert(math.tointeger(tonumber(assert(status:match("\nCapEff:%s+(%x+)")):sub(-8), 16)))
      local root = effective == "0" and ((caps >> 6) & 1) == 1 and ((caps >> 7) & 1) == 1 and
        (not namespace or ((caps >> 31) & 1) == 1)
      if root then
        assert(ok, why)
      else
        failed(ok, why, errno)
        assert(errno == sys.EPERM, why)
      end
    end
  end
  raises(process.may_map_ids, nil)
end

--- `own_proc` returns whether a sandbox gets a procfs of its own here:
--- true, or false with the errno the kernel refused one with -- as it
--- does a worker a Landlock ruleset holds, which may mount nothing --
--- and off Linux, ENOSYS. That a sandbox then gets what it says is
--- internal/build/confine_test.tl's.
local function test_own_proc_answers_or_says_why_not()
  local ok, why, errno = process.own_proc()
  if assert(sys.uname()).sysname ~= "Linux" then
    assert(not ok and errno == sys.ENOSYS, why)
  elseif not ok then
    failed(ok, why, errno)
  end
end

--- `mdwe` returns this process's PR_GET_MDWE bits on Linux, or why the
--- kernel did not answer (EINVAL before 6.3), and off Linux, ENOSYS.
--- That a child is held to it is core/promises_child_test.tl's.
local function test_mdwe_answers_its_bits_or_says_why_not()
  local bits, why, errno = process.mdwe()
  if assert(sys.uname()).sysname ~= "Linux" then
    failed_with(sys.ENOSYS, bits, why, errno)
  elseif bits == nil then
    failed_with(sys.EINVAL, bits, why, errno)
  else
    assert(math.type(bits) == "integer" and bits >= 0, tostring(bits))
  end
end

--- `sandbox_platform` returns true on Linux, the one platform with a
--- sandbox, whatever this host refuses of it, and false with ENOSYS
--- elsewhere.
local function test_sandbox_platform_answers_true_on_linux_alone()
  local ok, why, errno = process.sandbox_platform()
  if assert(sys.uname()).sysname == "Linux" then
    assert(ok == true, tostring(why))
    assert(answers(process.sandbox_platform) == 1, "a success answers one value")
  else
    failed(ok, why, errno)
    assert(errno == sys.ENOSYS, why)
  end
end

--- The calls that start and reap a child, and hold this process's
--- signals while it does, are the raw process table's, and not the
--- public [`cosmic.sys`]'s: a public `waitpid(-1)` would take the status
--- of a child a `Child` handle owns from under it, and a public signal
--- guard would be a second one beside [`Signal.guard`]'s. `poll` and
--- `set_nonblocking`, which wait on any descriptor, and `pipe`, which
--- starts nothing, are the public table's alone.
local function test_the_process_calls_are_off_the_public_table()
  local public: {string: any} = sys as {string: any} -- cast: to look a member up by name -- checked: cast_refused
  local raw: {string: any} = process as {string: any} -- cast: to look a member up by name -- checked: cast_refused
  for _, name in ipairs({ "spawn", "waitpid", "subreaper", "sandbox_inits", "children", "maps_id",
      "may_map_ids", "own_proc", "sandbox_platform", "relaunch", "seatbelt_end_marked",
      "ignore_sigpipe", "landlock_abi", "mdwe", "exit_watch",
      "fork",
      "guard_child_signals", "unguard_child_signals", "child_signal_read", "child_signal_fd",
      "child_signal_count",
      "watch_signal", "unwatch_signal", "watched_signal_count", "watch_signal_fd",
      "epoll_closed", "epoll_end" }) do
    assert(public[name] == nil, "cosmic.sys." .. name .. " is public")
    assert(type(raw[name]) == "function", name .. " is not in the raw process table")
  end
  for _, name in ipairs({ "poll", "set_nonblocking", "pipe", "POLLIN", "POLLOUT", "POLLERR", "POLLHUP",
      "POLLNVAL" }) do
    assert(public[name] ~= nil, "cosmic.sys." .. name .. " is not public")
    assert(raw[name] == nil, name .. " is in the raw process table too")
  end
  for _, name in ipairs({ "digest", "hmac" }) do
    assert(public[name] == nil, "cosmic.sys." .. name .. " is public")
    assert(type((hash as {string: any})[name]) == "function", name .. " is not raw hash's") -- checked: cast_refused
  end
end

--- A descriptor given more than once is reported in every entry, each
--- with only the events that entry asked for, as Linux reports it:
--- macOS, left to itself, reports only one entry of such a descriptor.
local function test_poll_answers_every_entry_of_a_descriptor_given_twice()
  local ends = assert(sys.pipe())
  assert(sys.write(ends.writer, "x") == 1)
  local revents = assert(sys.poll(
    { ends.writer, ends.reader, ends.writer, -1, ends.reader, ends.writer },
    { sys.POLLIN, sys.POLLIN, sys.POLLOUT, sys.POLLIN, sys.POLLOUT, sys.POLLIN | sys.POLLOUT }, 0))
  local _, _ = sys.close(ends.reader)
  local _, _ = sys.close(ends.writer)
  local said = table.concat(revents as {number}, " ") -- cast: an integer is a number -- checked: cast_refused
  assert(#revents == 6, said)
  assert(revents[1] == 0, "a writing end asked to read: " .. said)
  assert((revents[2] & sys.POLLIN) ~= 0 and (revents[2] & sys.POLLOUT) == 0, said)
  assert((revents[3] & sys.POLLOUT) ~= 0 and (revents[3] & sys.POLLIN) == 0, said)
  assert(revents[4] == 0, "an unwatched entry: " .. said)
  assert(revents[5] == 0, "a reading end asked to write: " .. said)
  assert((revents[6] & sys.POLLOUT) ~= 0 and (revents[6] & sys.POLLIN) == 0, said)
end

--- A hangup and a descriptor not open are reported in every entry of a
--- descriptor given twice, whatever each asked for.
local function test_poll_answers_a_hangup_and_a_closed_descriptor_in_every_entry()
  local ends = assert(sys.pipe())
  local _, _ = sys.close(ends.writer)
  local closed = assert(sys.dup(ends.reader))
  local _, _ = sys.close(closed)
  local revents = assert(sys.poll({ ends.reader, ends.reader, closed, closed },
    { sys.POLLIN, sys.POLLOUT, sys.POLLIN, sys.POLLOUT }, 0))
  local _, _ = sys.close(ends.reader)
  local said = table.concat(revents as {number}, " ") -- cast: an integer is a number -- checked: cast_refused
  assert((revent(revents, 1) & sys.POLLHUP) ~= 0 and (revent(revents, 2) & sys.POLLHUP) ~= 0, said)
  assert((revent(revents, 3) & sys.POLLNVAL) ~= 0 and (revent(revents, 4) & sys.POLLNVAL) ~= 0, said)
end

--- `poll` watches as many descriptors as the kernel lets a process
--- watch, past the 1024 it was once held to, and -1 is left unwatched.
--- Each is a distinct copy of one pipe's reading end, since a descriptor
--- given more than once goes to the kernel once. RLIMIT_NOFILE's soft
--- limit is raised for them first where it is lower (1024 under
--- systemd's default, 256 on macOS), and put back after; a hard limit
--- too low to raise it to fails the test.
--- Closes `fds` and puts RLIMIT_NOFILE's `limits` back when it leaves
--- scope, so a failed assertion leaves neither behind for the next test.
local class Restored
  fds: mut {integer}
  limits: sys.Limits

  function __close(self)
    for _, fd in ipairs(self.fds) do
      local _, _ = sys.close(fd)
    end
    assert(sys.setrlimit(sys.RLIMIT_NOFILE, self.limits.soft, self.limits.hard))
  end
end

local function test_poll_watches_past_a_thousand_descriptors()
  local wanted <const> = 1100
  local limits = assert(sys.getrlimit(sys.RLIMIT_NOFILE))
  local held <close>: Restored = { fds = {}, limits = limits }
  -- Room for the copies beside whatever the worker holds open already.
  local room = math.min(wanted + 256, limits.hard)
  if limits.soft < room then assert(sys.setrlimit(sys.RLIMIT_NOFILE, room, limits.hard)) end
  local ends = assert(sys.pipe())
  held.fds[#held.fds + 1] = ends.reader
  held.fds[#held.fds + 1] = ends.writer
  assert(sys.write(ends.writer, "x") == 1)
  local fds: mut {integer} = {}
  local events: mut {integer} = {}
  local trouble: string?
  while #fds < wanted do
    local copy: integer?
    copy, trouble = sys.dup(ends.reader)
    if copy == nil then break end
    fds[#fds + 1] = copy
    held.fds[#held.fds + 1] = copy
    events[#events + 1] = sys.POLLIN
  end
  assert(#fds == wanted, tostring(#fds) .. " copies under a hard limit of " .. tostring(limits.hard) ..
      ": " .. tostring(trouble))
  fds[#fds + 1] = -1
  events[#events + 1] = sys.POLLIN
  Test.raises(function() local _, _ = sys.poll({ -2 }, { sys.POLLIN }, 0) end) -- a descriptor below -1 raises
  local revents, failure = sys.poll(fds, events, 0)
  assert(revents ~= nil, failure)
  assert(#revents == wanted + 1, "one answer per descriptor, not " .. tostring(#revents))
  for i = 1, wanted do
    assert((revent(revents, i) & sys.POLLIN) ~= 0, "descriptor " .. tostring(i) .. " answered " .. tostring(revent(revents, i)))
  end
  assert(revents[wanted + 1] == 0, "an unwatched descriptor answered " .. tostring(revent(revents, wanted + 1)))
end

--- A descriptor past what an int holds is refused, not truncated: 2^32
--- + 2 must never reach the system as descriptor 2.
local function test_a_descriptor_past_an_int_raises()
  local wide = (1 << 32) + 2
  raises(sys.fstat, wide)
  raises(sys.close, wide)
  raises(sys.read, wide, 1)
  raises(sys.write, wide, "x")
  raises(sys.isatty, wide)
  raises(sys.lseek, wide, 0, sys.SEEK_SET)
end

local function test_a_mode_or_flag_past_an_int_raises(tmp: string)
  raises(sys.open, tmp .. "/a", (1 << 40) | sys.O_RDONLY)
  raises(sys.mkdir, tmp .. "/d", 1 << 40)
  raises(sys.clock_gettime, (1 << 32) + sys.CLOCK_MONOTONIC)
end

--- A directory listed and one refused both leave no descriptor behind:
--- the listing's handle is released however the call ends.
local function test_readdir_leaves_no_descriptor_open(tmp: string)
  assert(sys.mkdir(tmp .. "/d"))
  local before = assert(sys.open(tmp .. "/probe", sys.O_CREAT | sys.O_RDWR, 420))
  local _, _ = sys.close(before)
  for _ = 1, 50 do
    assert(sys.readdir(tmp .. "/d"))
    do
      local got, got_why, got_errno = sys.readdir(tmp .. "/missing")
      failed(got, got_why, got_errno)
    end
  end
  local after = assert(sys.open(tmp .. "/probe", sys.O_RDWR))
  local _, _ = sys.close(after)
  assert(after == before, "descriptor " .. tostring(after) .. " opened where " .. tostring(before) .. " was free")
end

local function test_umask_withholds_bits_and_answers_the_last(tmp: string)
  local before = sys.umask(0x3f)
  local ok, failure = pcall(function(): boolean
    local fd = assert(sys.open(tmp .. "/made", sys.O_WRONLY | sys.O_CREAT, 0x1ff))
    assert(sys.close(fd))
    assert((assert(sys.stat(tmp .. "/made")).mode & 0x1ff) == 0x1c0)
    return sys.umask(0x12) == 0x3f
  end)
  sys.umask(before)
  if not ok then error(failure) end
  assert(failure, "umask did not answer the mask it replaced")
  Test.raises(function() sys.umask(-1) end)
  Test.raises(function() sys.umask(0x200) end)
end

local function test_entropy_and_ftruncate_answer_their_contracts(tmp: string)
  local bytes, trouble = sys.entropy(16)
  assert(bytes ~= nil and #bytes == 16, trouble)
  local fd = assert(sys.open(tmp .. "/f", sys.O_WRONLY | sys.O_CREAT, 0x1a4))
  assert(sys.ftruncate(fd, 7))
  assert(sys.close(fd))
  assert(assert(sys.stat(tmp .. "/f")).size == 7)
  local ok, why, errno = sys.ftruncate(fd, 0)
  assert(not ok and why ~= "" and errno == sys.EBADF, why)
end

--- `fchmod` sets the bits of the file a descriptor holds, exactly, and refuses a mode outside 0 to 0xfff.
local function test_fchmod_sets_the_bits_of_the_descriptors_file(tmp: string)
  local fd = assert(sys.open(tmp .. "/m", sys.O_WRONLY | sys.O_CREAT, 0x180))
  assert(sys.fchmod(fd, 0x1ed))
  assert((assert(sys.stat(tmp .. "/m")).mode & 0xfff) == 0x1ed)
  Test.raises(function() local _, _ = sys.fchmod(fd, -1) end)
  Test.raises(function() local _, _ = sys.fchmod(fd, 0x1000) end)
  assert(sys.close(fd))
  local ok, why, errno = sys.fchmod(fd, 0x1a4)
  assert(not ok and why ~= "" and errno == sys.EBADF, why)
end

--- `rand_draw` refuses what the Teal wrapper never passes it, and a
--- refusal leaves the generator's state words as they were.
local function test_rand_draw_checks_its_arguments_and_keeps_the_state_on_refusal()
  local st: mut {integer} = { 1, 2, 3, 4 }
  local values = sys.rand_draw(st, 0, 3, 0.0, 0.0)
  assert(#values == 3 and st[1] ~= 1 and #st == 4)
  local cases: {{integer}} = { { -1, 1 }, { 3, 1 }, { 0, -1 }, { 0, (1 << 20) + 1 } }
  for _, case in ipairs(cases) do
    local kind, count = case[1], case[2]
    assert(kind ~= nil and count ~= nil)
    local fresh: mut {integer} = { 1, 2, 3, 4 }
    Test.raises(function() sys.rand_draw(fresh, kind, count, 0.0, 0.0) end, "rand_draw")
    assert(fresh[1] == 1 and fresh[2] == 2 and fresh[3] == 3 and fresh[4] == 4)
  end
  Test.raises(function() sys.rand_draw({ 1, 2, 3 }, 0, 1, 0.0, 0.0) end, "four integers")
  local nan, inf = 0 / 0, math.huge
  local ninf = -math.huge
  local refused: {{integer | number}} = {
    { 1, 0, -1 }, { 1, inf, 1 }, { 1, 0, nan }, { 1, nan, 1 }, { 1, 0, inf }, { 1, ninf, 1 },
    { 2, 0, 1 }, { 2, -1, 1 }, { 2, nan, 1 }, { 2, inf, 1 }, { 2, 1, 0 }, { 2, 1, -1 },
    { 2, 1, nan }, { 2, 1, inf },
  }
  for _, case in ipairs(refused) do
    local kind, first, second = case[1], case[2], case[3]
    assert(kind ~= nil and first ~= nil and second ~= nil)
    local fresh: mut {integer} = { 1, 2, 3, 4 }
    Test.raises(function() sys.rand_draw(fresh, math.tointeger(kind) or 0, 1, first, second) end, "must be finite")
    assert(fresh[1] == 1 and fresh[2] == 2 and fresh[3] == 3 and fresh[4] == 4)
  end
  assert(#sys.rand_draw({ 1, 2, 3, 4 }, 1, 0, 0.0, 1.0) == 0)
end

--- `rand_seed` and `rand_bits` draw what the reference generators do, and `rand_bits` refuses a state that is none.
local function test_rand_bits_draws_from_a_seeded_state()
  local st = sys.rand_seed(0)
  assert(st[1] == 0xe220a8397b1dcdaf and st[2] == 0x6e789e6aa1b965f4 and st[3] == 0x06c45d188009454f and
    st[4] == 0xf88bb8a8724c81ec and #st == 4, "the first four of splitmix64 from 0")
  local state: mut {integer} = { 1, 2, 3, 4 }
  assert(sys.rand_bits(state) == 11520 and sys.rand_bits(state) == 0 and sys.rand_bits(state) == 1509978240)
  Test.raises(function() local _ = sys.rand_bits({ 1, 2, 3 }) end, "four integers")
end

--- A lock belongs to the open file: a second open of the same file is
--- refused an exclusive lock the first holds, whether it asks once or
--- waits, until the first unlocks or closes.
local function test_flock_excludes_another_open_until_released(tmp: string)
  local path = tmp .. "/lock"
  local first = assert(sys.open(path, sys.O_RDONLY | sys.O_CREAT, 0x180))
  local second = assert(sys.open(path, sys.O_RDONLY, 0))
  assert(sys.flock(first, "exclusive"))
  local ok, why, errno = sys.flock(second, "exclusive")
  assert(not ok and sys.errno_name(errno) == "ETIMEDOUT", why)
  local shared, shared_why, shared_errno = sys.flock(second, "shared", 30)
  assert(not shared and sys.errno_name(shared_errno) == "ETIMEDOUT", shared_why)
  assert(sys.flock(first, "unlock"))
  assert(sys.flock(second, "shared"))
  assert(sys.flock(first, "shared"))
  local again, again_why, again_errno = sys.flock(first, "exclusive")
  assert(not again and sys.errno_name(again_errno) == "ETIMEDOUT", again_why)
  assert(sys.close(second))
  assert(sys.flock(first, "exclusive", -1))
  local third = assert(sys.open(path, sys.O_RDONLY, 0))
  assert(sys.close(first))
  assert(sys.flock(third, "exclusive"))
  assert(sys.close(third))
  ok, why, errno = sys.flock(third, "exclusive")
  assert(not ok and why ~= "" and errno == sys.EBADF, why)
  raises(sys.flock, 0, "both")
  raises(sys.flock, 0, "exclusive", -2)
  raises(sys.flock, 0, "exclusive", 1 << 40)
end

--- `flock_kind` says whether a flock and an fcntl lock -- SQLite's --
--- exclude each other: with an exclusive flock held through one open of
--- a file, SQLite's write lock through another is taken where they are
--- "apart" and refused where they are "shared". A descriptor not open
--- fails, EBADF.
local function test_flock_kind_says_whether_a_flock_excludes_an_fcntl_lock(tmp: string)
  local path = tmp .. "/lock.db"
  local fd = assert(sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x180))
  local kind, trouble = sys.flock_kind(fd)
  assert(kind ~= nil and (kind == "apart" or kind == "shared"), trouble)
  assert(sys.flock(fd, "exclusive"))
  local db = assert(Sqlite.open(path, { writable = true }))
  -- Asked once: a connection waits a minute for a lock by default.
  assert(db:exec("PRAGMA busy_timeout = 0"))
  local taken, why = db:exec("BEGIN IMMEDIATE")
  assert((taken == true) == (kind == "apart"), kind .. ": " .. tostring(why))
  assert(db:close())
  assert(sys.close(fd))
  local none, said, errno = sys.flock_kind(fd)
  failed(none, said, errno)
  assert(errno == sys.EBADF, said)
end

--- Whether the wake pipe of the open guards has a byte to read.
local function woken(fd: integer): boolean
  local revents = assert(sys.poll({ fd }, { sys.POLLIN }, 0))
  return (revent(revents, 1) & sys.POLLIN) ~= 0
end

--- Guards nest. A signal moves the stamp every guard reads and wakes
--- the pipe; the handler stays until the last guard closes, which
--- closes the pipe. Closing the inner guard hands the waits to the
--- outer, which has not read the signal the inner did: a lock's wait
--- ends at it then, though it did not under the inner guard.
local function test_signal_guards_nest_and_the_outer_sees_what_the_inner_read(tmp: string)
  local unit = process.SIGNAL_STAMP_UNIT
  local path = tmp .. "/lock"
  local first = assert(sys.open(path, sys.O_RDONLY | sys.O_CREAT, 0x180))
  local second = assert(sys.open(path, sys.O_RDONLY, 0))
  assert(sys.flock(first, "exclusive"))
  local outer = assert(process.guard_child_signals())
  local fd = process.child_signal_fd()
  assert(fd >= 0 and not woken(fd))
  local inner = assert(process.guard_child_signals())
  assert(inner == outer and process.child_signal_fd() == fd)
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  assert(woken(fd), "a caught signal left the pipe unreadable")
  local seen = process.child_signal_read(true)
  assert(seen > outer and seen % unit == sys.SIGTERM, tostring(seen))
  local ok, why, errno = sys.flock(second, "exclusive", 50)
  assert(not ok and sys.errno_name(errno) == "ETIMEDOUT", why)
  assert(process.unguard_child_signals(outer) == seen)
  assert(process.child_signal_fd() == fd, "an inner close closed the pipe")
  ok, why, errno = sys.flock(second, "exclusive", -1)
  assert(not ok and errno == sys.EINTR, why)
  -- Still caught, not acted on: the process outlives it.
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  local later = process.child_signal_read(true)
  assert(later // unit == seen // unit + 1 and later % unit == sys.SIGINT, tostring(later))
  assert(process.unguard_child_signals(0) == later)
  assert(process.child_signal_fd() == -1)
  assert(process.unguard_child_signals(0) == later, "a close with none open closes nothing")
  assert(sys.close(first))
  assert(sys.close(second))
end

--- An inner guard sees nothing of a signal caught before it opened: a
--- lock's wait under it runs to its timeout.
local function test_an_inner_signal_guard_sees_no_earlier_signal(tmp: string)
  local path = tmp .. "/lock"
  local first = assert(sys.open(path, sys.O_RDONLY | sys.O_CREAT, 0x180))
  local second = assert(sys.open(path, sys.O_RDONLY, 0))
  assert(sys.flock(first, "exclusive"))
  local outer = assert(process.guard_child_signals())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local inner = assert(process.guard_child_signals())
  assert(inner > outer)
  local ok, why, errno = sys.flock(second, "exclusive", 50)
  assert(not ok and sys.errno_name(errno) == "ETIMEDOUT", why)
  assert(process.unguard_child_signals(outer))
  assert(process.unguard_child_signals(0))
  assert(sys.close(first))
  assert(sys.close(second))
end

--- A wait for a lock ends when a guard catches a signal, as every
--- other wait in the tree does, however long it had left.
local function test_flock_waiting_ends_on_a_caught_signal(tmp: string)
  local path = tmp .. "/lock"
  local first = assert(sys.open(path, sys.O_RDONLY | sys.O_CREAT, 0x180))
  local second = assert(sys.open(path, sys.O_RDONLY, 0))
  assert(sys.flock(first, "exclusive"))
  assert(process.guard_child_signals())
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  local ok, why, errno = sys.flock(second, "exclusive", -1)
  local caught = assert(process.unguard_child_signals(0))
  assert(caught % process.SIGNAL_STAMP_UNIT == sys.SIGINT, tostring(caught))
  assert(not ok and errno == sys.EINTR, why)
  assert(sys.close(first))
  assert(sys.close(second))
end

--- A failure's message is the table's (core/errnos.c), not libc's: a
--- symbolic link loop reads "Symbolic link loop" on every OS, where
--- macOS's strerror says "Too many levels of symbolic links".
local function test_a_failure_s_message_is_the_same_words_on_every_os(tmp: string)
  assert(sys.symlink(tmp .. "/b", tmp .. "/a"))
  assert(sys.symlink(tmp .. "/a", tmp .. "/b"))
  local fd, message, number = sys.open(tmp .. "/a", sys.O_RDONLY, 0)
  assert(fd == nil)
  assert(message == "Symbolic link loop", message)
  assert(sys.errno_name(number) == "ELOOP", tostring(sys.errno_name(number)))
  assert(sys.errno_message(number) == message)
end

--- An errno's name is the one <errno.h> gives it, whatever this OS
--- numbers it; a number the table holds no entry for has none.
local function test_an_errno_is_named_as_errno_h_names_it()
  local named: {{string | integer}} = {
    { "ENOENT", sys.ENOENT }, { "EEXIST", sys.EEXIST }, { "EACCES", sys.EACCES },
    { "EINTR", sys.EINTR }, { "EAGAIN", sys.EAGAIN }, { "ENOTEMPTY", sys.ENOTEMPTY },
    { "EXDEV", sys.EXDEV }, { "EOPNOTSUPP", sys.EOPNOTSUPP }, { "EPERM", sys.EPERM },
    { "ENOSPC", sys.ENOSPC }, { "EINVAL", sys.EINVAL }, { "ENOMEM", sys.ENOMEM },
  }
  for _, pair in ipairs(named) do
    local name, number = pair[1], pair[2]
    if name is string and number is integer then
      assert(sys.errno_name(number) == name, name .. " is named " ..
          tostring(sys.errno_name(number)))
    end
  end
  assert(sys.errno_name(0) == nil and sys.errno_name(-1) == nil)
  assert(sys.errno_message(-1) == "No error information")
  Test.raises(function() sys.errno_name("ENOENT" as integer) end) -- checked: cast_refused
end

--- Every errno a macOS call can fail with is named and worded, those
--- musl has no words for among them: a spawned file of the wrong
--- architecture fails with EBADARCH, not "No error information".
local function test_the_errnos_only_macos_has_are_named_there()
  local uname = assert(sys.uname())
  local names: mut {string:string} = {}
  for number = 1, 4095 do
    local name = sys.errno_name(number)
    if name ~= nil then
      names[name] = sys.errno_message(number)
    end
  end
  for _, name in ipairs({ "EBADARCH", "EBADEXEC", "EBADMACHO", "ESHLIBVERS", "EAUTH",
      "ENEEDAUTH", "EDEVERR", "EPWROFF", "ENOATTR", "EFTYPE", "EQFULL" }) do
    if uname.sysname == "Darwin" then
      assert(names[name] ~= nil and names[name] ~= "No error information", name .. " is unnamed")
    else
      assert(names[name] == nil, name .. " is a macOS errno, named on " .. uname.sysname)
    end
  end
end

--- `access` asks with this process's own ids: it may read and write a
--- file it made, run it only once an execute bit it holds is set, and
--- a missing path or a mode outside R_OK, W_OK and X_OK fails or raises.
local function test_access_asks_what_this_process_may_do(tmp: string)
  local path = tmp .. "/file"
  local _, _ = sys.close(create(path))
  assert(sys.access(path, 0))
  assert(sys.access(path, sys.R_OK | sys.W_OK))
  do
    local got, got_why, got_errno = sys.access(path, sys.X_OK)
    failed_with(sys.EACCES, got, got_why, got_errno)
  end
  assert(sys.chmod(path, 0x1c0))
  assert(sys.access(path, sys.X_OK))
  local searchable, _ = sys.access(tmp, sys.X_OK)
  assert(searchable, "a directory it may search")
  do
    local got, got_why, got_errno = sys.access(tmp .. "/missing", 0)
    failed_with(sys.ENOENT, got, got_why, got_errno)
  end
  raises(sys.access, path, 0x100)
end

--- `mkfifo` makes a named pipe, which `lstat` calls "fifo" and a
--- second make refuses; opened with O_NONBLOCK, its reading end opens
--- with no writer rather than waiting for one.
local function test_mkfifo_makes_a_named_pipe(tmp: string)
  local path = tmp .. "/pipe"
  assert(sys.mkfifo(path, 0x180))
  local st = assert(sys.lstat(path))
  assert(st.kind == "fifo" and (st.mode & 0x1ff) == 0x180, st.kind)
  do
    local got, got_why, got_errno = sys.mkfifo(path)
    failed_with(sys.EEXIST, got, got_why, got_errno)
  end
  local reader = assert(sys.open(path, sys.O_RDONLY | sys.O_NONBLOCK))
  assert(sys.read(reader, 64) == "")
  local _, _ = sys.close(reader)
end

--- O_NOFOLLOW refuses a link where the path ends, and opens the file it
--- would have led to.
local function test_o_nofollow_refuses_a_final_link(tmp: string)
  local path = tmp .. "/file"
  local _, _ = sys.close(create(path))
  assert(sys.symlink("file", tmp .. "/link"))
  do
    local got, got_why, got_errno = sys.open(tmp .. "/link", sys.O_RDONLY | sys.O_NOFOLLOW)
    failed(got, got_why, got_errno)
  end
  local _, _ = sys.close((assert(sys.open(path, sys.O_RDONLY | sys.O_NOFOLLOW))))
end

--- Full storage flush is an explicit Darwin operation, not an alias for
--- fsync elsewhere. The file remains the caller's on either outcome.
local function test_full_fsync_has_native_or_unsupported_effect_shape(tmp: string)
  local fd = create(tmp .. "/full-flush")
  assert(sys.write(fd, "data"))
  local ok, trouble, errno = sys.full_fsync(fd)
  local names = assert(sys.uname())
  if names.sysname == "Darwin" then
    assert(ok == true, tostring(trouble))
    assert(answers(sys.full_fsync, fd) == 1, "a success answers one value")
  else
    assert(ok == false, "unsupported full flush must not report success")
    failed_with(sys.ENOSYS, ok, trouble, errno)
  end
  assert(sys.fstat(fd), "full_fsync closed its caller's descriptor")
  local synced, _ = Fs.from_fd(fd):sync()
  assert(synced, "the ordinary sync of a File remains available")
  assert(sys.close(fd))
  local closed, why, number = sys.full_fsync(fd)
  assert(closed == false, "a closed descriptor must not be flushed")
  failed_with(if names.sysname == "Darwin" then sys.EBADF else sys.ENOSYS end, closed, why, number)
end

--- Descriptor validation precedes platform dispatch, including on hosts
--- that do not implement the operation.
local function test_full_fsync_validates_its_descriptor()
  raises(sys.full_fsync, {}) -- checked: literal_needs_type
  raises(sys.full_fsync, 1.5)
  raises(sys.full_fsync, 1 << 40)
end

--- A field spawn's options do not name raises, naming it, before anything
--- starts, at every level of the options: a misspelled field passed over
--- would start a child without the hold it asked for.
local function test_spawn_refuses_a_field_it_does_not_take()
  local path, argv = "/never-started", { "/never-started" }
  local function refused(why: string, says: string)
    assert(why:find(says, 1, true) ~= nil, why)
  end
  refused(raises(process.spawn, { path = path, argv = argv, enviroment = { A = "b" } }),
    "options: enviroment is not one of its fields")
  refused(raises(process.spawn, { path = path, argv = argv, sandbox = { ofline = true } }),
    "sandbox: ofline is not one of its fields")
  refused(raises(process.spawn, { path = path, argv = argv, sandbox = { unveil = { read = { "/" } } } }),
    "sandbox: unveil: read is not one of its fields")
  refused(raises(process.spawn, { path = path, argv = argv,
    sandbox = { unveil = { binds = { { path = "/", writeable = true } } } } }),
    "sandbox: a bind: writeable is not one of its fields")
  refused(raises(process.spawn, { path = path, argv = argv, credentials = { user = 1, group = 1, groups = { 1 } } }),
    "credentials: groups is not one of its fields")
  -- A key is matched whole: one that names a field up to a NUL is none.
  refused(raises(process.spawn, { path = path, argv = argv,
    credentials = { ["user"] = 1, ["group"] = 1, ["group\0"] = 2 } }), "is not one of its fields")
end

--- The raw boundary validates both IDs independently of Child.Options.
local function test_spawn_credentials_reject_incomplete_and_reserved_ids()
  for index, credentials in ipairs({ -- checked: cast_refused
      {}, { user = 1 }, { group = 1 }, { user = 0, group = 1 }, -- checked: literal_needs_type
      { user = 1, group = -1 }, { user = 4294967295, group = 1 },
      { user = 1.5, group = 1 } as raw_process.Credentials, -- checked: cast_refused
  } as {raw_process.Credentials}) do
    local ok, why = pcall(process.spawn, { path = "/never-started", argv = { "/never-started" },
      credentials = credentials })
    assert(not ok and tostring(why):find("credentials", 1, true) ~= nil, tostring(index) .. ": " .. tostring(why))
  end
  local ok, why = pcall(process.spawn, { path = "/never-started", argv = { "/never-started" },
    sandbox = { offline = true }, credentials = { user = 1, group = 1 } })
  assert(not ok and tostring(why):find("credentials: exclude", 1, true) ~= nil, tostring(why))
end

--- Even when the platform or caller cannot set credentials, refusal
--- retains spawn's runtime-error shape and never executes the target.
local function test_spawn_credentials_runtime_refusal(tmp: string)
  local probe = probe_in(tmp)
  local marker = tmp .. "/credential-exec"
  local pid, trouble, errno = process.spawn({ path = probe, argv = { probe, "append", marker, "wrong" },
    cwd = tmp .. "/absent", credentials = { user = 65532, group = 65532 } })
  failed(pid, trouble, errno)
  assert(not assert(Fs.status(marker)).exists)
end

--- What spawn raises for `sandbox` taken as a raw table, malformed.
local function refused_sandbox(fields: any): string
  -- `pcall` in a chunk loaded as text, which no checker reads: the checker refuses a malformed `sandbox` where it reads the call.
  local call = assert(load("return pcall(...)"))
  local ok, trouble = call(process.spawn, { path = "/missing", argv = { "/missing" }, sandbox = fields })
  assert(ok == false, "spawn took a malformed sandbox")
  return tostring(trouble)
end

local function test_a_policys_sandbox_fields_are_checked_before_a_start()
  local function says(trouble: string, text: string)
    assert(trouble:find(text, 1, true), trouble)
  end
  says(refused_sandbox({ proc = 1 }), "proc must be a boolean")
  local excluded: raw_process.Sandbox = { proc = true, unveil = { binds = { { path = "/", idmap = false } } } }
  says(refused_sandbox(excluded), "proc and unveil exclude each other")
  says(refused_sandbox({ sockets = { "inet" } }), "sockets require promises")
  says(refused_sandbox({ promises = {}, sockets = { "packet" } }), "a socket family is") -- checked: literal_needs_type
  says(refused_sandbox({ promises = {}, sockets = { "inet" } }), "sockets require offline") -- checked: literal_needs_type
  says(refused_sandbox({ relay = { fd = 3 } }), "relay requires offline")
  local both: raw_process.Sandbox = { promises = {}, sockets = { "inet" }, online = true, offline = true }
  says(refused_sandbox(both), "online and offline exclude each other")
  local unsocketed: raw_process.Sandbox = { promises = {}, online = true }
  says(refused_sandbox(unsocketed), "online needs sockets of \"inet\" alone")
  local unix_online: raw_process.Sandbox = { promises = {}, sockets = { "inet", "unix" }, online = true }
  says(refused_sandbox(unix_online), "online needs sockets of \"inet\" alone")
  says(refused_sandbox({ online = "yes" }), "online must be a boolean")
  says(refused_sandbox({ relay = 3 }), "relay must be a table")
  says(refused_sandbox({ relay = {}, offline = true }), "relay's fd must be a descriptor") -- checked: literal_needs_type
  local below: raw_process.Sandbox = { relay = { fd = -1 }, offline = true }
  says(refused_sandbox(below), "relay's fd is out of range")
  local standard: raw_process.Sandbox = { relay = { fd = 2 }, offline = true }
  says(refused_sandbox(standard), "relay's fd is out of range")
  says(refused_sandbox({ relay = { fd = 3, ports = { 4000, 4000 } }, offline = true }),
    "a relay's two ports differ")
  says(refused_sandbox({ relay = { fd = 3, ports = { 1 } }, offline = true }),
    "relay's ports are two ports")
  local named: {integer | string} = { 1, "x" }
  says(refused_sandbox({ relay = { fd = 3, ports = named }, offline = true }),
    "a relay port is an integer")
  says(refused_sandbox({ relay = { fd = 3, ports = { 0, 1 } }, offline = true }),
    "a relay port is 1 to 65535")
  says(refused_sandbox({ relay = { fd = 3, ports = { 1, 65536 } }, offline = true }),
    "a relay port is 1 to 65535")
  says(refused_sandbox({ unveil = { tmp = 4096 } }), "unveil's binds must be a list")
  says(refused_sandbox({ promises = {}, sockets = "inet" }), "sockets must be a list") -- checked: literal_needs_type
  local bound: {raw_process.Bind} = {}
  says(refused_sandbox({ unveil = { binds = bound, tmp = 0 } }), "unveil's tmp is a size in bytes")
  says(refused_sandbox({ unveil = { binds = bound, tmp = "big" } }), "unveil's tmp is a size in bytes")
  says(refused_sandbox({ unveil = { binds = bound, tmp_exec = 1 } }), "unveil's tmp_exec must be a boolean")
  says(refused_sandbox({ unveil = { binds = bound, tmp_exec = true } }), "unveil's tmp_exec requires tmp")
  says(refused_sandbox({ unveil = { binds = bound, above = "tmp" } }), "unveil's above must be absolute")
end

local function test_unveils_binds_are_checked_before_a_start()
  local function says(binds: any, text: string)
    local trouble = refused_sandbox({ unveil = { binds = binds } })
    assert(trouble:find(text, 1, true), trouble)
  end
  says("/x", "unveil's binds must be a list")
  says({ "/x" }, "a bind is a table")
  says({ { path = "x" } }, "a bind's path must be absolute")
  says({ { path = "/x", at = "relative" } }, "a bind is at an absolute name")
  says({ { path = "/x", at = "/" } }, "a bind is at an absolute name")
  says({ { path = "/x", at = "/.old/y" } }, "no name beneath /.old")
  says({ { path = "/x", at = "/y" }, { path = "/z", at = "/y" } }, "two paths are bound at one name")
end

--- The C functions behind typed wrappers refuse a value of the wrong kind themselves: the wrappers declare the kind, so
--- a checked run fails a call that hands them one, and only the raw function is handed it here. `equal` compares a MAC
--- or token, which a number must not convert into.
local function test_the_c_functions_refuse_what_is_no_string_or_count()
  raises(hash.equal, 123, "123")
  raises(hash.equal, "123", 123)
  raises(hash.equal, print, "1")
  raises(hash.equal, "1", nil)
  raises(process.user, 123)
  raises(process.user, print)
  local corpus = assert(load("local raw, dims = ... return raw.corpus(dims)", "=raw_corpus", "t"))
  local vector = require("internal.cosmic.vector")
  raises(corpus, vector, 1.5)
  raises(corpus, vector, nil)
end

--- `lock_holder` names no holder of a byte nobody locks, nor this
--- process for a lock of its own, which excludes nothing of its own; a
--- negative range is refused.
local function test_lock_holder_names_no_lock_of_this_process(tmp: string)
  local path = tmp .. "/locked"
  assert(Fs.write(path, "x"))
  local db = assert(Sqlite.open(path .. ".db", { writable = true }))
  assert(db:exec("CREATE TABLE t (x); BEGIN IMMEDIATE; INSERT INTO t VALUES (1)"))
  local fd = assert(sys.open(path .. ".db", sys.O_RDONLY, 0))
  assert(sys.lock_holder(fd, 1073741825, 1) == 0, "this process's own lock was named")
  local plain = assert(sys.open(path, sys.O_RDONLY, 0))
  assert(sys.lock_holder(plain, 0, 0) == 0)
  local none, _, number = sys.lock_holder(plain, -1, 1)
  assert(none == nil and number == sys.EINVAL)
  assert(sys.close(plain))
  assert(db:exec("COMMIT"))
  -- The descriptor is closed after the connection's last lock is let go,
  -- since closing it drops every fcntl lock this process holds on the file.
  assert(sys.close(fd))
  assert(db:close())
end

--- `lock_holder` names the process that holds a lock over the byte
--- asked: a copy of this one that took SQLite's RESERVED lock in rollback
--- mode, until it lets the lock go and ends.
local function test_lock_holder_names_another_process_holding_a_lock(tmp: string)
  local path = tmp .. "/held.db"
  local setup = assert(Sqlite.open(path, { writable = true }))
  assert(setup:exec("PRAGMA journal_mode = DELETE; CREATE TABLE t (x)"))
  assert(setup:close())
  local ready = assert(sys.pipe())
  local go = assert(sys.pipe())
  local pid, why = process.fork(false)
  if pid == 0 then
    local _, _ = sys.close(go.writer)
    local _, _ = sys.close(ready.reader)
    local db = Sqlite.open(path, { writable = true })
    local held = false
    if db ~= nil then held = db:exec("BEGIN IMMEDIATE; INSERT INTO t VALUES (1)") == true end
    local _, _ = sys.write(ready.writer, if held then "y" else "n" end)
    local _, _ = sys.read(go.reader, 1)
    sys.exit(0)
  end
  assert(pid ~= nil, why)
  assert(sys.close(ready.writer))
  assert(sys.close(go.reader))
  local said = sys.read(ready.reader, 1)
  local fd = assert(sys.open(path, sys.O_RDONLY, 0))
  local holder = sys.lock_holder(fd, 1073741825, 1)
  assert(sys.close(go.writer))
  assert(fork_status_of(pid) == 0)
  assert(sys.close(ready.reader))
  assert(said == "y", "the copy took no lock")
  assert(holder == pid, "the holder was " .. tostring(holder) .. ", not " .. tostring(pid))
  assert(sys.lock_holder(fd, 1073741825, 1) == 0, "a lock outlived the process that held it")
  assert(sys.close(fd))
end

--- `lock_bytes` takes a lock for one open file: another open of it in this process is refused the same bytes, and the close of another
--- one releases nothing.
local function test_lock_bytes_is_of_one_open_file(tmp: string)
  local path = tmp .. "/bytes"
  assert(Fs.write(path, "x"))
  local one, two = assert(sys.open(path, sys.O_RDWR, 0)), assert(sys.open(path, sys.O_RDWR, 0))
  assert(sys.lock_bytes(one, "exclusive", 10, 5))
  local got, _, errno = sys.lock_bytes(two, "shared", 14, 1)
  assert(not got and errno == sys.EAGAIN)
  assert(sys.lock_bytes(two, "shared", 15, 1))
  assert(sys.close(assert(sys.open(path, sys.O_RDONLY, 0))))
  local still, _, _ = sys.lock_bytes(two, "shared", 10, 1)
  assert(not still, "the close of another open file released the lock")
  assert(sys.lock_holder(two, 10, 1) ~= 0, "the lock is not seen by an fcntl lock")
  local free, _, in_use = sys.lock_bytes(two, "test", 10, 1)
  assert(not free and in_use == sys.EAGAIN)
  assert(sys.lock_bytes(one, "test", 10, 1))
  assert(sys.lock_bytes(two, "test", 5, 1))
  assert(sys.lock_bytes(one, "unlock", 10, 5))
  assert(sys.lock_bytes(two, "exclusive", 10, 5))
  local reads = assert(sys.open(path, sys.O_RDONLY, 0))
  local wrote, _, no_write = sys.lock_bytes(reads, "exclusive", 100, 1)
  assert(not wrote and no_write == sys.EBADF)
  local below, _, no_range = sys.lock_bytes(reads, "shared", -1, 1)
  assert(not below and no_range == sys.EINVAL)
  for _, fd in ipairs({ one, two, reads }) do
    assert(sys.close(fd))
  end
end

--- `epoll_closed` notes a number closed while a set holds it, and nothing closed after its "del" or never added: a turn
--- that closes many files no wait is on reads none of them.
local function test_epoll_closed_notes_only_numbers_a_set_holds()
  local made, _, errno = sys.epoll_create()
  if made == nil then
    -- Off Linux every epoll call fails with ENOSYS, and a run polls with poll(2).
    assert(errno == sys.ENOSYS)
    local ends = assert(sys.pipe())
    local ok, _, ctl_errno = sys.epoll_ctl(ends.reader, "add", ends.writer, sys.POLLIN, 0)
    local ready, _, wait_errno = sys.epoll_wait(ends.reader, 0)
    local closed = process.epoll_closed(-1)
    local _, _ = sys.close(ends.reader)
    local _, _ = sys.close(ends.writer)
    assert(not ok and ctl_errno == sys.ENOSYS and ready == nil and wait_errno == sys.ENOSYS)
    assert(closed == true, "no number is noted where no set holds one")
    return
  end
  local epoll: integer = made
  local _ = process.epoll_closed(-1)
  local held, dropped, never = assert(sys.pipe()), assert(sys.pipe()), assert(sys.pipe())
  assert(sys.epoll_ctl(epoll, "add", held.reader, sys.POLLIN, 1))
  assert(sys.epoll_ctl(epoll, "add", dropped.reader, sys.POLLIN, 2))
  assert(sys.epoll_ctl(epoll, "del", dropped.reader, 0, 0))
  for _, fd in ipairs({ held.reader, dropped.reader, never.reader }) do
    local _, _ = sys.close(fd)
  end
  local closed, then_closed = process.epoll_closed(epoll), process.epoll_closed(epoll)
  for _, fd in ipairs({ held.writer, dropped.writer, never.writer, epoll }) do
    local _, _ = sys.close(fd)
  end
  local _ = process.epoll_closed(-1)
  assert(not (closed is boolean) and #closed == 1 and closed[1] == held.reader, "only the held number is noted")
  assert(then_closed == true, "a read empties the list")
end

--- `epoll_end` closes a number none of whose closes is noted. macOS has no epoll, so there a pipe's end stands for the
--- instance, as this is what enters the call on that platform.
local function test_epoll_end_closes_a_number_with_no_close_noted()
  local ends = assert(sys.pipe())
  local _ = process.epoll_closed(-1)
  assert(process.epoll_end(ends.writer), "no close of the number is noted")
  assert(sys.read(ends.reader, 1) == "", "the write end is closed")
  assert(sys.close(ends.reader))
  local _ = process.epoll_closed(-1)
end

--- An instance is the caller's to close until its number is closed or made another file's, another instance's too:
--- `epoll_closed` says so as it reads, and `epoll_end` leaves such a number alone. `epoll_end`'s own close is not told
--- of, so the next instance on the number is the caller's.
local function test_an_epoll_instance_is_closed_only_while_it_is_the_callers()
  local made, _, _ = sys.epoll_create()
  if made == nil then
    Test.skip("no epoll here")
    return
  end
  local epoll: integer = made
  local _ = process.epoll_closed(-1)
  assert(process.epoll_end(epoll), "the caller's own is closed")
  local again = assert(sys.epoll_create())
  assert(again == epoll, "the least free number is taken again")
  assert(process.epoll_closed(again) == true, "the caller's own close is not told of")
  local ends = assert(sys.pipe())
  assert(sys.dup2(ends.reader, again))
  assert(not process.epoll_end(again), "the number is the program's")
  assert(sys.write(ends.writer, "x") == 1)
  assert(sys.read(again, 1) == "x", "a program's file on the number stays open")
  assert(process.epoll_closed(again) == false, "the number is the program's")
  assert(sys.close(again))
  local _ = process.epoll_closed(-1)
  local own = assert(sys.epoll_create())
  assert(sys.close(own))
  local theirs = assert(sys.epoll_create())
  assert(theirs == own and not process.epoll_end(own), "a program's instance on the number stays open")
  for _, fd in ipairs({ ends.reader, ends.writer, theirs }) do
    assert(sys.close(fd))
  end
  local _ = process.epoll_closed(-1)
end
