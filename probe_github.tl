local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local GithubFiles = require("cosmic.github.srv")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")

local function show(path: string)
  local began = Clock.monotonic_ns()
  local text, why = Fs.read(path)
  print(("== %s (%d ms)"):format(path:match("files/(.*)$") or path, (Clock.monotonic_ns() - began) // 1000000))
  print(if text ~= nil then text:sub(1, 900) else "FAILED " .. tostring(why) end)
end

local function write(path: string, text: string)
  local done, why = Fs.append(path, text)
  print(("== write %s %q: %s"):format(path:match("files/(.*)$") or path, text, if done ~= nil then "ok" else "FAILED " .. tostring(why) end))
end

Poll.run(function()
  local files = assert(GithubFiles.open({ path = "/tmp/probe.db", token = assert(Env.get("GH_TOKEN")) }))
  do
    local _served <close> = assert(Directory.serve("/tmp/files", files.at))
    local pulls = "/tmp/files/cosmic-lua/cosmic/pull"
    local draft = '{"head":"claude/probe-github-rerun","base":"claude/probe-github-base","title":"Probe: a rerun by cosmic.github.srv","body":"A trial. It closes itself.","draft":true}'
    write(pulls .. "/new", draft)
    local mine = ""
    for _, value in ipairs(assert(Json.decode_lines(assert(Fs.read(pulls .. "/index"))))) do
      local object = assert(Json.object_of(value))
      if object["head"] == "claude/probe-github-rerun" then mine = assert(Json.string_of(object["id"])) end
    end
    print("== mine " .. mine)
    local at = pulls .. "/" .. mine
    show(at .. "/checks/index")
    local events = assert(Fs.open_read(at .. "/event"))
    local _ = Poll.spawn(function()
      while true do
        local line = events:read(4096)
        if line == nil or line == false then return end
        print("== event " .. line)
      end
    end)
    write(at .. "/ctl", "rerun\n")
    for _ = 1, 8 do
      show(at .. "/checks/index")
      assert(Clock.sleep(Clock.seconds(20)))
    end
    write(at .. "/ctl", "state closed\n")
    show(at .. "/status")
    assert(Clock.sleep(Clock.seconds(1)))
    assert(events:close())
  end
  assert(files.close())
end)
