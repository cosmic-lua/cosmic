--- Worked examples for [`cosmic.fake`]. `cosmic docs` shows each example under the symbol it demonstrates, and
--- `cosmic test` runs them like any other test. See doc/design.md's `examples` table.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")

local record Example
end

--- A fake `git` for a test of code that starts one: its first argument
--- chooses the reply, and "*" stands for any other.
function Example.reply()
  local tmp = assert(Fs.mkdtemp("cosmic-fake-example-"))
  local program = assert(Fake.build(tmp .. "/fake", Fake.REPLY))
  assert(Fs.mkdirs(tmp .. "/bin"))
  local git = tmp .. "/bin/git"
  assert(Fake.reply(program, git, {
    ["rev-parse"] = { stdout = "abc1234\n" },
    ["*"] = { stderr = "git: not faked\n", code = 1 },
  }))
  local function run(argv: {string}): Child.Result
    return assert(Child.run(argv, { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) }))
  end
  local head = run({ git, "rev-parse", "HEAD" })
  print(head.code, head.stdout) -- 0  abc1234
  assert(head.code == 0 and head.stdout == "abc1234\n")
  local other = run({ git, "push" })
  assert(other.code == 1 and other.stderr == "git: not faked\n")
  assert(Fs.remove_tree(tmp))
end

return Example
