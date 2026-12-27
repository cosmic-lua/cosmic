--- The parts of [`Steps`] that start nothing: what a round of eval/tree may spend, which inputs are refused, and what
--- the log and the artifact keep.
local Steps = require("eval.steps")

--- The environment of a job of agent-eval.yml's `tree`, with `more` over it.
local function job(more: {string: string}): {string: string}
  local env: mut {string: string} = { EVAL_USD = "6", EVAL_REPS = "3", EVAL_JOBS = "8", EVAL_PAIRS = "4", EVAL_PART = "1/1",
    EVAL_RUNNER = "agent", EVAL_EFFORT = "", GITHUB_RUN_ATTEMPT = "1" }
  for name, value in pairs(more) do
    env[name] = value
  end
  return env
end

local function test_the_jobs_shares_are_the_rounds_dollars()
  assert(Steps.share(job({})) == "1.0000", Steps.share(job({})))
  -- The workflow's jobs: three pairs whole, and one in five parts.
  local parts: {string} = { "1/1", "1/1", "1/1", "1/5", "2/5", "3/5", "4/5", "5/5" }
  for _, reps in ipairs({ "1", "3", "7" }) do
    local all, runs = 0.0, 0
    for _, part in ipairs(parts) do
      local env = job({ EVAL_PART = part, EVAL_REPS = reps, EVAL_USD = "9.1" })
      all = all + tonumber(Steps.share(env))!
      runs = runs + Steps.own_reps(env)
    end
    assert(all <= 9.1 and all > 9.098, reps .. " reps: " .. tostring(all))
    assert(runs == 4 * tonumber(reps)!, tostring(runs))
  end
end

local function test_the_inputs_of_a_round_are_refused_by_why()
  assert(Steps.refusal(job({ EVAL_USD = "5.44" })) == nil)
  assert(Steps.refusal(job({ EVAL_RUNNER = "pi", EVAL_EFFORT = "xhigh" })) == nil)
  local refused: {{string: string}} = {
    { EVAL_USD = "5.43", why = "give 5.44 or more" }, { EVAL_USD = ".5", why = "usd is dollars" },
    { EVAL_USD = "5.", why = "usd is dollars" }, { EVAL_USD = "1e3", why = "usd is dollars" }, { EVAL_USD = "", why = "usd is dollars" },
    { EVAL_REPS = "0", why = "reps is a whole number" }, { EVAL_REPS = "3x", why = "reps is a whole number" },
    { GITHUB_RUN_ATTEMPT = "2", why = "dispatch a new round" }, { EVAL_RUNNER = "codex", why = "runner is" },
    { EVAL_EFFORT = "low medium", why = "effort is" },
  }
  for _, more in ipairs(refused) do
    local why = Steps.refusal(job(more)) or ""
    assert(why:find(more["why"]!, 1, true) ~= nil, more["why"]! .. ": " .. why)
  end
end

local function test_a_key_and_a_signed_token_are_found_and_their_starts_are_not()
  local long = ("aB3_-"):rep(4)
  for _, text in ipairs({ "x\nsk-ant-api03-" .. long .. "\n", "sk-ant- sk-ant-oat01-" .. long, "\0eyJ" .. long .. ".eyJh" }) do
    assert(Steps.holds_token(text), text)
  end
  for _, text in ipairs({ "", "sk-ant-api03-" .. long:sub(2), "sk-ant-" .. long, "eyJ" .. long, "eyJ" .. long:sub(2) .. ".eyJ" }) do
    assert(not Steps.holds_token(text), text)
  end
end

local function test_each_line_of_a_models_is_set_in()
  assert(Steps.set_in("a\n\r===== b\n") == "| a\n| \n| ===== b\n", Steps.set_in("a\n\r===== b\n"))
  assert(#Steps.set_in(("x"):rep(40000)) == 30003)
end
