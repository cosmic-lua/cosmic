--- The cases of cosmic.signal's guard that a signal must reach in a
--- process of its own: a file run by this program again, past its
--- launcher, as a nested cosmic, whose guard sends it the signal and,
--- closing, may deliver it. They declare `tool`, as a file run builds the
--- tree the file sits in. The cases that start nothing are in
--- cosmic/signal_test.tl.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

--- The program itself (`tool`), which runs every fixture, started past
--- its launcher so that no host program is read.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- A released guard hands its signal back rather than delivering it,
--- and a later close -- here the `<close>` scope's -- delivers nothing
--- either. The nested cosmic outlives the SIGTERM it sent itself.
local function test_guard_release_keeps_the_signal_from_close(tmp: string)
  local report = tmp .. "/report"
  local fixture = tmp .. "/released.tl"
  assert(Fs.write(fixture, [[
local Fs = require("cosmic.fs")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
return function(argv: {string}): integer
  local answers: mut {string} = {}
  do
    local guard = assert(Signal.guard())
    assert(sys.kill(sys.getpid(), sys.SIGTERM))
    answers[#answers + 1] = tostring(guard:cancelled())
    local got_release, _ = guard:release()
    answers[#answers + 1] = tostring(got_release)
    local again, _ = guard:release()
    answers[#answers + 1] = tostring(again)
    local got_close, _ = guard:close()
    answers[#answers + 1] = tostring(got_close)
  end
  assert(Fs.write((argv[1] or ""), table.concat(answers, "|")))
  return 0
end
]]))
  local started = Test.cosmic({ fixture, report },
    { stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, "code=" .. tostring(r.code) .. " signal=" .. tostring(r.signal) ..
      " " .. tostring(r.stderr))
  local term = tostring(sys.SIGTERM)
  local got, _ = Fs.read(report)
  assert(got == table.concat({ term, term, term, "true" }, "|"), tostring(got))
end

--- A guard keeps taking signals after its first: a SIGTERM after a
--- Ctrl-C the child handled is what a supervisor must pass on next,
--- and release returns the last one delivered rather than losing it. The nested
--- cosmic outlives both.
local function test_guard_release_answers_the_last_signal(tmp: string)
  local report = tmp .. "/report"
  local fixture = tmp .. "/latest.tl"
  assert(Fs.write(fixture, [[
local Fs = require("cosmic.fs")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
return function(argv: {string}): integer
  local answers: mut {string} = {}
  local guard = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  answers[#answers + 1] = tostring(guard:cancelled())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  answers[#answers + 1] = tostring(guard:cancelled())
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local got_release, _ = guard:release()
  answers[#answers + 1] = tostring(got_release)
  assert(Fs.write((argv[1] or ""), table.concat(answers, "|")))
  return 0
end
]]))
  local started = Test.cosmic({ fixture, report },
    { stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, "code=" .. tostring(r.code) .. " signal=" .. tostring(r.signal) ..
      " " .. tostring(r.stderr))
  local int, term = tostring(sys.SIGINT), tostring(sys.SIGTERM)
  local got, _ = Fs.read(report)
  assert(got == table.concat({ int, term, term }, "|"), tostring(got))
end

--- `take` returns each signal once, a repeat of the same one included,
--- while `cancelled` keeps returning the last: a supervisor passes a
--- second SIGTERM on after its child handled the first.
local function test_guard_take_answers_a_repeated_signal_again(tmp: string)
  local report = tmp .. "/report"
  local fixture = tmp .. "/take.tl"
  assert(Fs.write(fixture, [[
local Fs = require("cosmic.fs")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
return function(argv: {string}): integer
  local answers: mut {string} = {}
  local guard = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  answers[#answers + 1] = tostring(guard:take())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  answers[#answers + 1] = tostring(guard:cancelled())
  answers[#answers + 1] = tostring(guard:take())
  answers[#answers + 1] = tostring(guard:take())
  answers[#answers + 1] = tostring(guard:cancelled())
  local got_release, _ = guard:release()
  answers[#answers + 1] = tostring(got_release)
  assert(Fs.write((argv[1] or ""), table.concat(answers, "|")))
  return 0
end
]]))
  local started = Test.cosmic({ fixture, report },
    { stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, "code=" .. tostring(r.code) .. " signal=" .. tostring(r.signal) ..
      " " .. tostring(r.stderr))
  local term = tostring(sys.SIGTERM)
  local got, _ = Fs.read(report)
  assert(got == table.concat({ term, term, term, "0", term, term }, "|"), tostring(got))
end

--- Only the last guard to close delivers: an inner guard's close, the
--- outer open, leaves the signal it caught to the outer, whose close
--- delivers it. The nested cosmic dies of it there, not before.
local function test_only_the_last_guard_to_close_delivers(tmp: string)
  local report = tmp .. "/report"
  local fixture = tmp .. "/nested.tl"
  assert(Fs.write(fixture, [[
local Fs = require("cosmic.fs")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
return function(argv: {string}): integer
  local answers: mut {string} = {}
  local outer = assert(Signal.guard())
  do
    local inner = assert(Signal.guard())
    assert(sys.kill(sys.getpid(), sys.SIGTERM))
    answers[#answers + 1] = tostring(inner:cancelled())
    assert(inner:close())
  end
  answers[#answers + 1] = "alive"
  answers[#answers + 1] = tostring(outer:cancelled())
  assert(Fs.write((argv[1] or ""), table.concat(answers, "|")))
  assert(outer:close())
  return 0
end
]]))
  local started = Test.cosmic({ fixture, report },
    { stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  local term = tostring(sys.SIGTERM)
  local got, _ = Fs.read(report)
  assert(got == table.concat({ term, "alive", term }, "|"), tostring(got) .. " " .. tostring(r.stderr))
  assert(r.signal == sys.SIGTERM, "code=" .. tostring(r.code) .. " " .. tostring(r.stderr))
end

--- A guard closed while a later one is still open leaves its signal
--- to that one, which never saw it, since it opened after: closing it,
--- the last, delivers the signal all the same.
local function test_the_last_guard_delivers_one_closed_before_it(tmp: string)
  local report = tmp .. "/report"
  local fixture = tmp .. "/crossed.tl"
  assert(Fs.write(fixture, [[
local Fs = require("cosmic.fs")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
return function(argv: {string}): integer
  local first = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local second = assert(Signal.guard())
  assert(first:close())
  assert(Fs.write((argv[1] or ""), tostring(first:cancelled()) .. "|" .. tostring(second:cancelled())))
  assert(second:close())
  return 0
end
]]))
  local started = Test.cosmic({ fixture, report },
    { stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  local got, _ = Fs.read(report)
  assert(got == tostring(sys.SIGTERM) .. "|0", tostring(got) .. " " .. tostring(r.stderr))
  assert(r.signal == sys.SIGTERM, "code=" .. tostring(r.code) .. " " .. tostring(r.stderr))
end

--- A signal this process ignores -- `cosmic test &` from a script, whose
--- shell ignores SIGINT for it -- is not the guard's to catch, and its
--- disposition is not the caller's to change while a guard is open; a
--- signal the core keeps for itself (SIGPIPE) is not the caller's at all.
local function test_guard_leaves_an_ignored_signal_ignored(tmp: string)
  local report = tmp .. "/report"
  local fixture = tmp .. "/ignoring.tl"
  assert(Fs.write(fixture, [[
local Fs = require("cosmic.fs")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
return function(argv: {string}): integer
  local answers: mut {string} = {}
  answers[#answers + 1] = assert(sys.disposition(sys.SIGINT, "ignore"))
  answers[#answers + 1] = assert(sys.disposition(sys.SIGINT))
  local guard = assert(Signal.guard())
  local _, _, busy = sys.disposition(sys.SIGINT, "default")
  answers[#answers + 1] = tostring(if busy ~= nil then sys.errno_name(busy) else nil end)
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  answers[#answers + 1] = tostring(guard:cancelled())
  assert(guard:close())
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  local _, _, kept = sys.disposition(sys.SIGPIPE, "ignore")
  answers[#answers + 1] = tostring(if kept ~= nil then sys.errno_name(kept) else nil end)
  answers[#answers + 1] = assert(sys.disposition(sys.SIGINT, "default"))
  assert(Fs.write((argv[1] or ""), table.concat(answers, "|")))
  return 0
end
]]))
  local started = Test.cosmic({ fixture, report },
    { stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, "code=" .. tostring(r.code) .. " signal=" .. tostring(r.signal) ..
      " " .. tostring(r.stderr))
  local got, _ = Fs.read(report)
  assert(got == "default|ignore|EBUSY|0|EINVAL|ignore", tostring(got))
end
