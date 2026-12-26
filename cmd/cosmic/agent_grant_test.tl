--- What a snippet may ask to have opened, and who decides on it ([`cmd.cosmic.agent_grant`]).

local AgentGrant = require("cmd.cosmic.agent_grant")
local Fs = require("cosmic.fs")

--- The judge decides on reading a path beneath the home with no hidden name; writing is the person's to answer; what lies
--- in or around the working directory is asked of nobody.
local function test_who_decides_on_a_path(tmp: string)
  local home = assert(Fs.absolute(tmp)) .. "/home"
  for _, dir in ipairs({ "work/sub", "data", "a.b/.c/d", "Library/x", "src/one/.git" }) do
    assert(Fs.mkdirs(home .. "/" .. dir))
  end
  -- A name that is no text: a file system that takes text alone (macOS) refuses it, and then nothing is there to open.
  local made, why = Fs.mkdirs(home .. "/bad\xFF")
  assert(made or tostring(why):find("Illegal byte sequence", 1, true) ~= nil, tostring(why))
  assert(Fs.write(home .. "/data/a.txt", "a"))
  assert(Fs.symlink(home .. "/a.b/.c", home .. "/work/link"))
  local work = home .. "/work"
  for _, case in ipairs({ { "data", "r", "yes" }, { "data", "xr", "yes" }, { "data", "cwr", "no" }, { "data/a.txt", "r", "yes" },
      { "data/a.txt", "rw", "no" }, { "data/a.txt", "w", "no" }, { "a.b", "r", "yes" }, { "a.b/.c/d", "r", "no" },
      { "work/link", "r", "no" }, { "Library/x", "r", "no" }, { "", "r", "" }, { "src/one", "r", "yes" }, { "data", "rw", "" },
      { "data", "c", "" }, { "data", "x", "" }, { "work", "r", "" }, { "work/sub", "rw", "" }, { "none", "r", "" },
      { "data", "", "" }, { "data", "rq", "" } }) do
    local path, letters, want = case[1]!, case[2]!, case[3]!
    local wanted, _ = AgentGrant.wanted(home .. "/" .. path, letters, work, home)
    local got = if wanted == nil then "" elseif wanted.left == nil then "yes" else "no" end
    assert(got == want, path .. ":" .. letters .. " is " .. got .. ", not " .. want)
  end
  local wanted = assert(AgentGrant.wanted(home .. "/data", "cwr", work, home))
  assert(wanted.letters == "rwc" and wanted.does == 'read, write, create and remove files in the directory "' .. home .. '/data" and all in it', wanted.does)
  local outside = assert(Fs.absolute(tmp)) .. "/outside"
  assert(Fs.mkdirs(outside))
  assert(assert(AgentGrant.wanted(outside, "r", work, home)).left ~= nil)
  assert(assert(AgentGrant.wanted(home .. "/data", "r", work, nil)).left ~= nil)
  assert(AgentGrant.wanted(home .. "/bad\xFF", "r", work, home) == nil)
end
