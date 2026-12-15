--- [`internal/build/verify_codesign.tl`] on any host: the skip everywhere but
--- macOS, and on macOS, over a fake for codesign, both of its calls
--- and a failing one's status.
local Fs = require("cosmic.fs")
local VerifyCodesign = require("internal.build.verify_codesign")
local Fake = require("cosmic.fake")
local Json = require("cosmic.json")
local _ = require("internal.build.tool_fake")
local sys = require("cosmic.sys")

--- A fake program built under `dir`, outside the PATH it searches.
local function fake_under(dir: string): string
  return (assert(Fake.build(dir .. "/fake", "internal.build.tool_fake")))
end

--- A codesign in `dir`, the PATH each test searches, that appends its
--- arguments to the log whose path this returns, and exits `status`.
local function fake_codesign(probe: string, dir: string, status: integer): string
  local log = dir .. "/calls"
  assert(Fake.place(probe, dir .. "/codesign",
    assert(Json.encode_any({ append_args = log, code = status }))))
  return log
end

--- A codesign that cannot start, which no fake need be built for:
--- running it would exit 127.
local function unstartable_codesign(dir: string, mode: integer)
  assert(Fs.write(dir .. "/codesign", "#!/nonexistent/interpreter\n", mode))
end

local function test_every_other_host_skips(dir: string)
  unstartable_codesign(dir, 0x1ed)
  assert(VerifyCodesign.verify("Linux", "core", dir) == 0)
end

local function test_macos_verifies_then_displays(dir: string)
  local log = fake_codesign(fake_under(dir), dir, 0)
  assert(VerifyCodesign.verify("Darwin", "core", dir) == 0)
  assert(assert(Fs.read(log)) == "--verify --strict --verbose=2 core\n--display --verbose=4 core\n")
end

local function test_a_failed_verification_is_its_status(dir: string)
  local log = fake_codesign(fake_under(dir), dir, 3)
  assert(VerifyCodesign.verify("Darwin", "core", dir) == 3)
  assert(assert(Fs.read(log)) == "--verify --strict --verbose=2 core\n")
end

local function test_a_codesign_ended_by_a_signal_is_128_past_it(dir: string)
  assert(Fake.place(fake_under(dir), dir .. "/codesign", '{"signal":"TERM"}'))
  assert(VerifyCodesign.verify("Darwin", "core", dir) == 143)
end

--- codesign is found on the PATH given: none there, or one without
--- execute permission, is 127.
local function test_a_codesign_not_on_path_is_127(dir: string)
  assert(VerifyCodesign.verify("Darwin", "core", dir) == 127)
  unstartable_codesign(dir, 0x1ed)
  assert(sys.chmod(dir .. "/codesign", 0x1a4))
  assert(VerifyCodesign.verify("Darwin", "core", dir) == 127)
end

--- One found on the PATH that cannot be started is 127 too.
local function test_a_codesign_that_cannot_start_is_127(dir: string)
  unstartable_codesign(dir, 0x1ed)
  assert(VerifyCodesign.verify("Darwin", "core", dir) == 127)
end

--- The first codesign on the PATH is the one run.
local function test_the_first_codesign_on_path_runs(dir: string)
  assert(Fs.mkdirs(dir .. "/a"))
  assert(Fs.mkdirs(dir .. "/b"))
  local probe = fake_under(dir)
  local log = fake_codesign(probe, dir .. "/a", 0)
  fake_codesign(probe, dir .. "/b", 5)
  assert(VerifyCodesign.verify("Darwin", "core", dir .. "/a:" .. dir .. "/b") == 0)
  do
    assert(assert(Fs.status(log)).exists)
  end
end

local function test_main_answers_help_and_refuses_an_option()
  -- Help is printed wherever it is asked, and nothing is verified: a
  -- second word is no usage error and "-x" is not the binary's path.
  assert(VerifyCodesign.main({ "a", "--help" }) == 0)
  assert(VerifyCodesign.main({ "-h" }) == 0)
  assert(VerifyCodesign.main({ "-x" }) == 2)
  assert(VerifyCodesign.main({}) == 2)
end
