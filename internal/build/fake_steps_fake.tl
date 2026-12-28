--- Fake main for cosmic/fake/steps_test.tl, built with [`cosmic.fake`]. Dispatches each step from
--- cosmic/fake/steps.tl and one from internal/build/steps_fixture.tl so the test can check each step's output and
--- exit status.

local Steps = require("cosmic.fake.steps")
local steps_fixture = require("internal.build.steps_fixture")

local int = Steps.int

--- Case handlers, each receiving the arguments after its name.
local cases: {string:function({string}): integer} = {
  -- Sends signal `words[1]` to pid `words[2]`, or to itself.
  signal = function(words: {string}): integer
    local pid = words[2]
    return Steps.signal(words[1]!, if pid ~= nil then int(pid) else nil end) or 0
  end,
  -- Runs the program with the following arguments, like a shell.
  run = function(argv: {string}): integer return Steps.run(argv) or 0 end,
  ["env-of"] = function(words: {string}): integer return Steps.env_of(words[1]!) or 0 end,
  ["write-fd"] = function(words: {string}): integer
    return Steps.write_fd(int(words[1]!), words[2]!) or 0
  end,
  ["status-field"] = function(words: {string}): integer
    return steps_fixture.status_field(words[1]!) or 0
  end,
  connect = function(words: {string}): integer return Steps.connect(words[1]!) or 0 end,
  ["find-writable"] = function(words: {string}): integer
    return Steps.find_writable(words[1]!) or 0
  end,
  -- Fails quietly with `a || b`'s first step, then prints `taken up`.
  attempt = function(words: {string}): integer
    if Steps.attempt(function(): integer? return Steps.cat(words[1]!) end) then return 0 end
    return Steps.print("taken up") or 0
  end,
  ["start-count"] = function(words: {string}): integer
    return Steps.finish(Steps.start_count(int(words[1]!), { table.unpack(words, 2) }) or 0)
  end,
  ["run-isolated"] = function(words: {string}): integer return Steps.run_isolated(words) or 0 end,
  chmod = function(words: {string}): integer return Steps.chmod(words[1]!, words[2]!) or 0 end,
  ["sleep-forever"] = function(_: {string}): integer return Steps.sleep_forever() end,
}

local function main(argv: {string}): integer
  return Steps.dispatch("fake steps fake", cases, argv)
end

return main
