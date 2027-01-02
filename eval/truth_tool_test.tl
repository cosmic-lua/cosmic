--- Each eval task whose answer [`testdata/files/truth/truth.tl`] reads off cosmic's own tree has an answer on this
--- tree. One that reads none (a constant that was renamed, a file with no such line) is unfit, and a round pays for
--- its runs and grades none.
local Agent = require("eval.agent")
local AgentTasks = require("eval.agent_tasks")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy{
  profiles = { "cosmic" },
  grants = {
    { path = "eval/testdata/files/truth/", letters = "r" },
    { path = "cosmic/", letters = "r" },
    { path = "doc/guides/", letters = "r" },
    { path = "internal/", letters = "r" },
    { path = "lang/", letters = "r" },
    { path = "internal/ci/", letters = "r" },
    { path = "cmd/", letters = "r" },
  },
}

--- Where the script takes the one task its words name.
local TAIL <const> = "local name, data = ..."

--- What follows the script's tasks here, in place of [`TAIL`]: each task its words name, `name:dir` for one of a
--- directory, after a line of `== ` and the word. One process answers for them all, since starting one takes longer than
--- most of them do.
local EACH <const> = [[
for _, asked in ipairs({ ... }) do
  local name, dir = asked:match("^([^:]*):?(.*)$")
  print("== " .. asked)
  local ok, why = pcall(function() tasks[name or ""]!(if dir ~= "" then dir else nil end) end)
  if not ok then print("== " .. asked .. " raised: " .. tostring(why)) end
end
]]

local function test_each_task_on_the_tree_has_an_answer()
  local script = assert(Fs.read("eval/testdata/files/truth/truth.tl"))
  local tail = assert(script:find("\n" .. TAIL, 1, true), "truth.tl does not end as this test knows it")
  local words: mut {string} = { "-" }
  for _, task in ipairs(AgentTasks.all) do
    -- A task on a fixture project, or one that is served data, does not move with the tree.
    local name = task.truth:match('^"%$tool" %- ([%w%-]+)')
    if name ~= nil and task.fixture == nil and task.servers == nil and task.site == nil and task.setup == nil then
      for _, target in ipairs(task.choices or { {} }) do
        local dir = target["dir"]
        words[#words + 1] = if dir ~= nil then name .. ":" .. dir else name end
      end
    end
  end
  assert(#words > 10, table.concat(words, " "))
  local started = Test.cosmic(words, { input = script:sub(1, tail) .. EACH, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, result.stderr)
  local answers = "\n" .. (result.stdout or "")
  for i = 2, #words do
    local word = assert(words[i])
    local _, at = answers:find("\n== " .. word .. "\n", 1, true)
    assert(at ~= nil and answers:find("\n== " .. word .. " raised: ", 1, true) == nil, word .. ": " .. answers)
    local answer = answers:sub(at + 1):gsub("^== .*", ""):gsub("\n== .*", "")
    assert(Agent.lines_of(answer) ~= "", word .. " has no answer on this tree: " .. answers:sub(at + 1, at + 300))
  end
end
