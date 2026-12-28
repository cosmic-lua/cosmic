--- Shared helpers for tests that start cosmic as a child process: a sleeping chunk, a child with open streams, and an
--- output file descriptor.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

local record child_tool_fixture
end

--- Returns a statement that sleeps for `ms` milliseconds.
function child_tool_fixture.sleeping(ms: integer): string
  return 'local _, _ = require("cosmic.clock").sleep(require("cosmic.clock").ms(' .. tostring(ms) .. ')) '
end

--- Starts cosmic running the Teal chunk `script` with open stdin and stdout streams and returns its handle.
function child_tool_fixture.streaming(script: string): Child.Handle
  local command = Test.cosmic({ "-e", script },
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream", stderr = "capture" })
  return (assert(Child.start(command.argv, command.options)))
end

--- Opens `path` for writing (truncating it) and returns its file descriptor for a child's output.
function child_tool_fixture.output(path: string): integer
  return assert(Fs.open_write(path)):release()
end

return child_tool_fixture
