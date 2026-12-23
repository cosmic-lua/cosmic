--- The release core is built with the stack protector (internal/build/vendor_libs.zig's `harden`), in its own C and every vendored
--- library's: each function with an array or an address-taken local loads a canary from the thread pointer as it
--- starts and again as it returns. Zig's module option (`stack_protector`) is what turns it on for every C file; this
--- counts what it did, so an option that stops reaching C fails here, not in a bisect (one on 2026-11-28 took the
--- option for one that did nothing to C).

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")

Test.policy{ profiles = { "cosmic" }, requires = { "os:linux" } }

--- x86_64's canary load as clang writes it: `mov %fs:0x28, <64-bit register>`, with a REX prefix of W (rax to rdi) or W and R (r8 to r15), and
--- a ModRM byte naming the register and an absolute address, then the address 0x28. Its bytes 0x25 and 0x28 are `%`
--- and `(`, escaped in the pattern.
local canary_load <const> = "\x64[\x48\x4c]\x8b[\x04\x0c\x14\x1c\x24\x2c\x34\x3c]%%%(\0\0\0"

--- The fewest canary loads a protected core holds: the host core had 5784 in 2026-12, and one with the protector off has none.
local fewest <const> = 2000

local function test_the_release_core_carries_stack_canaries()
  if testing.configuration == "sanitized" then
    Test.skip("the checked core is left unhardened: its sanitizers catch what a canary would")
    return
  end
  if assert(sys.uname()).machine ~= "x86_64" then
    Test.skip("the count reads x86_64's canary load; aarch64 loads __stack_chk_guard by address")
    return
  end
  local core = assert(sys.core_path())
  local bytes = assert(Fs.read(core))
  local count = 0
  for _ in bytes:gmatch(canary_load) do
    count = count + 1
  end
  assert(count >= fewest, ("%s holds %d stack canary loads, under %d: is the stack protector off?"):format(core,
    count, fewest))
end
