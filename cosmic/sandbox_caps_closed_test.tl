--- A cap holds a directory that this process cannot enter, being another
--- user's: a file of it may have another name in a directory granted
--- ([`Sandbox.caps_unreached`]), so a grant that writes a file there with a
--- name that is not found is refused. Only root can make another user's
--- directory, so CI runs this in .github/scripts/root-tests.sh alone.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local searchable = require("internal.build.searchable")
local sys = require("cosmic.sys")
local test_child = require("internal.build.test_child")
local testing = require("internal.cosmic.testing")
-- Required, so the fake's main is of the test's closure.
local _ = require("internal.build.caps_closed_fake")

Test.policy{
  profiles = { "cosmic", "system" },
  grants = { { path = "/usr/bin/setpriv", letters = "r" }, { path = "o/bin", letters = "rx" } },
  env = { "TMPDIR" },
  requires = { "root", "path:/usr/bin/setpriv" },
}

--- The user that asks, who is not the closed directory's owner.
local OTHER <const> = "4242"

--- What the fake says, run as OTHER with `words`.
local function asked(fake: string, words: {string}): string
  local argv: mut {string} = { "/usr/bin/setpriv", "--reuid", OTHER, "--regid", OTHER, "--clear-groups", "--", fake }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local result = assert(Child.run(argv, { timeout_ns = Clock.seconds(20), stdout = "capture", stderr = "stdout" }))
  local out = result.stdout or ""
  assert(result.code == 0, tostring(result.code) .. ": " .. out)
  return out
end

local function test_a_grant_that_may_hold_a_name_of_a_file_in_a_closed_capped_directory_is_refused(tmp: string)
  searchable.open(tmp)
  local base = assert(sys.realpath(tmp))
  local fake = assert(Fake.build(base .. "/fake", "internal.build.caps_closed_fake"))
  for _, dir in ipairs({ "held/shut", "linked", "paired", "apart" }) do
    assert(Fs.mkdirs(base .. "/" .. dir))
    searchable.open(base .. "/" .. dir)
  end
  -- One name in the closed directory and one in a directory granted.
  assert(Fs.write(base .. "/held/shut/file", "kept"))
  assert(sys.link(base .. "/held/shut/file", base .. "/linked/file"))
  -- Both names in one directory granted, or one in each of two.
  assert(Fs.write(base .. "/paired/one", "pair"))
  assert(sys.link(base .. "/paired/one", base .. "/paired/two"))
  assert(Fs.write(base .. "/paired/three", "split"))
  assert(sys.link(base .. "/paired/three", base .. "/apart/three"))
  assert(sys.chmod(base .. "/held/shut", 448)) -- 0700
  local shut = "a cap holds " .. base .. "/held/shut, which cannot be read"
  local directory = asked(fake, { base .. "/held", "--", base .. "/linked" })
  assert(directory:find("reaches " .. base .. "/linked/file, a file with 2 names, and " .. shut, 1, true) ~= nil, directory)
  local file = asked(fake, { base .. "/held", "--", base .. "/linked/file" })
  assert(file:find(shut, 1, true) ~= nil, file)
  local half = asked(fake, { base .. "/held", "--", base .. "/apart" })
  assert(half:find(shut, 1, true) ~= nil, half)
  -- Every name of each file is found, so none is left to lie in the closed directory.
  local whole = asked(fake, { base .. "/held", "--", base .. "/paired", base .. "/apart" })
  assert(whole == "held\n", whole)
  -- A directory granted that cannot be read either, but may be entered or opened by its owner.
  local blind = base .. "/linked/blind"
  assert(Fs.mkdirs(blind))
  assert(sys.link(base .. "/held/shut/file", blind .. "/file"))
  assert(sys.unlink(base .. "/linked/file"))
  local neither = "holds " .. blind .. ", and a cap holds " .. base .. "/held/shut: neither can be read"
  assert(sys.chmod(blind, 457)) -- 0711
  local entered = asked(fake, { base .. "/held", "--", base .. "/linked", blind .. "/file" })
  assert(entered:find(neither, 1, true) ~= nil, entered)
  assert(sys.chmod(blind, 448)) -- 0700
  local closed = asked(fake, { base .. "/held", "--", base .. "/linked" })
  assert(closed == "held\n", closed)
  local id = tonumber(OTHER, 10)!
  assert(sys.chown(blind, id, id))
  assert(sys.chmod(blind, 0))
  local owned = asked(fake, { base .. "/held", "--", base .. "/linked" })
  assert(owned:find(neither, 1, true) ~= nil, owned)
end

--- In a mount namespace of its own, mounts at `at` an overlay whose upper
--- directory is `up`, both beneath `base`: "" or why it could not.
--- CLONE_NEWNS 0x20000; MS_REC|MS_PRIVATE 0x44000.
local function overlaid(base: string, up: string, at: string): string
  local apart, why = testing.unshare(0x20000)
  if apart then apart, why = testing.mount(nil, "/", nil, 0x44000) end
  if apart then
    apart, why = testing.mount("overlay", base .. "/" .. at, "overlay", 0,
      "lowerdir=" .. base .. "/low,upperdir=" .. base .. "/" .. up .. ",workdir=" .. base .. "/work")
  end
  return if apart then "" else tostring(why) end
end

--- In a mount namespace of its own, mounts at `args[1]/shown` an overlay
--- whose upper directory is `args[1]/up`, then prints what the fake
--- `args[2]` says of a grant of it with a cap of `kept` in each, and with
--- one of `shown/kept` alone; or `skip=<why>`.
test_child.register("overlay", function(args: {string}): integer
  local base, fake = args[1]!, args[2]!
  local why = overlaid(base, "up", "shown")
  if why ~= "" then
    print("skip=" .. why)
    return 0
  end
  print(asked(fake, { base .. "/up/kept", base .. "/shown/kept", "--", base .. "/shown" }))
  print(asked(fake, { base .. "/shown/kept", "--", base .. "/shown" }))
  return 0
end)

--- The same with an overlay mounted within its own upper directory, at
--- `args[1]/up/at`: what the fake says of a grant of it with a cap of
--- `linked`, and with one of `alone`.
test_child.register("within", function(args: {string}): integer
  local base, fake = args[1]!, args[2]!
  local why = overlaid(base, "up", "up/at")
  if why ~= "" then
    print("skip=" .. why)
    return 0
  end
  print(asked(fake, { base .. "/linked", "--", base .. "/up/at" }))
  print(asked(fake, { base .. "/alone", "--", base .. "/up/at" }))
  return 0
end)

--- A grant of an overlay mounted within its own upper directory writes what
--- the mount hides there, which is read by no name: it is refused where a
--- capped file has a name that is not found.
local function test_a_grant_that_writes_what_a_mount_hides_of_its_source_is_refused(tmp: string)
  searchable.open(tmp)
  local base = assert(sys.realpath(tmp))
  local fake = assert(Fake.build(base .. "/fake", "internal.build.caps_closed_fake"))
  for _, dir in ipairs({ "up/at", "low", "work", "linked", "alone" }) do
    assert(Fs.mkdirs(base .. "/" .. dir))
    searchable.open(base .. "/" .. dir)
  end
  assert(Fs.write(base .. "/linked/file", "kept"))
  assert(sys.link(base .. "/linked/file", base .. "/up/at/other"))
  assert(Fs.write(base .. "/alone/file", "kept"))
  local started = Test.cosmic(test_child.words(base, "cosmic.sandbox_caps_closed_test", "within", { base, fake }),
    { timeout_ns = Clock.seconds(40), stdout = "capture", stderr = "stdout" })
  local result = assert(Child.run(started.argv, started.options))
  local out = result.stdout or ""
  assert(result.code == 0, tostring(result.code) .. ": " .. out)
  local skip = out:match("skip=([^\n]*)")
  if skip ~= nil then Test.skip(skip, "root") end
  assert(out:find("writes " .. base .. "/up, whose part beneath the mount at " .. base .. "/up/at cannot be read", 1,
    true) ~= nil, out)
  assert(out:find("\nheld\n", 1, true) ~= nil, out)
end

--- A grant of an overlay writes its upper directory, where a cap holds a
--- closed directory and a file with a name elsewhere: both are held there.
local function test_what_a_cap_holds_in_the_place_a_grant_shows_is_no_other_name(tmp: string)
  searchable.open(tmp)
  local base = assert(sys.realpath(tmp))
  local fake = assert(Fake.build(base .. "/fake", "internal.build.caps_closed_fake"))
  for _, dir in ipairs({ "up/kept/shut", "low", "work", "shown", "apart" }) do
    assert(Fs.mkdirs(base .. "/" .. dir))
    searchable.open(base .. "/" .. dir)
  end
  assert(Fs.write(base .. "/up/kept/file", "kept"))
  assert(sys.link(base .. "/up/kept/file", base .. "/apart/file"))
  assert(sys.chmod(base .. "/up/kept/shut", 457)) -- 0711
  local started = Test.cosmic(test_child.words(base, "cosmic.sandbox_caps_closed_test", "overlay", { base, fake }),
    { timeout_ns = Clock.seconds(40), stdout = "capture", stderr = "stdout" })
  local result = assert(Child.run(started.argv, started.options))
  local out = result.stdout or ""
  assert(result.code == 0, tostring(result.code) .. ": " .. out)
  local skip = out:match("skip=([^\n]*)")
  if skip ~= nil then Test.skip(skip, "root") end
  assert(out:gsub("%s+", " ") == "held held ", out)
end
