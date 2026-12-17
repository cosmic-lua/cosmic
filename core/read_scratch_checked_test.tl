--- A small read allocates only the bytes it returns: [`sys.read`] and
--- [`sys.pread`] of up to 64 KiB go through one reused buffer, not a box
--- of the asked size, which the allocator would fault in and purge again
--- on every socket read. Read with the checked core's heap mark
--- ([`testing.heap_peak`]), which counts every allocation through the
--- state's allocator, the box's included. Another core has no such mark,
--- so this module requires `checked`.

local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local testing = require("internal.cosmic.testing")

Test.policy{ requires = { "checked" } }

--- A read's peak: what the heap gained at most while `read` ran.
local function peak_of(read: function(): string): integer, string
  collectgarbage()
  testing.heap_peak(true)
  local got = read()
  local peak = testing.heap_peak()
  return peak, got
end

--- A pipe read asking 64 KiB, or far past it, of a pipe holding 5 bytes
--- allocates about those 5, not 64 KiB or 1 MiB.
local function test_a_small_pipe_read_allocates_what_it_returns()
  local ends = assert(sys.pipe())
  for _, ask in ipairs({ 4096, 1 << 16, 1 << 20, 1 << 50 }) do
    assert(sys.write(ends.writer, "piped") == 5)
    local peak, got = peak_of(function(): string return assert(sys.read(ends.reader, ask)) end)
    assert(got == "piped", got)
    assert(peak < 4096, "a read asking " .. tostring(ask) .. " allocated " .. tostring(peak))
  end
  local _, _ = sys.close(ends.reader)
  local _, _ = sys.close(ends.writer)
end

--- A read of a small file, and the one at its end, allocate about what
--- they return, whatever they ask.
local function test_a_small_file_read_allocates_what_it_returns(tmp: string)
  local fd = assert(sys.open(tmp .. "/a", sys.O_RDWR | sys.O_CREAT, 0x1a4))
  assert(sys.write(fd, "small") == 5)
  for _, ask in ipairs({ 1 << 16, 1 << 50 }) do
    local peak, got = peak_of(function(): string return assert(sys.pread(fd, ask, 0)) end)
    assert(got == "small", got)
    assert(peak < 4096, "a pread asking " .. tostring(ask) .. " allocated " .. tostring(peak))
    peak, got = peak_of(function(): string return assert(sys.pread(fd, ask, 5)) end)
    assert(got == "", got)
    assert(peak < 4096, "a pread at the end asking " .. tostring(ask) .. " allocated " .. tostring(peak))
  end
  local _, _ = sys.close(fd)
end

--- Past 64 KiB a read of a regular file still returns all that is left
--- in one call, and the buffer it reuses for small reads keeps none of
--- it: a small read after a big one returns its own bytes alone.
local function test_a_big_read_is_whole_and_a_small_one_after_it_its_own(tmp: string)
  local big = string.rep("0123456789abcdef", 1 << 13) .. "tail"
  local fd = assert(sys.open(tmp .. "/b", sys.O_RDWR | sys.O_CREAT, 0x1a4))
  assert(sys.write(fd, big) == #big)
  assert(sys.pread(fd, 1 << 50, 0) == big)
  assert(sys.pread(fd, 1 << 50, #big - 4) == "tail")
  assert(sys.lseek(fd, 0, sys.SEEK_SET) == 0)
  assert(sys.read(fd, 1 << 16) == big:sub(1, 1 << 16))
  assert(sys.read(fd, 3) == big:sub((1 << 16) + 1, (1 << 16) + 3))
  local _, _ = sys.close(fd)
end
