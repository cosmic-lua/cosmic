--- Memory bounds of cosmic.git's network input, read with the checked
--- core's heap mark ([`testing.heap_peak`]), which counts the Lua heap and
--- the core's C heap through the state's allocator. Another core has no
--- such mark, so this module requires `checked`.

local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Rand = require("cosmic.rand")
local Test = require("cosmic.test")
local testing = require("internal.cosmic.testing")

Test.policy{ requires = { "checked" } }

--- A repository at `root` with no commits, whose HEAD names `main`.
local function init(root: string): Git.Repo
  for _, dir in ipairs({ "/.git/objects", "/.git/refs/heads" }) do
    assert(Fs.mkdirs(root .. dir))
  end
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/config", "[user]\n\tname = T\n\temail = t@example.com\n"))
  return assert(Git.open(root))
end

--- A pack of one commit of `count` files of `size` random bytes each,
--- which deflate does not shrink: the pack is about as large as what it
--- holds.
local function random_pack(tmp: string, count: integer, size: integer): string
  local source = init(tmp .. "/source")
  local paths: mut {string} = {}
  for i = 1, count do
    local path = "f" .. tostring(i)
    assert(Fs.write(source.worktree .. "/" .. path, assert(Rand.entropy(size))))
    paths[#paths + 1] = path
  end
  assert(source:add(paths))
  assert(source:commit({ message = "random\n" }))
  return (assert(source:pack({ "HEAD" }, {})))
end

--- The mark sees what a call allocates and lets go of: a 4 MiB string
--- made and dropped raises the peak by at least that, not what is held.
local function test_heap_peak_sees_a_passing_allocation()
  collectgarbage()
  testing.heap_peak(true)
  do
    local big = string.rep("x", 4 << 20)
    assert(#big == (4 << 20))
  end
  collectgarbage()
  local peak, now = testing.heap_peak()
  assert(peak >= (4 << 20), "peak rose " .. tostring(peak))
  assert(now < (1 << 20), "still held " .. tostring(now))
end

--- index_pack keeps a 16 MiB pack gaining less than twice the pack at
--- its peak, garbage the collector has not yet taken included, beside
--- the pack the caller holds. (Measured 2026-12-10: under 1.5 times with
--- the collector's pause at 100; 2.7 times at the default 250, most of
--- it garbage the runner's own heap lets pile up.)
local function test_index_pack_peak_is_under_twice_the_pack(tmp: string)
  local root = tmp .. "/r"
  local repo = init(root)
  local pack = random_pack(tmp, 128, 128 << 10)
  -- The collector runs a cycle once the heap doubles, not at 2.5 times,
  -- so its garbage is bounded by what is live, not by the runner's.
  local pause = collectgarbage("param", "pause", 100)
  collectgarbage()
  testing.heap_peak(true)
  local n, why = repo:index_pack(pack)
  local added = testing.heap_peak()
  collectgarbage("param", "pause", pause)
  assert(n == 130, tostring(why))
  assert(added < 2 * #pack, "index_pack's peak rose " .. tostring(added) .. " bytes over a " .. tostring(#pack) ..
      "-byte pack: past twice the pack")
  assert(Fs.status(root .. "/.git/objects/pack/pack-" .. Codec.hex(pack:sub(-20)) .. ".idx"))
end
