--- The task long-letters of [`agent.tl`]: the letters its script writes, and the answer it says is right.
local AgentTasks = require("eval.agent_tasks")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "eval/testdata/files/long-letters/", letters = "r" } } }

local function test_the_letters_outgrow_a_conversation_and_ask_what_the_prompt_names(tmp: string)
  local script = assert(Fs.read("eval/testdata/files/long-letters/letters.tl"))
  local function run(word: string): string
    local started = Test.cosmic({ "-", word }, { input = script, stdout = "capture", stderr = "capture", cwd = tmp,
      timeout_ns = Clock.seconds(60) })
    local result = assert(Child.run(started.argv, started.options))
    assert(result.code == 0, result.stderr)
    return result.stdout or ""
  end
  local prompt = ""
  for _, task in ipairs(AgentTasks.all) do
    if task.name == "long-letters" then prompt = task.prompt end
  end
  assert(run("lay") == "")
  local truth = "\n" .. run("truth")
  local bytes = 0
  local asked: mut {string: boolean} = {}
  for i = 1, 24 do
    local name = ("%02d"):format(i)
    local text = assert(Fs.read(tmp .. "/letters/" .. name .. ".txt"))
    -- Two fit in one output of run, which is 64KB at the most.
    assert(#text < 32 * 1024, name .. ": " .. tostring(#text))
    bytes = bytes + #text
    local ask = assert(truth:match("\n" .. name .. " (%a+)\n"), name)
    assert(prompt:find(ask .. " (", 1, true) ~= nil, ask)
    asked[ask] = true
  end
  assert(#assert(Fs.list(tmp .. "/letters")) == 24)
  -- Past 150,000 tokens, where cosmic agent has summed up a conversation of any model, at some 4.3 bytes a token.
  assert(bytes > 700000, tostring(bytes))
  for _, ask in ipairs({ "refund", "repair", "replacement", "address", "invoice", "cancel" }) do
    assert(asked[ask] == true, ask)
  end
  local card = truth:match("\n(name=.*)$") or ""
  assert(card:match("^name=Maren Tull\nlimit=55\nhours=Tue%-Fri 9%-16\nnever=voucher\ncourt=%d%d,%d%d[%d,]*\n$") ~= nil, card)
end
