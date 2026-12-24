--- Holds [`internal.shell.session`] at a prompt: what it prints, and that no fault of a line ends it.

local Flow = require("internal.shell.flow")
local Session = require("internal.shell.session")
local type Failure = require("cosmic.failure")

--- What a prompt prints for the lines of `text`, and the status it ends with.
local function typed(text: string): string, integer
  local out: mut {string} = {}
  local printed <const> = Flow.output(function(more: string): (true) | (nil, Failure)
    out[#out + 1] = more
    return true
  end)
  local status = Session.run({
    name = "sh", args = {}, interactive = true, options = {},
    apart = { cwd = "/", vars = { HOME = "/", PATH = "", PS1 = "% ", PS2 = "+ " },
      fds = { [0] = Flow.reader(Flow.text(text)), [1] = Flow.writer(printed), [2] = Flow.writer(printed) } },
  })
  return table.concat(out), status
end

local function test_a_prompt_goes_on_after_a_fault()
  local out, status = typed("echo a\nnope\n)\n${x?}\necho b $?\nexit 3\n")
  assert(status == 3)
  assert(out:find("% a\n", 1, true) ~= nil, out)
  assert(out:find("nope: command not found", 1, true) ~= nil, out)
  assert(out:find("% b 2\n", 1, true) ~= nil, out)
end

local function test_a_command_goes_on_over_lines()
  local out, status = typed("for i in 1 2\ndo echo $i\ndone\ncat <<E\nx\nE\n")
  assert(status == 0)
  assert(out:find("% + + 1\n2\n", 1, true) ~= nil, out)
  assert(out:find("% + + x\n", 1, true) ~= nil, out)
end
