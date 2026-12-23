--- [`eval.guide`]: its fixture holds what the tree's docs rules let a transcript quote, and its steps are the guide's.
local Fs = require("cosmic.fs")
local Guide = require("eval.guide")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "eval/guide/testdata/", letters = "r" }, { path = "doc/guides/agent.md", letters = "r" } } }

--- A transcript quotes the fixture's lines, and doc/guides/agent.md is a public doc, which holds no `TODO`: so the
--- fixture holds none either, and a re-record needs no edit of it first. Its Markdown is kept under `.fixture`, which
--- the tree's link checks pass over.
local function test_the_fixture_holds_no_todo()
  local files = assert(Fs.walk("eval/guide/testdata/tidy"))
  assert(#files == 6, tostring(#files))
  for _, file in ipairs(files) do
    local text = assert(Fs.read("eval/guide/testdata/tidy/" .. file))
    assert(text:find("TODO", 1, true) == nil, file)
    assert(file:match("%.md$") == nil, file .. " is checked as the tree's Markdown: keep it as " .. file .. ".fixture")
  end
end

--- Each `cosmic agent ask` the guide runs on `tidy` is a step, as the guide writes it; the steps that show another
--- model, an image or audio are recorded by hand. The steps keep the order of the recorded session, which the guide's
--- sections do not follow.
local function test_each_command_of_the_guide_is_a_step()
  local steps: mut {string: boolean} = {}
  for _, words in ipairs(Guide.steps) do
    local flags: mut {string} = {}
    for i = 1, #words - 1 do
      flags[#flags + 1] = words[i]
    end
    local prompt = assert(words[#words], "a step with no words")
    local head = if #flags > 0 then table.concat(flags, " ") .. " " else "" end
    steps["cosmic agent ask " .. head .. "'" .. prompt .. "'"] = true
  end
  local guide = assert(Fs.read("doc/guides/agent.md"))
  local seen = 0
  for line in (guide .. "\n"):gmatch("([^\n]*)\n") do
    if line:match("^cosmic agent ask ") ~= nil and line:find("--model", 1, true) == nil and
        line:find("--image", 1, true) == nil and line:find("--audio", 1, true) == nil then
      seen = seen + 1
      assert(steps[line] == true, "the guide runs a command no step records: " .. line)
    end
  end
  assert(seen == #Guide.steps, tostring(seen))
end

--- The session list is recorded after the last step, so that it counts every step's messages. Only the steps are given
--- the credential.
local function test_the_session_list_is_recorded_after_the_steps()
  local runs = Guide.runs()
  local last = assert(runs[#runs])
  assert(last.name == "sessions" and table.concat(last.words, " ") == "agent sessions", last.name)
  local names: mut {string: boolean} = {}
  local signed = 0
  for _, one in ipairs(runs) do
    assert(names[one.name] == nil, one.name .. " names two runs: the second's files replace the first's")
    names[one.name] = true
    assert(one.signed == (one.name:match("^r%d+$") ~= nil), one.name)
    if one.signed then signed = signed + 1 end
  end
  assert(signed == #Guide.steps, tostring(signed))
end
