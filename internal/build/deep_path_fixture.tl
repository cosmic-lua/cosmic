--- A directory whose path is longer than a call can name. Test support.

local sys = require("cosmic.sys")

local record deep_path_fixture
end

local DEEP_PART <const> = string.rep("d", 200)
local DEEP_LEVELS <const> = 24

--- Creates and enters a directory under `tmp` whose full path exceeds any platform's PATH_MAX. It advances one
--- component at a time because no call can name the full path.
function deep_path_fixture.enter(tmp: string)
  assert(sys.chdir(tmp))
  for _ = 1, DEEP_LEVELS do
    local made, why, errno = sys.mkdir(DEEP_PART)
    assert(made or errno == sys.EEXIST, why)
    assert(sys.chdir(DEEP_PART))
  end
end

--- Removes the directories [`deep_path_fixture.enter`] created and a socket `s.sock` inside them, deepest first. The
--- harness cannot remove them because its own removal names each path in full.
function deep_path_fixture.remove(tmp: string)
  deep_path_fixture.enter(tmp)
  local _, _ = sys.unlink("s.sock")
  for _ = 1, DEEP_LEVELS do
    assert(sys.chdir(".."))
    assert(sys.rmdir(DEEP_PART))
  end
end

return deep_path_fixture
