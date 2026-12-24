--- Holds that `ulimit` in a part of a shell holds the programs that it starts, which a cosmic of their own starts.

local Test = require("cosmic.test")
local Transcript = require("internal.shell.transcript")

Test.policy({ profiles = { "system", "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } })

local function test_limits_and_exec()
  Transcript.holds([==[
$ (ulimit -n 50; /bin/sh -c 'ulimit -n; exit 5'; echo $?; echo hi | /bin/cat; /bin/echo 'a  b' "c'd"); trap 'echo E' EXIT; exec /bin/sh -c 'exit 127'
50
5
hi
a  b c'd
[127]
]==], "")
end
