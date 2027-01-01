--- Small helpers the tests of the tree each need: an element they know is
--- there, a list that holds a string, a scratch directory, a fresh build
--- directory, the open descriptors, a named pipe, more bytes than a pipe
--- holds, what a call writes to a descriptor and a small project. Test support.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local build_paths = require("internal.build.paths")

local record test_support_fixture
  --- The two ends of a pipe.
  record Ends
    reader: integer
    writer: integer
  end
  --- More bytes (4 MiB) than a pipe or fifo holds unread on any host the tests run on, for tests that fill a pipe or
  --- fifo. Linux gives a pipe or fifo 16 pages: 64 KiB when a page is 4 KiB, 256 KiB when it is 16 KiB (as on a
  --- Raspberry Pi 5), and 1 MiB when it is 64 KiB. macOS gives at most 64 KiB.
  OVER_A_PIPE: integer
  --- What a callback leaves for the case that ran it: empty until set.
  record Cell<T>
    mut value?: T
  end
end

test_support_fixture.OVER_A_PIPE = 4 << 20

--- Returns the element of `list` at `index`, asserting that it exists.
function test_support_fixture.nth<T>(list: {T}, index: integer): T
  local found = list[index]
  assert(found ~= nil, "the list has an element at " .. tostring(index))
  return found
end

--- Returns true if `list` contains `value`.
function test_support_fixture.holds(list: {string}, value: string): boolean
  for _, each in ipairs(list) do
    if each == value then return true end
  end
  return false
end

--- Creates `tmp`/scratch with the layout of internal.build.test_key's `scratch` (`real`, and a `tmp` symlink to it)
--- and returns its path. A plan assumes this layout: when it runs its worker as a user of its own, it gives the
--- scratch directory and `real` to that user.
function test_support_fixture.scratch_in(tmp: string): string
  local scratch = tmp .. "/scratch"
  assert(Fs.mkdirs(scratch .. "/real"))
  assert(Fs.symlink("real", scratch .. "/tmp"))
  return scratch
end

--- Returns the build directory for a project rooted at `root`, creating it if it does not exist
--- ([`internal.build.paths.prepare`]).
function test_support_fixture.build_dir(root: string): string
  assert(Fs.mkdirs(root))
  return (assert(build_paths.prepare(root)))
end

--- Returns the open descriptors of this process, each with its target.
function test_support_fixture.descriptors(): string
  local out: mut {string} = {}
  -- Use /dev/fd when there is no /proc (macOS, the BSDs).
  local directory = "/proc/self/fd"
  local is_dir_status, _ = Fs.status(directory)
  local is_dir = is_dir_status ~= nil and is_dir_status.is_dir
  if is_dir ~= true then directory = "/dev/fd" end
  for _, number in ipairs((assert(Fs.list(directory)))) do
    local target, _ = Fs.readlink(directory .. "/" .. number)
    out[#out + 1] = number .. "=" .. (target or "?")
  end
  table.sort(out)
  return table.concat(out, "\n")
end

--- Writes a project of one program, `cmd/hello`, whose main requires `greet` and prints its `hello()`, `hello,
--- <whom>`. `whom`: who the greeting greets.
function test_support_fixture.write_project(root: string, whom: string)
  assert(Fs.mkdirs(root .. "/cmd/hello"))
  assert(Fs.write(root .. "/cmd/hello/main.tl", table.concat({
    'local greet = require("greet")',
    "return function(): integer",
    "  print(greet.hello())",
    "  return 0",
    "end",
    "",
  }, "\n")))
  assert(Fs.write(root .. "/greet.tl", table.concat({
    "local record greet",
    "end",
    "function greet.hello(): string",
    '  return "hello, ' .. whom .. '"',
    "end",
    "return greet",
    "",
  }, "\n")))
end

--- Creates a named pipe `name` in `dir` and returns both ends opened nonblocking. Opens the reading end first because
--- a pipe with no reader refuses a nonblocking writer.
function test_support_fixture.fifo(dir: string, name: string): test_support_fixture.Ends
  local path = dir .. "/" .. name
  assert(sys.mkfifo(path, 384))
  local reader = assert(sys.open(path, sys.O_RDONLY | sys.O_NONBLOCK, 0))
  local writer = assert(sys.open(path, sys.O_WRONLY | sys.O_NONBLOCK, 0))
  return { reader = reader, writer = writer }
end

--- Creates and returns a temporary project root whose o/cosmic.db holds one small table, `t`, of rows that need
--- quoting.
function test_support_fixture.sql_project(): string
  local root = assert(Fs.mkdtemp("cosmic-sql-test-"))
  assert(test_support_fixture.build_dir(root))
  local db = assert(Sqlite.open(test_support_fixture.build_dir(root) .. "/cosmic.db", { writable = true }))
  assert(db:exec("CREATE TABLE t (a, b); INSERT INTO t VALUES " ..
      "(1, 'one'), (NULL, x'00ff'), (1.5, 'tab' || char(9) || 'and\\'), (2.0, ''), " ..
      "(3, char(27) || '[31m' || char(127) || '\\N')"))
  assert(db:close())
  return root
end

--- Runs `run` and returns what it writes to descriptor `fd` (1 or 2), capturing it in a file in `dir`. Restores `fd`
--- even if `run` raises, then re-raises the error.
function test_support_fixture.captured(fd: integer, dir: string, run: function()): string
  local path = dir .. "/captured." .. tostring(fd)
  local file = assert(sys.open(path, sys.O_RDWR | sys.O_CREAT | sys.O_TRUNC, 0x180))
  local saved = assert(sys.dup(fd))
  assert(sys.dup2(file, fd))
  local ok, failure = pcall(run)
  assert(sys.dup2(saved, fd))
  assert(sys.close(saved))
  assert(sys.close(file))
  if not ok then error(failure) end
  return (assert(Fs.read(path)))
end

--- Waits until `is` returns true, and raises after 30 seconds.
function test_support_fixture.wait_for(is: function(): boolean)
  local ends = Clock.monotonic_ns() + Clock.seconds(30)
  while not is() do
    assert(Clock.monotonic_ns() < ends, "it took too long")
    assert(Clock.sleep(Clock.ms(1)))
  end
end

return test_support_fixture
