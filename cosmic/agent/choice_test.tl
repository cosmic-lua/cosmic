--- The model `cosmic agent model` keeps: where, and what is taken for a name.
local Choice = require("cosmic.agent.choice")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy{}

local function test_a_choice_is_kept_and_forgotten(tmp: string)
  local path = assert(Choice.path(function(name: string): string?
    return if name == "XDG_CONFIG_HOME" then tmp else nil end
  end))
  assert(path == tmp .. "/cosmic/settings")
  assert(Choice.path(function(_: string): string? return nil end) == nil)
  assert(Choice.read(path) == false)
  assert(Choice.keep(path))
  assert(Choice.keep(path, "openai/gpt-6-luna:free"))
  assert(Choice.read(path) == "openai/gpt-6-luna:free")
  for _, bad in ipairs({ "", "--effort", "a b", "a\nb", "x\27[2J", ("x"):rep(201) }) do
    assert(Choice.keep(path, bad) == nil, bad)
  end
  assert(Choice.read(path) == "openai/gpt-6-luna:free")
  assert(Choice.keep(path))
  assert(Choice.read(path) == false)
  for _, bad in ipairs({ "", "--effort", "a b" }) do
    assert(Fs.write(path, "agent: model " .. bad .. "\n"))
    local none, why = Choice.read(path)
    assert(none == nil and tostring(why):find("settings", 1, true) ~= nil, bad)
  end
end

local function test_other_lines_and_comments_stay(tmp: string)
  local path = tmp .. "/settings"
  assert(Fs.write(path, "agent: effort high\nagent : model  haiku   # cheap\n# agent: model none\nagent: model sonnet\n*.md: wrap off"))
  -- The last line that names a model counts.
  assert(Choice.read(path) == "sonnet")
  assert(Choice.keep(path, "opus"))
  assert(Choice.read(path) == "opus")
  assert(assert(Fs.read(path)) == "agent: effort high\nagent: model opus   # cheap\n# agent: model none\n*.md: wrap off\n")
  assert(Choice.keep(path))
  assert(Choice.read(path) == false)
  assert(assert(Fs.read(path)) == "agent: effort high\n# agent: model none\n*.md: wrap off\n")
end

local function test_a_file_behind_a_link_stays_there(tmp: string)
  local real, path = tmp .. "/dotfiles", tmp .. "/settings"
  assert(Fs.write(real, "# mine\neditor: wrap off", 0x1a4))
  assert(Fs.symlink(real, path))
  assert(Choice.keep(path, "haiku"))
  assert(assert(Fs.read(real)) == "# mine\neditor: wrap off\nagent: model haiku\n")
  assert(assert(Fs.lstat(path)).kind == "link" and (assert(Fs.stat(real)).mode & 0x1ff) == 0x1a4)
  assert(Fs.remove(real))
  local none, why = Choice.keep(path, "opus")
  assert(none == nil and tostring(why):find("not there", 1, true) ~= nil and assert(Fs.lstat(path)).kind == "link")
end
