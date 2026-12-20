--- A cap meets a writable grant of a file with more than one name
--- ([`Sandbox.caps_unreached`]): another of its names may lie beneath the
--- cap, which a Landlock rule or a bind of the file reaches whatever name
--- it is granted by, and Seatbelt, which holds paths, does not hold.

local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

--- The temporary directory.
Test.policy{ env = { "TMPDIR" } }

--- Why `policy` cannot hold its caps, or "": [`Sandbox.caps_unreached`] of it merged.
local function unreached(policy: Sandbox.Policy): string
  local merged = assert(Sandbox.union(policy))
  return Sandbox.caps_unreached(merged) or ""
end

local function test_a_writable_grant_of_a_hard_link_beside_a_cap_is_refused(tmp: string)
  local base = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(base .. "/data/.git"))
  assert(Fs.mkdirs(base .. "/work"))
  assert(Fs.write(base .. "/data/.git/config", "kept"))
  assert(sys.link(base .. "/data/.git/config", base .. "/work/config"))
  local cap: Sandbox.Grant = { at_most = base .. "/data/.git", letters = "r" }
  local why = unreached({ grants = { { path = base .. "/data", letters = "r" },
    { path = base .. "/work/config", letters = "rw" }, cap } })
  assert(why:find("is a file with 2 names", 1, true) ~= nil, why)
  -- Read alone, or a file of one name, is held.
  assert(unreached({ grants = { { path = base .. "/data", letters = "r" }, { path = base .. "/work/config", letters = "r" },
    cap } }) == "")
  assert(Fs.write(base .. "/work/own", "own"))
  assert(unreached({ grants = { { path = base .. "/data", letters = "r" }, { path = base .. "/work/own", letters = "rw" },
    cap } }) == "")
end
