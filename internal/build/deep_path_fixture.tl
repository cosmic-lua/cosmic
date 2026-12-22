--- A directory whose path is longer than a call can name. Test support.

local sys = require("cosmic.sys")

local record deep_path_fixture
end

local DEEP_PART <const> = string.rep("d", 200)
local DEEP_LEVELS <const> = 24

--- A directory under `tmp` whose whole path is past any platform's PATH_MAX, made and entered one component at a time,
--- since no call can name it whole.
function deep_path_fixture.enter(tmp: string)
  assert(sys.chdir(tmp))
  for _ = 1, DEEP_LEVELS do
    local made, why, errno = sys.mkdir(DEEP_PART)
    assert(made or errno == sys.EEXIST, why)
    assert(sys.chdir(DEEP_PART))
  end
end

--- Removes what [`deep_path_fixture.enter`] made and a socket `s.sock` in it, deepest first, which the harness could
--- not: its own removal names each path whole.
function deep_path_fixture.remove(tmp: string)
  deep_path_fixture.enter(tmp)
  local _, _ = sys.unlink("s.sock")
  for _ = 1, DEEP_LEVELS do
    assert(sys.chdir(".."))
    assert(sys.rmdir(DEEP_PART))
  end
end

return deep_path_fixture
