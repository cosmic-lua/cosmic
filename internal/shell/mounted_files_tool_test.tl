--- Holds that the shell starts a program while it has files of a mounted volume open, which the program cannot have itself.

local Failure = require("cosmic.failure")
local Flow = require("internal.shell.flow")
local Poll = require("cosmic.poll")
local Session = require("internal.shell.session")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function prints(dir: string, line: string, wanted: string)
  local out: mut {string} = {}
  local printed <const> = Flow.output(function(more: string): (true) | (nil, Failure)
    out[#out + 1] = more
    return true
  end)
  local shell = Session.new({
    name = "sh", args = {}, interactive = false, options = {},
    apart = {
      cwd = dir, vars = { PATH = "/bin" },
      fds = { [0] = Flow.reader(Flow.text("")), [1] = Flow.writer(printed), [2] = Flow.writer(printed) },
    },
  })
  local status = shell:finish(function(): integer return shell:source(line) end)
  local got = table.concat(out) .. tostring(status)
  assert(got == wanted, ("%s\n  must print: %q\n  prints:     %q"):format(line, wanted, got))
end

local function test_a_program_runs_while_a_file_of_a_volume_is_open(tmp: string)
  Poll.run(function()
    local volume <close> = assert(Volume.open(tmp .. "/v.db"))
    assert(volume:mount(tmp .. "/v"))
    prints(tmp, "echo one > v/a; exec 3<> v/a; cosmic -e 'print(2)'; read x <&3; echo $x; echo three >&3; exec 3>&-; cat v/a", "2\none\none\nthree\n0")
    prints(tmp, "exec 4> v/b; echo a >&4; cosmic -e 'require(\"cosmic.sys\").write(4, \"b\\n\")!'; echo c >&4; exec 4>&-; cat v/b", "a\nb\nc\n0")
    prints(tmp, "printf '1\\n2\\n3\\n' > v/c; while read -r n <&3; do cosmic sh -c \"echo got $n\"; done 3< v/c", "got 1\ngot 2\ngot 3\n0")
    prints(tmp, "exec 3< v/c; cosmic -e 'print((require(\"cosmic.sys\").read(3, 1)))'; cat <&3", "1\n\n2\n3\n0")
  end)
end
