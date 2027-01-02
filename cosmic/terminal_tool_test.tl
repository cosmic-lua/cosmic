--- Holds what [`cosmic.terminal`] asks of a person, on a terminal and off one. It starts this program, so it needs `tool`.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local ASKS <const> = [[
local Fs, Terminal = require("cosmic.fs"), require("cosmic.terminal")
local first, why = Terminal.secret("key? ")
print("=" .. (first or why.kind) .. "=")
print("+" .. tostring((Fs.stdin:read(4))) .. "+")
]]

--- What the program writes on a terminal where `keys` are typed once it asked, and how it ended.
local function asked(keys: string): string, Child.Result
  local probe, _ = sys.openpty()
  if probe == nil then Test.skip("this worker has no pty devices to open") end
  assert(probe)
  assert(sys.close(probe.slave))
  assert(sys.close(probe.master))
  local program = Test.cosmic({ "-e", ASKS }, { timeout_ns = Child.FOREVER })
  local on = assert(Child.start_on_pty(program.argv, program.options, { streams = { 0, 1, 2 }, rows = 24, columns = 80 }))
  local shown, sent = "", false
  while true do
    assert(Poll.readable(on.master, Clock.seconds(20)), shown)
    -- Linux ends a terminal whose program is gone with EIO.
    local part, _ = sys.read(on.master, 4096)
    if part == nil or part == "" then break end
    shown = shown .. part
    if not sent and shown:find("key? ", 1, true) ~= nil then
      sent = true
      assert(sys.write(on.master, keys) == #keys)
    end
  end
  local result = assert(on.child:wait())
  assert(sys.close(on.master))
  -- The program asks the terminal to mark a paste, and no longer once it has its answer.
  local plain, modes = shown:gsub("\27%[%?2004[hl]", "")
  local on_at, off_at = shown:find("\27[?2004h", 1, true), shown:find("\27[?2004l", 1, true)
  assert(modes == 2 and on_at ~= nil and off_at ~= nil and on_at < off_at, ("%q"):format(shown))
  return plain, result
end

local function test_a_secret_is_not_shown_and_what_follows_it_is_left()
  local shown, _ = asked("\28\26\21wrong\21hux\127sh\rnext\n")
  assert(shown:find("^key%? \r\n=hush=\r\n") ~= nil and shown:find("+next+", 1, true) ~= nil, ("%q"):format(shown))
end

local function test_a_paste_of_two_lines_is_one_secret()
  for _, keys in ipairs({ "\27[200~\r hu\r\n  sh\r\27[201~\r", "h\27[200~us\27[201~h\r", "\27[200~hu\27[201~\27[200~\rsh\27[201~\r",
      "\27[200~hushh\27[201~\127\r", "\27[200~a\rb\27[201~\21\27[200~hush\27[201~\r", "\27[200~wrong\27[201~\23hu\195\169\127sh\r",
      "\27[200~" .. ("x"):rep(5000) .. "\27[201~\21hush\r" }) do
    local shown, _ = asked(keys .. "next\n")
    assert(shown:find("^key%? \r\n=hush=\r\n") ~= nil and shown:find("+next+", 1, true) ~= nil, ("%q"):format(shown))
  end
end

local function test_the_end_of_the_input_is_told()
  local shown, _ = asked("\4\4")
  assert(shown:find("=closed=", 1, true) ~= nil, ("%q"):format(shown))
end

local function test_ctrl_c_ends_the_program()
  local shown, result = asked("hush\3")
  assert(result.signal == sys.SIGINT and shown:find("hush", 1, true) == nil, ("%q"):format(shown))
end

local function test_off_a_terminal_a_line_of_stdin_is_taken()
  local program = Test.cosmic({ "-e", ASKS }, { timeout_ns = Clock.seconds(60), input = "hush\nnext\n", stdout = "capture", stderr = "capture" })
  local result = assert(Child.run(program.argv, program.options))
  assert(result.stdout == "=hush=\n+next+\n" and result.stderr == "", tostring(result.stdout) .. tostring(result.stderr))
end
