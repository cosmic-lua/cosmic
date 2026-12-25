--- What a snippet may ask to have opened, and who decides on it ([`cmd.cosmic.agent_grant`]).

local AgentGrant = require("cmd.cosmic.agent_grant")
local Fs = require("cosmic.fs")

--- The judge decides on a path beneath the home with no hidden name, and on writing where git holds nothing; what lies
--- in or around the working directory is asked of nobody.
local function test_who_decides_on_a_path(tmp: string)
  local home = assert(Fs.absolute(tmp)) .. "/home"
  for _, dir in ipairs({ "work/sub", "data", "a.b/.c/d", "Library/x", "src/one/.git", "src/one/lib", "src/two", "bare.git/hooks", "bin/x", "tools", "go", "later", "apps" }) do
    assert(Fs.mkdirs(home .. "/" .. dir))
  end
  assert(Fs.write(home .. "/data/a.txt", "a"))
  assert(Fs.symlink(home .. "/a.b/.c", home .. "/work/link"))
  assert(Fs.write(home .. "/bare.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(home .. "/tools/prog", "x"))
  assert(Fs.symlink("../tools/prog", home .. "/bin/prog"))
  -- One whose target is not there, and one that leads by another link.
  assert(Fs.symlink("../later/prog", home .. "/bin/soon"))
  assert(Fs.symlink("/usr", home .. "/apps/current"))
  assert(Fs.symlink("../apps/current/env", home .. "/bin/env"))
  local work = home .. "/work"
  for _, case in ipairs({ { "data", "r", "yes" }, { "data", "cwr", "yes" }, { "data/a.txt", "r", "yes" }, { "a.b", "r", "yes" },
      { "a.b/.c/d", "r", "no" }, { "work/link", "r", "no" }, { "Library/x", "r", "no" }, { "", "r", "" }, { "src/one", "r", "yes" },
      { "src/one", "rwc", "no" }, { "src/one/lib", "rwc", "no" }, { "src", "rwc", "no" }, { "src/two", "rwc", "yes" }, { "src/two", "rw", "" }, { "data", "c", "" }, { "data", "x", "" }, { "data/a.txt", "rw", "yes" }, { "tools", "r", "yes" }, { "tools", "rwc", "no" }, { "go", "rwc", "no" }, { "later", "rwc", "no" }, { "apps", "rwc", "no" }, { "tools/prog", "w", "no" }, { "bare.git/hooks", "rwc", "no" }, { "bin", "r", "yes" }, { "bin", "rwc", "no" }, { "bin/x", "rwc", "no" },
      { "work", "r", "" }, { "work/sub", "rw", "" }, { "none", "r", "" }, { "data", "", "" }, { "data", "rq", "" } }) do
    local path, letters, want = case[1]!, case[2]!, case[3]!
    local wanted, _ = AgentGrant.wanted(home .. "/" .. path, letters, work, home, "/nowhere:" .. home .. "/go/bin:" .. home .. "/bin")
    local got = if wanted == nil then "" elseif wanted.left == nil then "yes" else "no" end
    assert(got == want, path .. ":" .. letters .. " is " .. got .. ", not " .. want)
  end
  local wanted = assert(AgentGrant.wanted(home .. "/data", "cwr", work, home))
  assert(wanted.letters == "rwc" and wanted.does == 'read, write, create and remove files in the directory "' .. home .. '/data" and all in it', wanted.does)
  local outside = assert(Fs.absolute(tmp)) .. "/outside"
  assert(Fs.mkdirs(outside))
  assert(assert(AgentGrant.wanted(outside, "r", work, home)).left ~= nil)
  assert(assert(AgentGrant.wanted(home .. "/data", "r", work, nil)).left ~= nil)
  -- Only some filesystems hold a name that is not UTF-8; APFS (macOS) refuses it. It is not opened, whether it is there or not.
  local made, why = Fs.mkdirs(home .. "/bad\xFF")
  assert(made or tostring(why):find("Illegal byte sequence", 1, true) ~= nil, tostring(why))
  assert(AgentGrant.wanted(home .. "/bad\xFF", "r", work, home) == nil)
end
