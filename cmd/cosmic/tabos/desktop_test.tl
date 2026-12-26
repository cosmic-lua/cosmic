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
  same(told("read"), "d.read({window, from?: integer}): {text, title, next?: integer}")
  same(told("machines"), "d.machines(): {exit, joined: boolean, machines: {{exit, line, name, online: boolean, open, about?, address?, os?, user?}}}")
  same(told("log"), "d.log(): {lines: {{at, text}}}")
  same(told("tell"), "d.tell({say, window}): {window}")
  -- One of any names, and one with nothing to give as data.
  assert(told("style"):find("variables: {string: string}", 1, true) ~= nil, told("style"))
  same(told("picture"), "d.picture({window?})")
end

local function test_a_window_is_told_whole_once()
  assert(told("look"):find("yours: boolean", 1, true) ~= nil, told("look"))
  same(told("open"):match("%): (.*)$"), "{as d.look().windows[1]}")
end

--- The lines of a talk are its transcript, also of a call that has no result yet, and what is no line of one is left out.
local function test_a_talk_is_told_as_its_transcript()
  local text = DesktopServer.talked({ '{"type":"message","message":{"role":"user","content":"hi"}}', "{", '{"type":"delta","text":"no"}',
    '{"type":"message","message":{"role":"assistant","content":[{"type":"tool_use","id":"a","name":"read","input":{"path":"x"}}]}}' })
  assert(text:sub(1, 5) == "> hi\n" and text:find("<summary>read x</summary>", 1, true) ~= nil and text:find("no\n", 1, true) == nil, text)
end
