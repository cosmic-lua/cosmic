--- A cap meets a grant that gives more by another name of a file it holds
--- ([`Sandbox.caps_unreached`]): a hard link beside the cap, granted
--- itself or in a directory, which a Landlock rule or a bind of the file
--- reaches whatever name it is granted by, and Seatbelt, which holds
--- paths, does not hold.

local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local SandboxCapsFixture = require("internal.build.sandbox_caps_fixture")

--- The temporary directory.
Test.policy{ env = { "TMPDIR" } }

local unreached = SandboxCapsFixture.unreached

--- Asserts that `policy` is refused for another name of the file `held`, reached at `at`.
local function refused(policy: Sandbox.Policy, at: string, held: string)
  local why = unreached(policy)
  assert(why:find("reaches " .. at .. ", another name of " .. held, 1, true) ~= nil, why)
end

--- A capped `data/.git/config` and an empty `work` beneath `tmp`, by its real path.
local function tree(tmp: string): string
  local base = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(base .. "/data/.git"))
  assert(Fs.mkdirs(base .. "/work/deep"))
  assert(Fs.write(base .. "/data/.git/config", "kept"))
  return base
end

local function test_a_writable_grant_of_a_hard_link_beside_a_cap_is_refused(tmp: string)
  local base = tree(tmp)
  local held = base .. "/data/.git/config"
  assert(sys.link(held, base .. "/work/config"))
  local above: Sandbox.Grant = { path = base .. "/data", letters = "r" }
  local cap: Sandbox.Grant = { at_most = base .. "/data/.git", letters = "r" }
  refused({ grants = { above, { path = base .. "/work/config", letters = "rw" }, cap } }, base .. "/work/config", held)
  -- Read alone, a file of one name, or one whose other name no cap holds, is held.
  assert(Fs.write(base .. "/work/own", "own"))
  assert(sys.link(base .. "/work/own", base .. "/work/deep/own"))
  assert(Fs.write(base .. "/work/one", "one"))
  for _, grant in ipairs({ { path = base .. "/work/config", letters = "r" }, { path = base .. "/work/own", letters = "rw" },
      { path = base .. "/work/one", letters = "rw" } }) do
    local why = unreached({ grants = { above, grant, cap } })
    assert(why == "", grant.path .. ": " .. why)
  end
end

local function test_a_writable_grant_of_a_directory_with_a_hard_link_of_a_capped_file_is_refused(tmp: string)
  local base = tree(tmp)
  local held, linked = base .. "/data/.git/config", base .. "/work/deep/config"
  assert(sys.link(held, linked))
  local above: Sandbox.Grant = { path = base .. "/data", letters = "r" }
  local cap: Sandbox.Grant = { at_most = base .. "/data/.git", letters = "r" }
  local work: Sandbox.Grant = { path = base .. "/work", letters = "rwc" }
  refused({ grants = { above, work, cap } }, linked, held)
  -- So is a grant above both, which holds the cap itself, and a cap of the file alone.
  refused({ grants = { { path = base, letters = "rwc" }, cap } }, linked, held)
  refused({ grants = { { path = base, letters = "rwc" }, { at_most = held, letters = "r" } } }, linked, held)
  -- A grant that gives no more, and one whose other name a cap holds as well, is held.
  assert(unreached({ grants = { above, { path = base .. "/work", letters = "r" }, cap } }) == "")
  local both = unreached({ grants = { { path = base, letters = "rwc" }, cap, { at_most = linked, letters = "r" } } })
  assert(both == "", both)
end

local function test_a_cap_beneath_a_grant_from_elsewhere_meets_the_names_there(tmp: string)
  local base = assert(sys.realpath(tmp))
  for _, dir in ipairs({ "/shown/sub", "/source/sub", "/source/other" }) do
    assert(Fs.mkdirs(base .. dir))
  end
  assert(Fs.write(base .. "/source/sub/file", "kept"))
  assert(sys.link(base .. "/source/sub/file", base .. "/source/other/file"))
  refused({ grants = { { path = base .. "/shown", from = base .. "/source", letters = "rwc" },
    { at_most = base .. "/shown/sub", letters = "r" } } }, base .. "/source/other/file", base .. "/source/sub/file")
end

--- Seatbelt holds a cap by its real path, so macOS shows no directory at another's name.
local function test_a_grant_of_the_source_another_grant_shows_beneath_a_cap_is_refused(tmp: string)
  if Sandbox.on_macos() then Test.skip("a grant's \"from\" is Linux's") end
  local base = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(base .. "/shown/sub"))
  assert(Fs.mkdirs(base .. "/source/sub"))
  -- A cap beneath the place shown, at it, and above it.
  for _, case in ipairs({ { "/shown/sub", "/source/sub" }, { "/shown", "/source" }, { "", "/source" } }) do
    local cap: Sandbox.Grant = { at_most = base .. "/over" .. case[1]!, letters = "r" }
    assert(Fs.mkdirs(base .. "/over/shown/sub"))
    local shown: Sandbox.Grant = { path = base .. "/over/shown", from = base .. "/source", letters = "r" }
    local source = base .. case[2]!
    for _, path in ipairs({ base .. "/source", base .. "/source/sub" }) do
      local why = unreached({ grants = { shown, { path = path, letters = "rw" }, cap } })
      assert(why:find("reaches " .. source .. ", which grant", 1, true) ~= nil, path .. ": " .. why)
      local reads = unreached({ grants = { shown, { path = path, letters = "r" }, cap } })
      assert(reads == "", path .. ": " .. reads)
    end
    -- Capped by its own name too, it is held.
    local both = unreached({ grants = { shown, { path = base .. "/source", letters = "rw" }, cap,
      { at_most = source, letters = "r" } } })
    assert(both == "", both)
  end
end

local function test_hard_links_within_a_cap_are_held(tmp: string)
  local base = tree(tmp)
  assert(sys.link(base .. "/data/.git/config", base .. "/data/.git/again"))
  assert(Fs.mkdirs(base .. "/work/.git"))
  assert(Fs.write(base .. "/data/.git/object", "object"))
  assert(sys.link(base .. "/data/.git/object", base .. "/work/.git/object"))
  local policy: Sandbox.Policy = { grants = { { path = base, letters = "rwc" }, { at_most = base .. "/data/.git", letters = "r" },
    { at_most = base .. "/work/.git", letters = "r" } } }
  local why = unreached(policy)
  assert(why == "", why)
end

local function test_a_directory_that_cannot_be_read_may_hold_the_other_name(tmp: string)
  if sys.geteuid() == 0 then Test.skip("root reads every directory") end
  local base = tree(tmp)
  local shut = base .. "/work/shut"
  assert(Fs.mkdirs(shut))
  assert(sys.chmod(shut, 0))
  local above: Sandbox.Grant = { path = base .. "/data", letters = "r" }
  local cap: Sandbox.Grant = { at_most = base .. "/data/.git", letters = "r" }
  local work: Sandbox.Grant = { path = base .. "/work", letters = "rwc" }
  -- Nothing the cap holds has another name, so none can lie there.
  local plain = unreached({ grants = { above, work, cap } })
  assert(sys.link(base .. "/data/.git/config", base .. "/config"))
  local granted = unreached({ grants = { above, work, cap } })
  -- The cap holds the directory: a file of many names granted beside it may be one of its own.
  local shut_cap: Sandbox.Grant = { at_most = base .. "/work", letters = "r" }
  local capped = unreached({ grants = { { path = base, letters = "rwc" }, shut_cap } })
  -- One whose names may be read, but not what each is, may hold it as well.
  assert(sys.chmod(shut, 448))
  assert(Fs.write(shut .. "/other", "other"))
  assert(sys.chmod(shut, 256))
  local listed = unreached({ grants = { above, work, cap } })
  assert(sys.chmod(shut, 0))
  -- With a name in neither, it may.
  assert(sys.link(base .. "/config", base .. "/data/apart"))
  local apart = unreached({ grants = { { path = base .. "/data/.git", letters = "rwc" },
    { path = base .. "/config", letters = "rw" }, shut_cap } })
  assert(sys.unlink(base .. "/config"))
  assert(sys.unlink(base .. "/data/apart"))
  local lone = unreached({ grants = { { path = base, letters = "rwc" }, shut_cap } })
  assert(sys.chmod(shut, 448)) -- 0700
  assert(plain == "" and lone == "", plain .. lone)
  assert(granted:find(shut .. ", which cannot be read", 1, true) ~= nil, granted)
  assert(listed == granted, listed)
  assert(apart:find("a cap holds " .. shut .. ", which cannot be read", 1, true) ~= nil, apart)
  -- Both names of the file lie in the grant, so none is left to lie in the cap.
  assert(capped == "", capped)
end

--- A directory that lists its names and is not entered tells nothing of
--- the directories in it: it stands for them, since its owner may open it.
local function test_a_directory_beneath_one_that_is_not_entered_may_hold_the_other_name(tmp: string)
  if sys.geteuid() == 0 then Test.skip("root reads every directory") end
  local base = tree(tmp)
  local shut = base .. "/work/shut"
  assert(Fs.mkdirs(shut .. "/in"))
  assert(sys.link(base .. "/data/.git/config", shut .. "/in/config"))
  assert(sys.chmod(shut, 256)) -- 0400
  local why = unreached({ grants = { { path = base .. "/work", letters = "rwc" },
    { at_most = base .. "/data/.git", letters = "r" } } })
  assert(sys.chmod(shut, 448)) -- 0700
  assert(why:find("holds " .. shut .. ", which cannot be read", 1, true) ~= nil, why)
end
