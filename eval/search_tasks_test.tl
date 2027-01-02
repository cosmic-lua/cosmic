--- The search tasks of [`agent.tl`], which it reads from eval/testdata/files/search-*.
local Agent = require("eval.agent")
local AgentTasks = require("eval.agent_tasks")
local Fs = require("cosmic.fs")
local Sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "eval/testdata/", letters = "r" } } }

local TESTDATA <const> = assert(Sys.getcwd()) .. "/eval/testdata"

--- What eval/agent reads of a line with these tasks, for two tools and `reps` runs of each.
local function parsed(tasks: string, reps: integer): Agent.Options?, string
  return Agent.parse({ "--tool", "a=/c", "--tool", "b=/c", "--fixture", "/f", "--out", "/o", "--testdata", TESTDATA,
    "--tasks", tasks, "--reps", tostring(reps) })
end

--- Each directory search-* is a task: a prompt, what its program must print, and files to start from, each named for the
--- file it stands for with `.txt` after it.
local function test_every_search_task_is_whole()
  local seen = 0
  for _, name in ipairs(assert(Fs.list(TESTDATA .. "/files"))) do
    if name:sub(1, 7) ~= "search-" then continue end
    seen = seen + 1
    local options, why = parsed(name, 1)
    assert(options ~= nil, why)
    local task = assert(options.tasks[1])
    assert(task.name == name and task.prompt ~= "" and task.usd == AgentTasks.SEARCH_RUN_USD, name)
    assert(assert(Fs.read(TESTDATA .. "/files/" .. name .. "/want.txt")) ~= "", name)
    local files = assert(Fs.list(TESTDATA .. "/" .. task.fixture!))
    assert(#files > 0, name)
    for _, file in ipairs(files) do
      assert(file:match("^.+%.[%w]+%.txt$") ~= nil, name .. "/in/" .. file)
    end
  end
  assert(seen > 0)
end

local function test_all_leaves_the_search_tasks_out()
  local options, why = parsed("all", 1)
  assert(options ~= nil, why)
  for _, task in ipairs(options.tasks) do
    assert(task.name:sub(1, 7) ~= "search-", task.name)
  end
end

--- The limits of a round's search runs are added up before the first.
local function test_a_round_of_search_tasks_that_could_spend_too_much_is_refused()
  local fits = math.tointeger(Agent.SEARCH_ROUND_USD // (2 * AgentTasks.SEARCH_RUN_USD))!
  local options, why = parsed("search-ledger", fits)
  assert(options ~= nil, why)
  local refused, because = parsed("search-ledger", fits + 1)
  assert(refused == nil and because:find("over a round's", 1, true) ~= nil, because)
end

local function test_a_search_task_that_is_not_there_is_refused()
  for _, name in ipairs({ "search-none", "search-../shop-dead", "search-" }) do
    local options, why = parsed(name, 1)
    assert(options == nil and why:find("no task " .. name, 1, true) ~= nil, why)
  end
end
