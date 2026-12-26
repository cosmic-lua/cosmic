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
