--- The expressions and the action inputs in the workflows under
--- .github/workflows/ and the local actions under .github/actions/, read
--- as GitHub reads them when a run starts: a context named where GitHub
--- gives none, a step or a job that is not there, and an input that the
--- action does not declare would otherwise show at the run, some of them as
--- an empty value and no failure.
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local String = require("cosmic.string")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = ".github/", letters = "r" } } }

local WORKFLOWS <const> = ".github/workflows"
local ACTIONS <const> = ".github/actions"
local READ <const>: Json.DecodeOptions = { json5 = true, hash_comments = true }

local type Object = {string: Json.Value}
local type Names = {string: boolean}

local function names(words: string): Names
  local out: mut {string: boolean} = {}
  for word in words:gmatch("%S+") do
    out[word] = true
  end
  return out
end

--- What an expression may name by the key it stands under, as GitHub's
--- docs say ("Contexts reference", "Context availability"): contexts, and
--- the functions that only some keys take, which end in `()`. A key with
--- no row is one where no file here has an expression, whether GitHub takes
--- one there or not: the first that does adds the key's row.
local STATUS <const> = " always() cancelled() success() failure()"
local IN_JOB <const> = "github needs strategy matrix vars inputs"
local IN_STEP <const> = IN_JOB .. " job runner env steps"
local WORKFLOW_KEYS <const>: {string: Names} = {
  ["run-name"] = names("github inputs vars"),
  concurrency = names("github inputs vars"),
  env = names("github inputs vars secrets"),
}
local JOB_KEYS <const>: {string: Names} = {
  name = names(IN_JOB),
  ["runs-on"] = names(IN_JOB),
  ["timeout-minutes"] = names(IN_JOB),
  ["continue-on-error"] = names(IN_JOB),
  concurrency = names(IN_JOB),
  container = names(IN_JOB),
  environment = names(IN_JOB),
  env = names(IN_JOB .. " secrets"),
  defaults = names(IN_JOB .. " env"),
  strategy = names("github needs vars inputs"),
  ["if"] = names("github needs vars inputs" .. STATUS),
  outputs = names(IN_STEP .. " secrets"),
}
local OF_STEP <const> = names(IN_STEP .. " secrets hashfiles()")
local STEP_KEYS <const>: {string: Names} = {
  name = OF_STEP,
  run = OF_STEP,
  with = OF_STEP,
  env = OF_STEP,
  ["continue-on-error"] = OF_STEP,
  ["timeout-minutes"] = OF_STEP,
  ["working-directory"] = OF_STEP,
  ["if"] = names(IN_STEP .. " hashfiles()" .. STATUS),
}
--- A composite action's steps are given no `needs`, `vars` or `secrets`:
--- what they hold comes in as an input.
local IN_ACTION <const> = "github inputs strategy matrix job runner env steps"
local OF_ACTION_STEP <const> = names(IN_ACTION .. " hashfiles()")
local ACTION_STEP_KEYS <const>: {string: Names} = {
  name = OF_ACTION_STEP,
  run = OF_ACTION_STEP,
  shell = OF_ACTION_STEP,
  with = OF_ACTION_STEP,
  env = OF_ACTION_STEP,
  ["continue-on-error"] = OF_ACTION_STEP,
  ["working-directory"] = OF_ACTION_STEP,
  ["if"] = names(IN_ACTION .. " hashfiles()" .. STATUS),
}
local ACTION_KEYS <const>: {string: Names} = {
  -- An input's default.
  inputs = names("github strategy matrix job runner hashfiles()"),
  outputs = names(IN_ACTION),
}

--- The functions every key that takes an expression takes.
local FUNCTIONS <const> = names("contains() startswith() endswith() format() join() tojson() fromjson() case()")
local LITERALS <const> = names("true false null")

--- The inputs of each action of another repository that a step uses, at
--- the pin internal/build/workflows_test.tl holds it to. A name that ends in
--- `*` stands for each name it starts.
local INPUTS <const>: {string: Names} = {
  ["actions/attest-build-provenance"] = names("subject-path subject-digest subject-name subject-checksums " ..
      "predicate-type predicate predicate-path push-to-registry create-storage-record show-summary github-token"),
  ["actions/cache/restore"] = names("path key restore-keys enableCrossOsArchive fail-on-cache-miss lookup-only"),
  ["actions/cache/save"] = names("path key upload-chunk-size enableCrossOsArchive"),
  ["actions/checkout"] = names("repository ref token ssh-key ssh-known-hosts ssh-strict ssh-user persist-credentials " ..
      "path clean filter sparse-checkout sparse-checkout-cone-mode fetch-depth fetch-tags show-progress lfs " ..
      "submodules set-safe-directory github-server-url allow-unsafe-pr-checkout"),
  ["actions/create-github-app-token"] = names("client-id app-id private-key owner repositories enterprise " ..
      "skip-token-revoke github-api-url permission-*"),
  ["actions/download-artifact"] = names("name artifact-ids path pattern merge-multiple github-token repository run-id " ..
      "skip-decompress digest-mismatch"),
  ["actions/upload-artifact"] = names("name path if-no-files-found retention-days compression-level overwrite " ..
      "include-hidden-files archive"),
}

--- One name an expression reads: a context, or a function with `()` after
--- it, in lower case, as GitHub reads them in any; and the properties read
--- of it in turn, up to one that is computed.
local record Reference
  name: string
  path: {string}
end

--- The names `text`, the inside of a `${{ }}`, reads. Text with a
--- character that no expression has, such as a string's `"`, raises; the
--- order of what it holds is not checked.
local function references(text: string): {Reference}
  local out: mut {Reference} = {}
  local at = 1
  while at <= #text do
    local name = text:match("^[%a_][%w_-]*", at)
    if name ~= nil then
      at = at + #name
      if text:match("^%s*%(", at) ~= nil then
        out[#out + 1] = { name = name:lower() .. "()", path = {} }
      elseif LITERALS[name:lower()] ~= true then
        local path: mut {string} = {}
        while true do
          local whole, property = text:match("^(%s*%.%s*([%w_*-]+))", at)
          if whole == nil then whole, property = text:match("^(%s*%[%s*'([^']*)'%s*%])", at) end
          if whole == nil or property == nil then break end
          path[#path + 1] = property
          at = at + #whole
        end
        out[#out + 1] = { name = name:lower(), path = path }
      end
    else
      local token = text:match("^%s+", at) or text:match("^'[^']*'", at) or text:match("^%-?%d[%w.]*", at) or
        text:match("^&&", at) or text:match("^||", at) or text:match("^[=!<>]=", at) or
        text:match("^[!<>(),%[%]]", at) or text:match("^%.[%w_*-]+", at)
      assert(token ~= nil, "GitHub reads no expression from `" .. text:sub(at) .. "`")
      at = at + #token
    end
  end
  return out
end

--- Every string in `value`, at any depth.
local function strings_in(value: Json.Value?, out: mut {string})
  local one = Json.string_of(value)
  if one ~= nil then out[#out + 1] = one end
  for _, item in ipairs(Json.array_of(value) or {}) do
    strings_in(item, out)
  end
  for _, item in pairs(Json.object_of(value) or {}) do
    strings_in(item, out)
  end
end

--- The inside of each `${{ }}` in `text`, and `text` without them, which
--- keeps a `${{` that nothing closes. A `}}` in a string closes nothing.
local function split(text: string): ({string}, string)
  local inside: mut {string} = {}
  local rest, at = "", 1
  while true do
    local open = text:find("${{", at, true)
    if open == nil then break end
    local to = open + 3
    while to <= #text and text:sub(to, to + 1) ~= "}}" do
      to = if text:sub(to, to) == "'" then (text:find("'", to + 1, true) or #text) + 1 else to + 1 end
    end
    if to > #text then break end
    inside[#inside + 1] = text:sub(open + 3, to - 1)
    rest = rest .. text:sub(at, open - 1)
    at = to + 2
  end
  return inside, rest .. text:sub(at)
end

--- What an expression can name where it stands.
local record Scope
  --- The inputs the workflow or action declares.
  inputs: Names
  --- The jobs its job needs, each with the outputs it declares.
  needs: {string: Names}
  --- The steps before it that have an id, each with the outputs its
  --- local action declares; `any` for a step that sets its own.
  steps: mut {string: Names}
end
local ANY <const> = names("*")

--- Why `path`, read of the steps or the jobs `known`, names nothing there
--- is; "" where it does. `properties` are what one has beside `outputs`.
local function missing(path: {string}, known: {string: Names}, properties: Names): string
  local id, property, output = path[1], path[2], path[3]
  if id == nil or id == "*" then return "" end
  local outputs = known[id]
  if outputs == nil then return "none has that id there" end
  if property == nil or property == "*" or properties[property] == true then return "" end
  if property ~= "outputs" then return "it has no " .. property end
  if output == nil or output == "*" or outputs["*"] == true or outputs[output] == true then
    return ""
  end
  return "it declares no output " .. output
end

--- Adds to `found` what is wrong in the expressions of `value`, which
--- stands under `key` of `where`: `allowed` is the key's row above.
local function hold(where: string, key: string, value: Json.Value?, allowed: Names?, scope: Scope, found: mut {string})
  local texts: mut {string} = {}
  strings_in(value, texts)
  for _, text in ipairs(texts) do
    local expressions, rest = split(text)
    if rest:find("${{", 1, true) ~= nil then
      found[#found + 1] = where .. "'s " .. key .. " opens a `${{` it does not close"
    elseif key == "if" and #expressions == 0 then
      -- An `if` is one expression without them.
      expressions = { text }
    elseif key == "if" and rest ~= "" then
      found[#found + 1] = where .. "'s if has text outside its `${{ }}`, which makes it always true: write one expression"
    end
    for _, expression in ipairs(expressions) do
      local ok, read = pcall(references, expression)
      if not ok then
        local why = tostring(read)
        found[#found + 1] = where .. "'s " .. key .. ": " .. why
      else
        for _, reference in ipairs(read) do
          local name, path = reference.name, reference.path
          local wrong = ""
          if allowed == nil then
            wrong = "this test has no row for the key: add what GitHub's docs give there"
          elseif allowed[name] ~= true and FUNCTIONS[name] ~= true then
            wrong = "GitHub does not give it there"
          elseif name == "steps" then
            wrong = missing(path, scope.steps, names("outcome conclusion"))
          elseif name == "needs" then
            wrong = missing(path, scope.needs, names("result"))
          elseif name == "inputs" and path[1] ~= nil and path[1] ~= "*" and scope.inputs[path[1]] ~= true then
            wrong = "no such input is declared"
          end
          if wrong ~= "" then
            found[#found + 1] = where .. "'s " .. key .. " reads " .. table.concat({ name, table.unpack(path) }, ".") ..
              ": " .. wrong
          end
        end
      end
    end
  end
end

--- The file of the local action a `uses` names, read; nil where there is
--- none, which internal/build/workflows_test.tl refuses.
local type Local = function(uses: string): Object?

local function keys_of(value: Json.Value?): Names
  local out: mut {string: boolean} = {}
  for name in pairs(Json.object_of(value) or {}) do
    out[name] = true
  end
  return out
end

--- Adds to `found` each input `step` passes that its action does not
--- declare, and each a local action requires that it does not pass.
local function hold_inputs(where: string, step: Object, uses: string, action: Object?, found: mut {string})
  local with = Json.object_of(step["with"]) or {}
  local remote = uses:match("^([^@]+)@")
  local declared: Names? = nil
  if action ~= nil then
    declared = keys_of(action["inputs"])
    for name, value in pairs(Json.object_of(action["inputs"]) or {}) do
      local input = Json.object_of(value) or {}
      if input["required"] == true and input["default"] == nil and with[name] == nil then
        found[#found + 1] = where .. " does not pass " .. name .. ", which " .. uses .. " requires"
      end
    end
  elseif remote ~= nil then
    declared = INPUTS[remote:lower()]
    if declared == nil then
      found[#found + 1] = where .. " uses " .. remote .. ", whose inputs INPUTS in " ..
        "internal/build/workflow_expressions_test.tl does not list: add them from its action.yml"
    end
  end
  if declared == nil then return end
  for name in pairs(with) do
    local family = name:match("^[^-]+%-")
    if declared[name] ~= true and (family == nil or declared[family .. "*"] ~= true) then
      found[#found + 1] = where .. " passes " .. name .. ", which " .. (remote or uses) .. " does not declare"
    end
  end
end

--- Holds `steps` in order, each under the rows of `rows`, and leaves in
--- `scope` every step that has an id.
local function hold_steps(where: string, steps: {Json.Value}, rows: {string: Names}, scope: Scope, local_action: Local,
                          found: mut {string})
  for i, value in ipairs(steps) do
    local step = assert(Json.object_of(value))
    local here = where .. " step " .. tostring(i)
    for key, inside in pairs(step) do
      hold(here, key, inside, rows[key], scope, found)
    end
    local uses = Json.string_of(step["uses"])
    local action = if uses ~= nil and String.starts_with(uses, "./") then local_action(uses) else nil end
    if uses ~= nil then hold_inputs(here, step, uses, action, found) end
    local id = Json.string_of(step["id"])
    if id ~= nil then
      scope.steps[id] = if action ~= nil then keys_of(action["outputs"]) else ANY end
    end
  end
end

--- What is wrong in the expressions and `with`s of `workflow`, in order.
local function workflow_problems(path: string, workflow: Object, local_action: Local): {string}
  local found: mut {string} = {}
  local inputs: mut {string: boolean} = {}
  local on = Json.object_of(workflow["on"]) or {}
  for _, trigger in ipairs({ "workflow_dispatch", "workflow_call" }) do
    for name in pairs(keys_of((Json.object_of(on[trigger]) or {})["inputs"])) do
      inputs[name] = true
    end
  end
  local jobs = Json.object_of(workflow["jobs"]) or {}
  for key, value in pairs(workflow) do
    if key ~= "jobs" then
      hold(path, key, value, WORKFLOW_KEYS[key], { inputs = inputs, needs = {}, steps = {} }, found)
    end
  end
  for job_name, value in pairs(jobs) do
    local where = path .. " job " .. job_name
    local job = assert(Json.object_of(value))
    local needs: mut {string: Names} = {}
    local listed: mut {string} = {}
    strings_in(job["needs"], listed)
    for _, name in ipairs(listed) do
      local needed = Json.object_of(jobs[name])
      if needed == nil then
        found[#found + 1] = where .. " needs " .. name .. ", which is no job"
      else
        needs[name] = keys_of(needed["outputs"])
      end
    end
    local scope: Scope = { inputs = inputs, needs = needs, steps = {} }
    hold_steps(where, Json.array_of(job["steps"]) or {}, STEP_KEYS, scope, local_action, found)
    -- After its steps: a job's outputs read any of them.
    for key, inside in pairs(job) do
      if key ~= "steps" then hold(where, key, inside, JOB_KEYS[key], scope, found) end
    end
  end
  table.sort(found)
  return found
end

--- What is wrong in the expressions and `with`s of the composite `action`.
local function action_problems(path: string, action: Object, local_action: Local): {string}
  local found: mut {string} = {}
  local scope: Scope = { inputs = keys_of(action["inputs"]), needs = {}, steps = {} }
  local runs = Json.object_of(action["runs"]) or {}
  hold_steps(path, Json.array_of(runs["steps"]) or {}, ACTION_STEP_KEYS, scope, local_action, found)
  for key, value in pairs(action) do
    if key ~= "runs" then hold(path, key, value, ACTION_KEYS[key], scope, found) end
  end
  table.sort(found)
  return found
end

--- The workflow or action file `path` holds.
local function read(path: string): Object
  local text = assert(Fs.read(path))
  local object, why = Json.decode_object(text, READ)
  assert(object ~= nil, path .. ": " .. tostring(why))
  return object
end

local function local_action(uses: string): Object?
  for _, name in ipairs({ "/action.yml", "/action.yaml" }) do
    local path = uses:gsub("^%./", "") .. name
    if assert(Fs.status(path)).exists then return read(path) end
  end
  return nil
end

local function test_every_expression_and_input_is_one_github_knows()
  local found: mut {string} = {}
  local workflows, actions = 0, 0
  for _, name in ipairs((assert(Fs.list(WORKFLOWS)))) do
    local path = WORKFLOWS .. "/" .. name
    workflows = workflows + 1
    for _, problem in ipairs(workflow_problems(path, read(path), local_action)) do
      found[#found + 1] = problem
    end
  end
  for _, relative in ipairs((assert(Fs.walk(ACTIONS)))) do
    if relative:match("/action%.ya?ml$") ~= nil then
      local path = ACTIONS .. "/" .. relative
      actions = actions + 1
      for _, problem in ipairs(action_problems(path, read(path), local_action)) do
        found[#found + 1] = problem
      end
    end
  end
  assert(#found == 0, table.concat(found, "\n"))
  assert(workflows > 0 and actions > 0, "no workflow or no action read")
end

--- The actions of the synthetic workflows below.
local function synthetic_action(uses: string): Object?
  if uses ~= "./a" then return nil end
  return (assert(Json.decode_object([=[{ inputs: { leg: { required: true }, shell: { required: true, default: "sh" } },
    outputs: { key: { value: "" } } }]=], READ)))
end

--- What a workflow whose one tested job has `job` as its keys is refused for.
local function problems_of(job: string): string
  local text = [=[{ on: { workflow_dispatch: { inputs: { seed: {} } } }, jobs: {
    first: { outputs: { sha: "x" }, steps: [] }, other: { steps: [] }, j: { needs: ["first"], ]=] .. job .. " } } }"
  return table.concat(workflow_problems("w", assert(Json.decode_object(text, READ)), synthetic_action), "\n")
end

local function test_a_name_github_does_not_give_is_refused()
  local steps = [=[steps: [ { id: "one", run: "x" }, { id: "two", uses: "./a", with: { leg: "l" } }, { %s }, { id: "late" } ]]=]
  local cases: {{string}} = {
    -- Where each context stands.
    { [=[env: { A: "${{ runner.temp }}" }, steps: []]=], "w job j's env reads runner.temp: GitHub does not give it there" },
    { [=["if": "matrix.leg == 'a'", steps: []]=], "w job j's if reads matrix.leg: GitHub does not give it there" },
    { [=[name: "${{ hashFiles('a') }}", steps: []]=], "w job j's name reads hashfiles(): GitHub does not give it there" },
    { [=["timeout-minutes": "${{ always() }}", steps: []]=], "w job j's timeout-minutes reads always(): GitHub does not give it there" },
    { [=[permissions: "${{ github.actor }}", steps: []]=], "w job j's permissions reads github.actor: this test has no row for the key" },
    { steps:format([=["if": "secrets.A != ''"]=]), "w job j step 3's if reads secrets.A: GitHub does not give it there" },
    { steps:format([=[run: "${{ gihub.sha }}"]=]), "w job j step 3's run reads gihub.sha: GitHub does not give it there" },
    -- What a step, a job and an input are called.
    { steps:format([=[run: "${{ steps.late.outputs.a }}"]=]), "w job j step 3's run reads steps.late.outputs.a: none has that id there" },
    { steps:format([=["if": "steps['tow'].outcome == 'success'"]=]), "w job j step 3's if reads steps.tow.outcome: none has that id there" },
    { steps:format([=["if": "steps.one.result == 'success'"]=]), "w job j step 3's if reads steps.one.result: it has no result" },
    { steps:format([=[run: "${{ steps.two.outputs.kye }}"]=]), "w job j step 3's run reads steps.two.outputs.kye: it declares no output kye" },
    { steps:format([=[run: "${{ needs.other.result }}"]=]), "w job j step 3's run reads needs.other.result: none has that id there" },
    { steps:format([=[run: "${{ needs.first.outputs.sah }}"]=]), "w job j step 3's run reads needs.first.outputs.sah: it declares no output sah" },
    { steps:format([=[run: "${{ inputs.sede }}"]=]), "w job j step 3's run reads inputs.sede: no such input is declared" },
    { [=[outputs: { a: "${{ steps.gone.outputs.a }}" }, steps: []]=], "w job j's outputs reads steps.gone.outputs.a: none has that id there" },
    -- What is no expression.
    { steps:format([=[run: "${{ github.sha "]=]), "w job j step 3's run opens a `${{` it does not close" },
    { steps:format([=["if": "${{ always() }} && steps.one.outcome == 'x'"]=]), "w job j step 3's if has text outside its `${{ }}`" },
    { steps:format([=["if": "${{ failure() }}\n"]=]), "w job j step 3's if has text outside its `${{ }}`" },
    { steps:format([=["if": "github.ref == \"main\""]=]), "GitHub reads no expression from `\"main\"`" },
    -- What an action is passed.
    { steps:format([=[uses: "./a", with: { leg: "l", shel: "sh" }]=]), "w job j step 3 passes shel, which ./a does not declare" },
    { steps:format([=[uses: "./a"]=]), "w job j step 3 does not pass leg, which ./a requires" },
    { steps:format([=[uses: "actions/checkout@1", with: { "fetch-dept": 0 }]=]), "w job j step 3 passes fetch-dept, which actions/checkout does not declare" },
    { steps:format([=[uses: "o/new@1"]=]), "w job j step 3 uses o/new, whose inputs INPUTS in" },
  }
  for _, case in ipairs(cases) do
    local job, wanted = assert(case[1]), assert(case[2])
    local got = problems_of(job)
    assert(got:find(wanted, 1, true) ~= nil and not got:find("\n", 1, true), job .. "\nwas refused for:\n" .. got)
  end
  local gone = workflow_problems("w", assert(Json.decode_object([=[{ jobs: { j: { needs: "gone", steps: [] } } }]=], READ)), synthetic_action)
  assert(table.concat(gone, "\n") == "w job j needs gone, which is no job", table.concat(gone, "\n"))
end

--- The keys of the workflow itself, which start before any runner has.
local function test_a_workflows_own_keys_are_held()
  local function problems(text: string): string
    return table.concat(workflow_problems("w", assert(Json.decode_object(text, READ)), synthetic_action), "\n")
  end
  assert(problems([=[{ env: { A: "${{ github.sha }} ${{ secrets.A }}" }, concurrency: { group: "${{ github.ref }}" } }]=]) == "")
  local got = problems([=[{ env: { A: "${{ runner.temp }}" }, concurrency: { group: "${{ secrets.A }}" }, name: "${{ github.ref }}" }]=])
  assert(got == "w's concurrency reads secrets.A: GitHub does not give it there\n" ..
      "w's env reads runner.temp: GitHub does not give it there\n" ..
      "w's name reads github.ref: this test has no row for the key: add what GitHub's docs give there", got)
end

local function test_a_name_github_gives_is_taken()
  for _, job in ipairs({
      [=[env: { A: "${{ secrets.A }}" }, "if": "!cancelled() && needs.first.result == 'success'", steps: []]=],
      [=[outputs: { a: "${{ steps.one.outputs.any }}" }, steps: [ { id: "one" } ]]=],
      [=[strategy: { matrix: { a: "${{ fromJSON(needs.first.outputs.sha) }}" } }, steps: []]=],
      [=[steps: [ { id: "one", uses: "./a", with: { leg: "l" } }, { "if": "always() && Steps.one.outputs.key != 'it''s' && inputs['seed'] >= 2",
      run: "${{ hashFiles('a}') }} ${{ toJSON(steps) }} ${{ github.event.commits[0].id }} ${{ github['ref'] }}" } ]]=],
      [=[steps: [ { run: "a ${{ fromJSON('{\"a\":{\"b\":1}}').a.b }} b ${{ format('{{{0}}}', github.sha) }}" } ]]=],
      [=[steps: [ { uses: "actions/create-github-app-token@1", with: { "permission-contents": "write" } } ]]=],
  }) do
    assert(problems_of(job) == "", job .. "\nwas refused for:\n" .. problems_of(job))
  end
end

--- A composite action's steps get no secret, and its outputs read its steps.
local function test_an_action_is_held_as_a_job_is()
  local function problems(action: string): string
    return table.concat(action_problems("a", assert(Json.decode_object(action, READ)), synthetic_action), "\n")
  end
  assert(problems([=[{ inputs: { leg: {}, token: { default: "${{ github.token }}" } }, outputs: { a: { value: "${{ steps.one.outputs.a }}" } },
    runs: { steps: [ { id: "one", shell: "${{ inputs.leg }}", run: "${{ runner.temp }}" } ] } }]=]) == "")
  local got = problems([=[{ outputs: { a: { value: "${{ steps.gone.outputs.a }}" } },
    runs: { steps: [ { run: "${{ secrets.A }} ${{ needs.a.result }}", "if": "inputs.a" } ] } }]=])
  assert(got == "a step 1's if reads inputs.a: no such input is declared\n" ..
      "a step 1's run reads needs.a.result: GitHub does not give it there\n" ..
      "a step 1's run reads secrets.A: GitHub does not give it there\n" ..
      "a's outputs reads steps.gone.outputs.a: none has that id there", got)
end
