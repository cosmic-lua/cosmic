--- The old cosmic of internal/build/test_bench_tool_test.tl's `--against` tests, built by [`cosmic.fake`]: as
--- `test --bench --json ...` it prints one bench's object, a second an operation, so the new side is always faster.
--- Where TEST_AGAINST_FAKE_HOLD names a file, it writes its pid there and sleeps until it is ended instead, so a
--- test can end the compare while a child of it runs. Where TEST_AGAINST_FAKE_CWD names a file, it writes the
--- directory it runs in there first. Where TEST_AGAINST_FAKE_ONCE names a file, a second start exits 9.

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Steps = require("cosmic.fake.steps")

local cases: {string:function({string}): integer} = {
  test = function(_: {string}): integer
    local cwd = Env.get("TEST_AGAINST_FAKE_CWD")
    if cwd ~= nil and cwd ~= "" then
      local failed = Steps.write(cwd, Fs.absolute(".")!)
      if failed ~= nil then return failed end
    end
    local once = Env.get("TEST_AGAINST_FAKE_ONCE")
    if once ~= nil and once ~= "" then
      if Fs.read(once) ~= nil then return 9 end
      local failed = Steps.write(once, "started")
      if failed ~= nil then return failed end
    end
    local hold = Env.get("TEST_AGAINST_FAKE_HOLD")
    if hold ~= nil and hold ~= "" then
      return Steps.write_pid(hold) or Steps.sleep_forever()
    end
    return Steps.print('{"name":"tally_test.tl:bench_sum","best":1000000000,"median":1000000000,"n":1,' ..
        '"rounds":3,"unit":"ns/op","samples":[1000000000]}') or 0
  end,
}

local function main(argv: {string}): integer
  return Steps.dispatch("test against fake", cases, argv)
end

return main
