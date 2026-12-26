--- What the model is told of the desktop's calls.

local DesktopServer = require("cmd.cosmic.tabos.desktop")

--- Raises where `got` is not `want`.
local function same(got: string?, want: string)
  assert(got == want, tostring(got))
end

--- The line that tells of the tool `name`, up to its description.
local function told(name: string): string
  local line = ("\n" .. DesktopServer.calls()):match("\n(d%." .. name .. "%b().-) %u") or ""
  return line
end

local function test_a_call_is_told_by_its_types()
  same(told("read"), "d.read({window: integer, from?: integer}): {text, title, next?: integer}")
  same(told("machines"), "d.machines(): {exit, joined: boolean, machines: {{exit, line, name, online: boolean, open, about?, address?, os?, user?}}}")
  same(told("log"), "d.log(): {lines: {{at, text}}}")
  same(told("tell"), "d.tell({say, window: integer}): {window: integer}")
  -- One of any names, and one with nothing to give as data.
  assert(told("style"):find("variables: {string: string}", 1, true) ~= nil, told("style"))
  same(told("picture"), "d.picture({window?: integer})")
end

local function test_a_window_is_told_whole_once()
  assert(told("look"):find("yours: boolean", 1, true) ~= nil, told("look"))
  same(told("open"):match("%): (.*)$"), "{as d.look().windows[1]}")
end
