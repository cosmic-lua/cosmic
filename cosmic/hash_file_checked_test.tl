--- [`Hash.file`] feeds the hasher through the core's own buffer
--- (`feed_fd`), making no string per chunk. Read with the checked core's heap mark
--- ([`testing.heap_peak`]); another core has no such mark, so this
--- module requires `checked`.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Test = require("cosmic.test")
local testing = require("internal.cosmic.testing")

Test.policy{ requires = { "checked" } }

--- Hashing a 4 MiB file allocates far less than one chunk.
local function test_file_allocates_no_chunk(tmp: string)
  local body = string.rep("0123456789abcdef", 1 << 18)
  local path = tmp .. "/big"
  assert(Fs.write(path, body))
  local want = Hash.sha256(body)
  collectgarbage()
  testing.heap_peak(true)
  local digest = Hash.file("sha256", path)
  local peak = testing.heap_peak()
  assert(digest == want)
  assert(peak < (64 << 10), "Hash.file allocated " .. tostring(peak) .. " bytes at its peak")
end
