--- Holds [`internal.shell.session`] at a prompt: what it prints, and that no fault of a line ends it.

local type Complete = require("internal.shell.complete")
local Flow = require("internal.shell.flow")
local Session = require("internal.shell.session")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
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

--- A signal that comes as the shell starts ends it before its first command, as one that comes later does.
local function test_a_signal_as_the_shell_starts()
  for _, signal in ipairs({ sys.SIGINT, sys.SIGTERM, sys.SIGHUP }) do
    -- The shell passes on to this guard the signal that ends it.
    local guard <close> = assert(Signal.guard())
    local status = Session.run({
      text = "sleep 600", name = "sh", args = {}, interactive = false, options = {},
      apart = { cwd = "/", vars = { HOME = "/", PATH = "" }, fds = {} },
      language = function(): Session.Language
        assert(sys.kill(sys.getpid(), signal))
        return {
          begin = function() end, prompt = function(): string return "" end, read = function(): Session.Entry
            return { more = false }
          end,
          words = function(): Complete.Answer return { kept = 0, words = {} } end,
        }
      end,
    })
    assert(status == 130, tostring(status))
    assert(guard:take() == signal)
    assert(guard:release())
  end
end
