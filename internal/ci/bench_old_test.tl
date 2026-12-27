--- [`BenchOld.fetch`] against a git that answers each call as scripted; no test runs the host's git.
local BenchOld = require("internal.ci.bench_old")
local ChangedPaths = require("internal.ci.changed_paths")
local StepFake = require("internal.ci.step_fake")

local SHA <const> = "0123456789abcdef0123456789abcdef01234567"

--- What the step came to for `against`: its status, its outputs, what it said, and the git calls it made. A call that
--- `answers` does not name fails.
local function fetch(against: string, answers: {string: string}): integer, string, string, {string}
  local fake = StepFake.new()
  local made: mut {string} = {}
  local code = BenchOld.fetch({ AGAINST = against }, fake.step, function(argv: {string}, _seconds: integer): ChangedPaths.Ran
    local call = table.concat(argv, " ")
    made[#made + 1] = call
    local answer = answers[call]
    return { ok = answer ~= nil, output = answer or "" }
  end)
  return code, StepFake.text(fake.outputs), StepFake.text(fake.printed), made
end

--- What git answers once `want` is fetched as [`SHA`].
local function brought(want: string): {string: string}
  return {
    ["check-ref-format refs/heads/topic"] = "",
    ["fetch --quiet --no-tags --depth=1 origin " .. want] = "",
    ["rev-parse --verify FETCH_HEAD^{commit}"] = SHA .. "\n",
    ["log -1 --format=%H %s " .. SHA] = SHA .. " the old\n",
    ["log -1 --format=%H %s HEAD"] = "abc the new\n",
  }
end

local function test_a_branch_and_a_whole_commit_id_are_fetched()
  for against, want in pairs({ ["topic"] = "refs/heads/topic", [SHA] = SHA }) do
    local code, output, said = fetch(against, brought(want))
    assert(code == 0 and output == "sha=" .. SHA .. "\n", against .. ": " .. output)
    assert(said == "old: " .. SHA .. " the old\nnew: abc the new\n", said)
  end
end

--- None of these is fetched: a compare with main has no old side, and the others are no branch's name, by git.
local function test_what_names_no_branch_is_refused_before_a_fetch()
  for _, against in ipairs({ "", "a..b", "--upload-pack=x", SHA:sub(1, 39) .. "\n" }) do
    local code, output, _, made = fetch(against, {})
    assert(code == 2 and output == "", against)
    for _, call in ipairs(made) do
      assert(call:find("^fetch") == nil, call)
    end
  end
end

local function test_a_branch_origin_does_not_have_is_refused()
  local code, output = fetch("topic", { ["check-ref-format refs/heads/topic"] = "" })
  assert(code == 2 and output == "")
end
