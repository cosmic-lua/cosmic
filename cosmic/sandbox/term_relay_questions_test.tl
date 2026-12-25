--- A question of the caller's own in the pty relay (cosmic/sandbox/term_relay.tl), on a pty pair of the test's making
--- as the caller's terminal: what is typed at it is its answer, and what is no answer is the program's.

local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local TermRelay = require("cosmic.sandbox.term_relay")
local sys = require("cosmic.sys")

--- The system's shell, which the program is.
Test.policy{ env = { "TMPDIR" }, profiles = { "system" } }

--- How long a question is shown before what is typed answers it (term_relay.tl's `READ_MS`), and a little more.
local READ_NS <const> = Clock.ms(1100)

--- The question holds the program's output back until it is answered. A line that is no answer reaches the program,
--- and the question is shown again; the answer does not reach it, nor does a character taken back. One
--- typed at a question that was there before is not taken for the next.
local function test_a_question_takes_its_answer_from_the_terminal()
  local opened, why = sys.openpty()
  if opened == nil then
    Test.skip("no pty: " .. why)
    return
  end
  local caller = opened
  local open: string? = nil
  local offered: mut {string} = {}
  local questions: TermRelay.Questions = {
    open = function(): string? return open end,
    answer = function(line: string): boolean
      offered[#offered + 1] = line
      if line ~= "y" then return false end
      open = nil
      return true
    end,
  }
  local shown = ""
  local code = -1
  Poll.run(function()
    --- Reads the terminal until `text` is shown `times` times.
    local function see(text: string, times: integer)
      while true do
        local _, count = shown:gsub(text, "")
        if count >= times then return end
        assert(Poll.readable(caller.master, Clock.seconds(30)), shown)
        shown = shown .. assert(sys.read(caller.master, 4096))
      end
    end
    local runner = Poll.spawn(function()
      local result = assert(TermRelay.run({ "/bin/sh", "-c", "stty -echo; printf '\\033[8m\\033[?7lup'; read x; echo got $x; read z; echo then $z; read w; echo end $w" },
        { timeout_ns = Clock.seconds(60) }, { input = caller.slave, output = caller.slave, error = caller.slave,
          questions = questions }))
      code = result.code or -1
    end)
    see("up", 1)
    open = "first?ü"
    see("first%?ü", 1)
    assert(Clock.sleep(READ_NS))
    assert(sys.write(caller.master, "y"))
    see("first%?üy", 1)
    -- Another question in its place: the y was not typed at it, nor is a line of its first second.
    open = "allow\27 it?\xFF"
    see("allow%? it%?%?", 1)
    assert(sys.write(caller.master, "\r"))
    assert(Clock.sleep(READ_NS))
    assert(#offered == 0, "a line typed at another question was offered")
    assert(sys.write(caller.master, "word\r"))
    see("allow%? it%?%?", 2)
    assert(Clock.sleep(READ_NS))
    assert(shown:find("got", 1, true) == nil, "the program wrote over the question: " .. shown)
    assert(sys.write(caller.master, "no\21y\27[Dx\127\rlast\r"))
    see("end last", 1)
    assert(runner:join(Clock.seconds(20)))
  end)
  assert(code == 0 and table.concat(offered, ",") == "word,y", table.concat(offered, ","))
  assert(shown:find("got y", 1, true) ~= nil and shown:find("then word", 1, true) ~= nil, shown)
  -- What hides text, or keeps a long line from wrapping, is undone before the question.
  assert(shown:find("up.*\27%[0m\27%[%?7h\r\n\27%[Jfirst%?") ~= nil, shown)
  assert(sys.close(caller.slave))
  assert(sys.close(caller.master))
end
