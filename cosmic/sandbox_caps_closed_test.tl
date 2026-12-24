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
--- directory is `up`, over `low` or the one given, all beneath `base`: "" or why
--- it could not. CLONE_NEWNS 0x20000; MS_REC|MS_PRIVATE 0x44000.
local function overlaid(base: string, up: string, at: string, low?: string): string
  local apart, why = testing.unshare(0x20000)
  if apart then apart, why = testing.mount(nil, "/", nil, 0x44000) end
  if apart then
    -- Each has a work directory of its own.
    local work = if low == nil then "work" else "work2" end
    apart, why = testing.mount("overlay", if at == "" then base else base .. "/" .. at end, "overlay", 0,
      "lowerdir=" .. base .. "/" .. (low or "low") .. ",upperdir=" .. base .. "/" .. up .. ",workdir=" .. base .. "/" .. work)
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

--- The files the cases of `hidden` are about, beneath `base`.
local function lay_out(base: string)
  for _, dir in ipairs({ "up/at/deep", "up/clear", "low/at", "work", "shown", "linked", "alone", "apart",
      "up/kept", "up/tied", "up/pair", "up/plain", "up/far", "free", "up2/at", "work2" }) do
    assert(Fs.mkdirs(base .. "/" .. dir))
    searchable.open(base .. "/" .. dir)
  end
  assert(Fs.write(base .. "/linked/file", "kept"))
  assert(sys.link(base .. "/linked/file", base .. "/up/at/deep/other"))
  assert(Fs.write(base .. "/alone/file", "kept"))
  assert(sys.link(base .. "/alone/file", base .. "/apart/file"))
  assert(Fs.write(base .. "/up/kept/file", "kept"))
  assert(Fs.write(base .. "/up/plain/file", "plain"))
  assert(Fs.write(base .. "/up/far/file", "kept"))
  assert(Fs.write(base .. "/up/tied/file", "kept"))
  assert(sys.link(base .. "/up/tied/file", base .. "/up/pair/file"))
end

--- Lays its files out ([`lay_out`]) on a file system of its own at
--- `args[1]/own`, which no other mount shows, though one at `args[1]/again`
--- shows the empty directory beneath it, and mounts an overlay of `own/up` there. What hides a part of that upper directory goes
--- by the name in `args[3]`: the overlay itself, mounted within it
--- (`within`), on it (`on`) or above it (`above`, where `up/at` is the upper
--- directory; `deep`, where it is `up/at/deep`, which the overlay has no
--- directory of the name of), or on the whole file system (`whole`, and `named` where the
--- overlay has a directory of the upper one's name; `stack`, where one at
--- `own/shown` is beneath it, and `plain stack` where a plain directory
--- holds both; `spelled`, where the upper one is named with a `..`; `part`,
--- where a bind of `far` in an overlay at `args[1]/part` is there; `first`,
--- where an overlay's lower directory is in one that a bind hides it by, and
--- `args[1]/also` shows it), which `args[1]/beside`
--- shows as well; a file system beneath it (`beneath`), or two (`two`); an
--- overlay on it, which one at `own/shown` is over (`over`), or one at the
--- same place (`same point`); or a bind of a
--- directory on itself, which hides nothing (`same`). Prints what
--- the fake says of a grant of the path `args[5]` with a cap of each of
--- `args[4]`, or `skip=<why>`. CLONE_NEWNS 0x20000; MS_REC|MS_PRIVATE
--- 0x44000; MS_BIND 0x1000.
test_child.register("hidden", function(args: {string}): integer
  local base, fake, case = args[1]! .. "/own", args[2]!, args[3]!
  local apart, trouble_apart = testing.unshare(0x20000)
  if apart then apart, trouble_apart = testing.mount(nil, "/", nil, 0x44000) end
  if apart then
    apart, trouble_apart = testing.mount(args[1]!, args[1]! .. "/again", nil, 0x1000)
  end
  if apart then apart, trouble_apart = testing.mount("tmpfs", base, "tmpfs", 0) end
  if not apart then
    print("skip=" .. tostring(trouble_apart))
    return 0
  end
  searchable.open(base)
  if case == "plain stack" then
    base = base .. "/in"
    assert(Fs.mkdirs(base))
    searchable.open(base)
  end
  lay_out(base)
  -- Only where it is asked of: a name not found is told in each other case too.
  if case == "named" then assert(Fs.mkdirs(base .. "/low/up/far")) end
  if args[4]!:find("far", 1, true) ~= nil then
    assert(sys.link(base .. "/up/far/file", base .. "/free/file"))
  end
  local stack = case == "stack" or case == "plain stack"
  local whole = case == "whole" or case == "named" or case == "part" or case == "spelled" or stack
  if whole then assert(testing.mount(base, args[1]! .. "/beside", nil, 0x1000)) end
  local at = "shown"
  if case == "within" then at = "up/at" end
  if case == "on" or case == "above" or case == "over" or case == "same point" or case == "deep" then
    at = "up"
  end
  if whole and not stack then at = "" end
  local up = "up"
  if case == "above" then up = "up/at" end
  if case == "deep" then up = "up/at/deep" end
  if case == "spelled" then up = "low/..//up" end
  if case == "part" then at = "../part" end
  local why = overlaid(base, up, at)
  if why == "" and case == "part" then
    assert(testing.mount(args[1]! .. "/part/far", base, nil, 0x1000))
  end
  if why == "" and case == "same point" then why = overlaid(base, "up2", "up", "up") end
  if why == "" and stack then why = overlaid(base, "up2", "", "shown") end
  if why == "" and case == "first" then
    why = overlaid(base, "up2", "../part", "shown/far")
    if why == "" then
      assert(testing.mount(base .. "/shown", args[1]! .. "/beside", nil, 0x1000))
      assert(testing.mount(args[1]! .. "/part", args[1]! .. "/also", nil, 0x1000))
      assert(testing.mount(base .. "/shown/plain", args[1]! .. "/part", nil, 0x1000))
    end
  end
  if why == "" and case == "over" then why = overlaid(base, "up2", "shown", "up") end
  local over: mut {string} = {}
  if why == "" and (case == "beneath" or case == "same" or case == "two") then
    over[#over + 1] = base .. "/up/at"
    if case == "two" then over[#over + 1] = base .. "/up/clear" end
  end
  for _, point in ipairs(over) do
    local bind = case == "same"
    local mounted, trouble = testing.mount(if bind then point else "tmpfs" end, point,
      if bind then nil else "tmpfs" end, if bind then 0x1000 else 0 end)
    if not mounted then why = tostring(trouble) end
  end
  if why ~= "" then
    print("skip=" .. why)
    return 0
  end
  local function named(path: string): string
    return if path:sub(1, 7) == "beside/" or path:sub(1, 5) == "also/" then args[1]! .. "/" .. path else base .. "/" .. path end
  end
  local words: mut {string} = {}
  for cap in args[4]!:gmatch("%S+") do
    local path = named(cap)
    words[#words + 1] = path
  end
  words[#words + 1] = "--"
  local granted = named(args[5]!)
  words[#words + 1] = granted
  print(asked(fake, words))
  return 0
end)

--- A grant of an overlay writes the directory it was mounted from, and what
--- a mount hides of that is read by no name: the grant is refused where a
--- capped file has a name that is not found.
local function test_a_grant_that_writes_what_a_mount_hides_of_its_source_is_refused(tmp: string)
  searchable.open(tmp)
  local base = assert(sys.realpath(tmp))
  local fake = assert(Fake.build(base .. "/fake", "internal.build.caps_closed_fake"))
  assert(Fs.mkdirs(base .. "/own"))
  assert(Fs.mkdirs(base .. "/again"))
  assert(Fs.mkdirs(base .. "/beside"))
  assert(Fs.mkdirs(base .. "/part"))
  assert(Fs.mkdirs(base .. "/also"))
  -- A case, its caps, its grant, and what is said: "" that the cap is held.
  local own = base .. "/own"
  local hides = ", which the mount at " .. own .. "/up"
  local cases: {{string}} = {
    { "within", "linked", "up/at", hides .. "/at hides" },
    { "within", "linked", "up/at/at", hides .. "/at hides" },
    { "within", "linked", "up/at/at/deep", hides .. "/at hides" },
    { "within", "linked", "up/at/clear", "" },
    { "on", "linked", "up", hides .. " hides" },
    -- What the overlay shows is read there: a name of a file not all of whose names are found is refused.
    { "on", "up/kept", "up/plain", "" },
    { "on", "up/kept", "up", ", a file with 2 names, and a cap holds files of " .. own .. "/up/kept" },
    { "on", "up/tied", "up", "another name of " .. own .. "/up/tied/file" },
    { "on", "up/far", "free", "free/file, a file with 2 names" },
    { "above", "linked", "up", hides .. " hides" },
    { "above", "linked", "up/deep", hides .. " hides" },
    { "deep", "up", "linked", "linked/file, a file with 2 names" },
    { "deep", "up", "free", "" },
    { "beneath", "linked", "shown", hides .. "/at hides" },
    { "beneath", "linked", "shown/at/deep", hides .. "/at hides" },
    { "beneath", "linked", "shown/clear", "" },
    { "same", "linked", "shown", "another name of " .. own .. "/linked/file" },
    { "same", "linked", "shown/at/deep", "another name of " .. own .. "/linked/file" },
    { "same", "alone", "shown", "" },
    { "over", "shown/far", "free", "free/file, a file with 2 names" },
    { "over", "shown/far", "up2/at", "" },
    { "same point", "up/far", "free", "free/file, a file with 2 names" },
    { "stack", "far", "beside/free", "another name of " .. base .. "/beside/up/far/file" },
    { "stack", "far", "beside/alone", "" },
    { "plain stack", "far", "beside/free", "another name of " .. base .. "/beside/up/far/file" },
    { "plain stack", "far", "beside/alone", "" },
    { "part", "file", "beside/up/far", "beside/up/far/file, which a mount makes another name of cap" },
    { "part", "file", "beside/alone", "" },
    { "first", "also/file", "beside/far", "beside/far/file, which a mount makes another name of cap" },
    { "first", "also/file", "beside/plain", "" },
    { "spelled", "far", "beside/free", "another name of " .. base .. "/beside/up/far/file" },
    { "whole", "far", "beside/free", "another name of " .. base .. "/beside/up/far/file" },
    { "named", "far", "beside/free", "another name of " .. base .. "/beside/up/far/file" },
    { "whole", "far", "beside/alone", "" },
    { "whole", "beside/up/kept", "kept", " which a mount makes another name of cap" },
    { "whole", "beside/linked", "at", ", which the mount at " .. own .. " hides" },
    { "named", "beside/linked", "at", ", which the mount at " .. own .. " hides" },
    { "whole", "beside/up/plain", "at", "" },
    { "two", "linked shown/clear", "shown", hides .. "/at hides" },
    { "two", "linked shown/at", "shown", hides .. "/clear hides" },
    { "two", "linked shown/at shown/clear", "shown", "" },
  }
  for _, each in ipairs(cases) do
    local case, cap, grant, says = each[1]!, each[2]!, each[3]!, each[4]!
    local started = Test.cosmic(test_child.words(base, "cosmic.sandbox_caps_closed_test", "hidden",
      { base, fake, case, cap, grant }), { timeout_ns = Clock.seconds(40), stdout = "capture", stderr = "stdout" })
    local result = assert(Child.run(started.argv, started.options))
    local out = result.stdout or ""
    local told = case .. ", grant " .. grant .. ": " .. out
    assert(result.code == 0, told)
    local skip = out:match("skip=([^\n]*)")
    if skip ~= nil then Test.skip(skip, "root") end
    assert(if says == "" then out:gsub("%s+", "") == "held" else out:find(says, 1, true) ~= nil end, told)
  end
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
