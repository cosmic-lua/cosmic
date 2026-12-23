--- What the tests that start this program again as a child share: a
--- chunk that sleeps, a child started with its streams open, and a file
--- for its output.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

local record child_tool_fixture
end

--- A chunk's statement that sleeps `ms` milliseconds.
--- @param ms how long
--- @return the statement
function child_tool_fixture.sleeping(ms: integer): string
  return 'local _, _ = require("cosmic.clock").sleep(require("cosmic.clock").ms(' .. tostring(ms) .. ')) '
end

--- This program running the Teal chunk `script`, its input and output streams.
function child_tool_fixture.streaming(script: string): Child.Handle
  local command = Test.cosmic({ "-e", script },
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream", stderr = "capture" })
  return (assert(Child.start(command.argv, command.options)))
end

--- A descriptor open for writing on the file `path`, made empty, for a child's output.
function child_tool_fixture.output(path: string): integer
  return assert(Fs.open_write(path)):release()
end

return child_tool_fixture
