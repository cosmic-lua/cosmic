--- Worked examples for [`cosmic.sys`], the syscall table, for the calls
--- no other module wraps. Shown by `cosmic docs` under the symbol each
--- one demonstrates and run by `cosmic test` like any other test.

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local Example = {} -- checked: literal_needs_type

--- A fresh directory holding `hello.txt`, which says "hello, world".
local function scratch(): string, string
  local dir = assert(Fs.mkdtemp("cosmic-sys-example-"))
  local path = dir .. "/hello.txt"
  assert(Fs.write(path, "hello, world"))
  return dir, path
end

local function clean(dir: string, path: string)
  assert(Fs.remove(path))
  assert(sys.rmdir(dir))
end

--- [`sys.pread`] reads from an explicit offset, leaving the
--- descriptor's own offset where it was.
function Example.pread()
  local dir, path = scratch()
  local fd = assert(sys.open(path, sys.O_RDONLY))
  local word = assert(sys.pread(fd, 5, 7))
  print(word)
  assert(word == "world", word)
  assert(sys.close(fd))
  clean(dir, path)
end

--- [`sys.copy_file_range`] copies between two open files with no
--- read into this program, and moves both offsets; a system without the
--- call answers ENOSYS. [`cosmic.fs`]'s `copy_tree` copies with it.
function Example.copy_file_range()
  local dir, path = scratch()
  local from = assert(sys.open(path, sys.O_RDONLY))
  local to = assert(sys.open(dir .. "/copy", sys.O_WRONLY | sys.O_CREAT, 0x180))
  local copied, trouble, errno = sys.copy_file_range(from, to, 5)
  if copied == nil and errno == sys.ENOSYS then
    print("copy_file_range is unavailable on this platform")
  else
    assert(copied == 5, trouble)
    print(assert(Fs.read(dir .. "/copy")))
  end
  assert(sys.close(from))
  assert(sys.close(to))
  assert(Fs.remove(dir .. "/copy"))
  clean(dir, path)
end

--- [`sys.lseek`] moves a descriptor's offset and returns the new
--- one: from the end, it is the file's size.
function Example.lseek()
  local dir, path = scratch()
  local fd = assert(sys.open(path, sys.O_RDONLY))
  local size = assert(sys.lseek(fd, 0, sys.SEEK_END))
  print(size)
  assert(size == 12, tostring(size))
  assert(sys.close(fd))
  clean(dir, path)
end

--- [`sys.fstat`] describes an open descriptor rather than a path.
function Example.fstat()
  local dir, path = scratch()
  local fd = assert(sys.open(path, sys.O_RDONLY))
  local stat = assert(sys.fstat(fd))
  print(stat.kind, stat.size)
  assert(stat.kind == "file" and stat.size == 12, stat.kind)
  assert(sys.close(fd))
  clean(dir, path)
end

--- [`sys.lstat`] describes a path itself, a symbolic link rather
--- than its target; a failure returns nil, the error, and the errno.
function Example.lstat()
  local dir, path = scratch()
  local stat = assert(sys.lstat(dir))
  print(stat.kind)
  assert(stat.kind == "dir", stat.kind)
  clean(dir, path)
  local gone, _, errno = sys.lstat(dir)
  assert(gone == nil and errno == sys.ENOENT, tostring(errno))
end

--- [`sys.utimensat`] sets an access time, a modification time or
--- both, each as seconds and nanoseconds the way a Stat reports them;
--- nil seconds leave that time as it was.
function Example.utimensat()
  local dir, path = scratch()
  assert(sys.utimensat(path, 86400, 0, nil, nil))
  local stat = assert(sys.stat(path))
  print(stat.atime)
  assert(stat.atime == 86400 and stat.atime_ns == 0)
  clean(dir, path)
end

--- [`sys.chmod`] sets a path's permission bits.
function Example.chmod()
  local dir, path = scratch()
  assert(sys.chmod(path, assert(math.tointeger(tonumber("600", 8)))))
  local stat = assert(sys.stat(path))
  local bits = string.format("%o", stat.mode & assert(math.tointeger(tonumber("777", 8))))
  print(bits)
  assert(bits == "600", bits)
  clean(dir, path)
end

--- [`sys.chdir`] moves the process to a directory, and
--- [`sys.getcwd`] says where it is.
function Example.chdir()
  local dir, path = scratch()
  local before = assert(sys.getcwd())
  assert(sys.chdir(dir))
  local here = assert(sys.getcwd())
  assert(sys.chdir(before))
  -- A temporary directory can sit under a symbolic link, as /tmp does
  -- on macOS, so compare the last name only.
  print(here:match("[^/]+$") == dir:match("[^/]+$"))
  assert(here:match("[^/]+$") == dir:match("[^/]+$"), here)
  clean(dir, path)
end

--- [`sys.rmdir`] removes an empty directory, and refuses one that
--- is not.
function Example.rmdir()
  local dir, path = scratch()
  local ok, _, errno = sys.rmdir(dir)
  assert(not ok and errno == sys.ENOTEMPTY, tostring(errno))
  assert(Fs.remove(path))
  assert(sys.rmdir(dir))
  print(assert(Fs.status(dir)).is_dir)
end

--- An explicit request for Darwin's device-cache flush. Unsupported
--- platforms report ENOSYS; ordinary fsync is a separate choice, not an
--- equivalent fallback. Neither result proves power-loss durability.
function Example.full_fsync()
  local dir, path = scratch()
  local fd = assert(sys.open(path, sys.O_RDWR))
  local ok, trouble, errno = sys.full_fsync(fd)
  assert(sys.close(fd))
  clean(dir, path)
  if not ok and errno == sys.ENOSYS then
    print("full storage flush is unavailable on this platform")
  else
    assert(ok, trouble)
    print("full storage flush requested")
  end
end

return Example -- checked: export_not_declared
