--- What the grader says of an arena, for its tests to read.
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Grader = require("eval.check.grade")

local record Graded
end

--- Grades the arena at `dir` for the task `name` with its lines --
--- written to stdout -- taken into a file there, and returns its
--- status and those lines. The hidden API tests are under `testdata`.
function Graded.run(name: string, dir: string, testdata: string, env?: {string:string},
                    deadline_ns?: integer, stop_ns?: integer): integer, string
  local lines = dir .. "/graded.out"
  local out = assert(sys.open(lines, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 420))
  local saved = assert(sys.dup(1))
  assert(sys.dup2(out, 1))
  assert(sys.close(out))
  local ok, status = pcall(Grader.grade, name, dir, testdata, env, deadline_ns, stop_ns)
  assert(sys.dup2(saved, 1))
  assert(sys.close(saved))
  if not ok then error(status, 0) end
  if not status is integer then
    error("Grader.grade answered " .. tostring(status) .. ", not an integer status", 0)
  end
  return status, (assert(Fs.read(lines)))
end

return Graded
