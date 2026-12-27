--- The workflows under .github/workflows/, and the local actions under
--- .github/actions/ (each an `action.yml`), every one written in YAML's
--- flow style: each opens with `{` after its leading comments, and keeps
--- to the subset that YAML and JSON5 read with `#` comments
--- (`cosmic.json`'s `hash_comments`) read alike, so the tree can read
--- what GitHub runs without a YAML parser. A step's script longer than a
--- line or two lives under .github/scripts/, where it reads as a script
--- rather than as one string of `\n`-joined lines; an action's is one
--- line. Each is also in [`internal.build.flow`]'s layout, which `cosmic fix`
--- writes.
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")
local flow = require("internal.build.flow")
local String = require("cosmic.string")
local Jobs = require("ci.jobs")
local TrainSuites = require("ci.train_suites")

--- The workflows and actions, and the programs and pins they name.
Test.policy{
  grants = {
    { path = ".github/", letters = "r" },
    { path = "bin/cosmic-bootstrap", letters = "r" },
    { path = "bin/zig.pin", letters = "r" },
    { path = "internal/build/vendor_libs.zig", letters = "r" },
    { path = "ci/cosmic-driver.pin", letters = "r" },
    { path = "ci", letters = "r" },
    { path = "ci/images", letters = "r" },
    -- mcp-conformance.yml's path filter names them.
    { path = "test/mcp_conformance", letters = "r" },
    { path = "cosmic/mcp", letters = "r" },
    { path = "cosmic/oauth.tl", letters = "r" },
  },
}

local DIR <const> = ".github/workflows"
local ACTIONS <const> = ".github/actions"
local READ <const>: Json.DecodeOptions = { json5 = true, hash_comments = true }

--- A step; `with` holds strings, booleans and numbers, so its values stay
--- `any`. internal/build/workflow_expressions_test.tl holds its names to the
--- action's inputs.
local record Step
  id?: string
  name?: string
  uses?: string
  run?: string
  shell?: string
  ["if"]?: string
  ["working-directory"]?: string
  ["continue-on-error"]?: boolean
  ["timeout-minutes"]?: integer
  env?: {string: string}
  with?: {string: any}
end
local record Strategy
  ["fail-fast"]?: any
  matrix?: {string: any}
end
local record Environment
  name: string
  deployment?: boolean
end
local record Job
  name?: string
  ["runs-on"]?: string
  needs?: any
  ["if"]?: string
  ["timeout-minutes"]?: integer
  env?: {string: string}
  outputs?: {string: string}
  permissions?: {string: string}
  defaults?: {string: {string: string}}
  ["continue-on-error"]?: boolean
  container?: any
  concurrency?: {string: any}
  environment?: Environment
  strategy?: Strategy
  steps: {Step}
end
local record Branches
  paths?: {string}
  ["paths-ignore"]?: {string}
  branches?: {string}
  tags?: {string}
  ["tags-ignore"]?: {string}
  types?: {string}
end
local record Workflow
  name: string
  ["on"]: {string: any}
  env?: {string: string}
  permissions?: {string: string}
  concurrency?: {string: any}
  defaults?: {string: {string: string}}
  jobs: {string: Job}
end
local record Runs
  using: string
  steps: {Step}
end
local record Action
  name: string
  description?: string
  inputs?: {string: any}
  outputs?: {string: {string: string}}
  runs: Runs
end
--- A trigger's filters, read from a trigger that holds more (`inputs`, `workflows`, `types`, `branches-ignore`).
local BRANCHES <const> = Shape.record_of("Branches")
local WORKFLOW <const> = Shape.record_of("Workflow"):strict()
local ACTION <const> = Shape.record_of("Action"):strict()
local STEP <const> = Shape.record_of("Step"):strict()

--- The `typed` record `text` holds, read once; a file of another shape, or
--- with a key no record names (each shape above is strict), fails, naming `path`.
local function read_as<T is Some>(typed: Shape.Typed<T>, path: string, text: string): T
  local record, err = typed:decode_into(text, READ)
  assert(record ~= nil, path .. ": " .. tostring(err))
  return record
end

--- Of `paths`, the ones in flow style, each with its text: a file whose
--- first line that is neither blank nor a comment opens with `{` or
--- `[` ([`flow.is_flow`]).
local function flow_files(paths: {string}): {string: string}
  local out: mut {string: string} = {}
  for _, path in ipairs(paths) do
    local text = (assert(Fs.read(path)))
    if flow.is_flow(text) then out[path] = text end
  end
  return out
end

--- The flow-style workflows: each file under DIR in flow style, with its
--- text.
local function flow_workflows(): {string: string}
  local paths: mut {string} = {}
  for _, name in ipairs((assert(Fs.list(DIR)))) do
    if name:match("%.ya?ml$") then paths[#paths + 1] = DIR .. "/" .. name end
  end
  return flow_files(paths)
end

--- Every local action's metadata file: each `action.yml` or
--- `action.yaml` under ACTIONS, at any depth.
local function action_paths(): {string}
  local paths: mut {string} = {}
  if not assert(Fs.status(ACTIONS)).is_dir then return paths end
  for _, relative in ipairs((assert(Fs.walk(ACTIONS)))) do
    local name = relative:match("[^/]+$")
    if name == "action.yml" or name == "action.yaml" then
      paths[#paths + 1] = ACTIONS .. "/" .. relative
    end
  end
  return paths
end

--- An App token a job mints names its permissions: with none, it carries
--- every one the installation has, in the hands of whatever the job runs.
local function test_an_app_token_names_its_permissions()
  local seen = 0
  for path, text in pairs(flow_workflows()) do
    local from = 1
    while true do
      local at = text:find("create-github-app-token@", from, true)
      if at == nil then break end
      local block = text:match("^[^\n]*\n%s*with:%s*(%b{})", at)
      assert(block ~= nil, path .. ": a create-github-app-token step with no `with` block")
      assert(block:find('"permission-', 1, true) ~= nil,
        path .. ": a create-github-app-token step names no permission-* input")
      seen = seen + 1
      from = at + 1
    end
  end
  assert(seen > 0, "no create-github-app-token step found")
end

--- A key no record names fails the file, in any record (a value typed
--- `any`, as `with` and `on` are, is not looked into), naming where: a
--- misspelled key (`timeout-minute`) would otherwise be dropped, and GitHub
--- fails the run or ignores it.
local function test_a_key_no_record_names_fails_the_file()
  local ok, err = pcall(read_as, WORKFLOW, "w.yml",
    '{ name: "w", on: { push: {} }, jobs: { j: { steps: [{ run: "true", "timeout-minute": 5 }] } } }')
  assert(not ok and tostring(err):find("w.yml: ", 1, true) ~= nil and
      tostring(err):find("timeout-minute", 1, true) ~= nil, tostring(err))
  local _ = read_as(WORKFLOW, "w.yml",
    '{ name: "w", on: { push: {} }, jobs: { j: { steps: [{ run: "true", "timeout-minutes": 5 }] } } }')
end

local function test_flow_workflows_keep_to_the_shared_subset()
  local count = 0
  for path, text in pairs(flow_workflows()) do
    count = count + 1
    local found = flow.problems(text)
    assert(#found == 0, path .. ": " .. table.concat(found, "; "))
    read_as(WORKFLOW, path, text)
  end
  assert(count > 0, "no workflow under " .. DIR .. " is in flow style")
end

--- Every workflow under DIR is in flow style, so none can drift back to
--- a block style the subset check never sees.
local function test_every_workflow_is_in_flow_style()
  local workflows = flow_workflows()
  for _, name in ipairs((assert(Fs.list(DIR)))) do
    local path = DIR .. "/" .. name
    assert(workflows[path] ~= nil, path .. " is not in flow style")
  end
end

--- Each local action keeps to the same subset, and is a composite
--- action whose `run` steps each name their shell -- a job's
--- `defaults.run` does not reach them -- and are one line: a longer
--- script lives under .github/scripts/.
local function test_flow_actions_keep_to_the_shared_subset()
  local actions = flow_files(action_paths())
  local count = 0
  for path, text in pairs(actions) do
    count = count + 1
    local found = flow.problems(text)
    assert(#found == 0, path .. ": " .. table.concat(found, "; "))
    local runs = read_as(ACTION, path, text).runs
    assert(runs.using == "composite", path .. ": not a composite action")
    assert(#runs.steps > 0, path .. ": no steps")
    for i, step in ipairs(runs.steps) do
      local run = step.run
      if run ~= nil then
        assert(not run:find("\n", 1, true),
          path .. ": step " .. tostring(i) .. "'s run is not one line: put it under .github/scripts/")
        assert(step.shell ~= nil, path .. ": step " .. tostring(i) .. " runs with no shell")
      end
    end
  end
  for _, path in ipairs(action_paths()) do
    assert(actions[path] ~= nil, path .. " is not in flow style")
  end
  assert(count > 0, "no action under " .. ACTIONS)
end

--- Each decoded flow-style workflow, by path.
local function decoded_workflows(): {string: Workflow}
  local out: mut {string: Workflow} = {}
  for path, text in pairs(flow_workflows()) do
    out[path] = read_as(WORKFLOW, path, text)
  end
  return out
end

local function ci_workflow(): Workflow
  return (assert(decoded_workflows()[DIR .. "/ci.yml"]))
end

local function step_with_id(steps: {Step}, id: string): Step, integer
  for i, step in ipairs(steps) do
    if step["id"] == id then return step, i end
  end
  error("no step has the id " .. id)
end

local function step_named(steps: {Step}, name: string, where?: string): Step, integer
  for i, step in ipairs(steps) do
    if step.name == name then return step, i end
  end
  error((where or "") .. "no step is named " .. name)
end

local function job_of(jobs: {string: Job}, name: string): Job
  return (assert(jobs[name], "no job " .. name))
end

--- ci.yml's leg jobs (platform, checked) share their setup,
--- their verdicts' restore and their teardown through these actions.
local LEG_JOBS <const> = { "platform", "checked" }
local LEG_SETUP <const> = "./.github/actions/leg-setup"
local LEG_VERDICTS <const> = "./.github/actions/leg-verdicts"
local LEG_TEARDOWN <const> = "./.github/actions/leg-teardown"

--- The local action in `dir` (`./.github/actions/<name>`).
local function local_action(dir: string): Action
  return read_as(ACTION, dir, (assert(Fs.read(dir .. "/action.yml"))))
end

local function with_of(step: Step): {string: any}
  return step.with or {}
end

--- Whether `workflow` starts on a trigger that runs a branch's code:
--- a pull request, a manual run (of any branch),
--- a push of a branch other than main, or a push of a tag.
local function runs_branch_code(workflow: Workflow): boolean
  local on = workflow["on"]
  if on["pull_request"] ~= nil or on["workflow_dispatch"] ~= nil then
    return true
  end
  local push = on["push"]
  if push == nil then return false end
  local filters = assert(BRANCHES:into(push))
  if filters.tags ~= nil or filters["tags-ignore"] ~= nil then return true end
  local branches = filters.branches
  return not (branches ~= nil and #branches == 1 and branches[1] == "main")
end

--- Whether `job` holds a token that writes: a permission at `write`,
--- the repository's default token (no permissions at either level), a
--- secret other than the run's own token (an App's key, which mints one), or
--- an App token it mints.
local function job_writes(workflow: Workflow, job: Job): boolean
  local named = job.permissions or workflow.permissions
  if named == nil then return true end
  for _, level in pairs(named) do
    if level == "write" then return true end
  end
  local text = assert(Json.encode_any(job))
  for secret in text:gmatch("secrets%.([%w_]+)") do
    if secret:lower() ~= "github_token" then return true end
  end
  return text:find("actions/create-github-app-token@", 1, true) ~= nil
end

--- The environment that holds the secrets of each job that reads any: one
--- that only main may use, set in the repository's settings. `train` holds
--- the App's key (APP_ID, APP_KEY), and `cloudflare` a token that changes
--- the sites and buckets of Will's account there.
local KEY_ENVIRONMENTS <const>: {string:string} = {
  [DIR .. "/train.yml train"] = "train",
  [DIR .. "/desktop.yml deploy"] = "cloudflare",
  [DIR .. "/js.yml publish"] = "cloudflare",
}

--- A job that reads a secret other than the run's own token takes it from
--- the environment only main may use, so a workflow pushed on a branch
--- reads no key. The train job, which mints the App's token, is one such
--- job, and records no deployment of its runs.
local function test_a_job_that_reads_a_secret_names_the_main_only_environment()
  local readers: mut {string:boolean} = {}
  for name, workflow in pairs(decoded_workflows()) do
    local whole = assert(Json.encode_any(workflow.env or {}))
    assert(not whole:find("secrets", 1, true), name .. " hands a secret to every job in its env")
    for job_name, job in pairs(workflow.jobs) do
      -- The whole job: its env, outputs and container take secrets as its steps do.
      local text = assert(Json.encode_any(job))
      assert(not text:find("secrets%s*%[") and not text:find("toJSON%(%s*secrets"),
        name .. " " .. job_name .. " reads secrets by index or whole: name each one as secrets.NAME")
      for secret in text:gmatch("secrets%.([%w_]+)") do
        if secret:lower() ~= "github_token" then
          local environment = job.environment
          local due = assert(KEY_ENVIRONMENTS[name .. " " .. job_name], name .. " " .. job_name .. " reads secrets." .. secret)
          assert(environment ~= nil and environment.name == due,
            name .. " " .. job_name .. " reads secrets." .. secret .. " outside the environment " .. due)
          readers[name .. " " .. job_name] = true
        end
      end
    end
  end
  for job in pairs(KEY_ENVIRONMENTS) do
    assert(readers[job] == true, job .. " reads no secret: its environment holds nothing used")
  end
  local train = assert(assert(decoded_workflows()[DIR .. "/train.yml"]).jobs["train"])
  local environment = assert(train.environment, "the train job names no environment")
  assert(environment.deployment == false, "the train job records a deployment every ten minutes")
end

--- The conditions that hold a job to main, each one of the `&&` terms at
--- the top of its `if`: not inside parentheses (`!(a && <it>)`), nor
--- where a top-level `||` could widen it; quoted text is skipped. GitHub
--- compares strings ignoring case, so MAIN_ONLY holds a branch named
--- Main too; `github.ref_protected`, true where a ruleset holds the ref,
--- holds it to main alone (the repository's branch rulesets take
--- ~DEFAULT_BRANCH, and no ruleset takes a tag).
local MAIN_ONLY <const> = "github.ref == 'refs/heads/main'"
local PROTECTED <const> = "github.ref_protected"
local MAIN_GUARD <const> = MAIN_ONLY .. " && " .. PROTECTED

local function held_to_main(condition?: string): boolean
  if condition == nil then return false end
  local text = condition:match("^%s*%${{%s*(.-)%s*}}%s*$") or condition
  local terms: mut {string} = {}
  local depth, from, quoted = 0, 1, false
  local i = 1
  while i <= #text do
    local c = text:sub(i, i)
    if c == "'" then
      quoted = not quoted
    elseif quoted then
      -- A parenthesis or an operator inside a string is no part of the expression.
    elseif c == "(" then
      depth = depth + 1
    elseif c == ")" then
      depth = depth - 1
    elseif depth == 0 and text:sub(i, i + 1) == "||" then
      return false
    elseif depth == 0 and text:sub(i, i + 1) == "&&" then
      terms[#terms + 1] = text:sub(from, i - 1)
      from = i + 2
      i = i + 1
    end
    i = i + 1
  end
  terms[#terms + 1] = text:sub(from)
  local main, protected = false, false
  for _, term in ipairs(terms) do
    local bare = term:gsub("%s+", "")
    main = main or bare == (MAIN_ONLY:gsub("%s+", ""))
    protected = protected or bare == PROTECTED
  end
  return main and protected
end

--- Only a top-level `&&` term holds a job to main.
local function test_held_to_main_reads_only_top_level_terms()
  assert(held_to_main(MAIN_GUARD))
  assert(held_to_main("${{ github.repository == 'o/r' && github.ref=='refs/heads/main' && github.ref_protected }}"))
  assert(held_to_main(MAIN_GUARD .. " && !cancelled() && needs.build.result != 'skipped'"))
  assert(not held_to_main(nil))
  assert(not held_to_main("!(always() && " .. MAIN_GUARD .. " && true)"))
  assert(not held_to_main("always() || " .. MAIN_GUARD))
  assert(not held_to_main("github.ref_name == 'main' && " .. PROTECTED))
  assert(held_to_main(MAIN_GUARD .. " && (inputs.a || inputs.b) && 'x)' != ''"))
  assert(not held_to_main("'(' != '' && " .. MAIN_GUARD .. " || always()"))
  -- Either alone is not enough: MAIN_ONLY holds a branch Main too, and
  -- a protected ref may be another than main.
  assert(not held_to_main(MAIN_ONLY))
  assert(not held_to_main(PROTECTED))
  assert(not held_to_main("(" .. MAIN_ONLY .. ") && " .. "!" .. PROTECTED))
end

--- What a step that names any of these takes is the branch's head, not
--- the commit the run is of.
local BRANCH_HEADS <const> = { "head.sha", "head_sha", "head_ref", "HEAD_REF", "pull_request.head", "refs/pull/",
  "gh pr checkout" }

--- A job that holds a token that writes, in a workflow a branch's code
--- reaches (a pull request, a train, a manual run of a branch, a
--- push of a branch or a tag), runs main's code, so the token never
--- meets a branch's. On a push or a manual run GitHub runs the branch's
--- own copy of the workflow, so this holds only for a branch that leaves
--- the workflow as it is. Each such job:
---
--- - is held to main by its `if` (`github.ref == 'refs/heads/main'`
---   and `github.ref_protected` as top-level `&&` terms), or, in a
---   workflow that runs on pull_request alone, checks out the base's
---   commit: unnamed, checkout takes the pull request's merge, which
---   holds the branch's code (D026);
--- - checks out no other repository, and no other commit than the run's
---   (`ref` unset or `github.sha`, which on main is main's), or the
---   base's on pull_request;
--- - names no branch head anywhere in a step (BRANCH_HEADS).
local function test_a_job_that_writes_runs_only_mains_code()
  local writers = 0
  for path, workflow in pairs(decoded_workflows()) do
    if runs_branch_code(workflow) then
      local on = workflow["on"]
      local pull_only = on["pull_request"] ~= nil and
        on["workflow_dispatch"] == nil and on["push"] == nil
      for name, job in pairs(workflow.jobs) do
        if job_writes(workflow, job) then
          writers = writers + 1
          local named = path .. ": job " .. name
          assert(held_to_main(job["if"]) or pull_only,
            named .. " holds a token that writes and runs on a branch's trigger: hold it to main with an `if` " ..
              "whose top-level `&&` terms include " .. MAIN_ONLY .. " and " .. PROTECTED)
          for _, step in ipairs(job.steps) do
            if (step.uses or ""):find("^actions/checkout@") ~= nil then
              local with = with_of(step)
              assert(with["repository"] == nil,
                named .. " holds a token that writes and checks out another repository")
              local ref = with["ref"]
              assert(if pull_only then ref == "${{ github.event.pull_request.base.sha }}"
                else ref == nil or ref == "${{ github.sha }}" end,
                named .. " holds a token that writes and checks out " .. tostring(ref) ..
                  ", not the run's commit (github.sha) or a pull request's base")
            end
            local text = assert(Json.encode_any(step))
            for _, head in ipairs(BRANCH_HEADS) do
              assert(text:find(head, 1, true) == nil,
                named .. " holds a token that writes and a step that names the branch's head (" .. head .. ")")
            end
          end
        end
      end
    end
  end
  assert(writers > 0, "no job that writes runs where a branch's code reaches; promote.yml's does")
end

--- ci-images.yml builds a branch's tree with a token that reads. Only its
--- main job, which builds nothing else, and the join of what it pushed write packages.
local function test_ci_images_builds_a_branch_without_a_token_that_writes()
  local workflow = assert(decoded_workflows()[DIR .. "/ci-images.yml"])
  local push = assert(BRANCHES:into(workflow["on"]["push"]))
  assert(push.branches == nil, "ci-images.yml's push filters by branches")
  -- The two jobs build the same images: neither's matrix nor build step drifts from the other's.
  local build, publish = assert(workflow.jobs["build"]), assert(workflow.jobs["publish"])
  assert(Json.encode_any(build.strategy) == Json.encode_any(publish.strategy),
    "ci-images.yml's build and publish build different matrices")
  local function image_build(job: Job): string
    for _, step in ipairs(job.steps) do
      if step.run == "cosmic-ci image-build" then
        return assert(Json.encode_any({ env = step.env, dir = step["working-directory"] }))
      end
    end
    error("a ci-images.yml job runs no cosmic-ci image-build")
  end
  assert(image_build(build) == image_build(publish), "ci-images.yml's build and publish build differently")
  for name, job in pairs(workflow.jobs) do
    local writes = false
    for _, level in pairs(job.permissions or {}) do
      if level == "write" then writes = true end
    end
    assert(not writes or name == "publish" or name == "join", "ci-images.yml's job " .. name .. " writes")
  end
end

--- The action a step uses, as `owner/repo[/path]` in lower case, with
--- its pin; nil for a local action, a container, or no `uses`.
local function pinned(step: Step): string?, string
  local uses = step.uses
  if uses == nil or uses:find("^%./") ~= nil or uses:find("^docker://") ~= nil then
    return nil, ""
  end
  local action, pin = uses:match("^([^@]+)@(.+)$")
  assert(action ~= nil and pin ~= nil, "a step uses " .. uses .. ", with no pin")
  return action:lower(), pin
end

--- Each action the workflows and local actions use is pinned to one
--- commit everywhere, so an old pin cannot hide in one file.
local function test_each_action_has_one_pin()
  local pins: mut {string: string} = {}
  local where: mut {string: string} = {}
  local seen = 0
  local function take(path: string, steps: {Step})
    for _, step in ipairs(steps) do
      local action, pin = pinned(step)
      if action ~= nil then
        seen = seen + 1
        local earlier = pins[action]
        assert(earlier == nil or earlier == pin, path .. " pins " .. action .. " at " .. pin .. ", but " ..
            tostring(where[action]) .. " at " .. tostring(earlier) .. ": use one pin")
        pins[action] = pin
        where[action] = where[action] or path
      end
    end
  end
  for path, workflow in pairs(decoded_workflows()) do
    for _, job in pairs(workflow.jobs) do
      take(path, job.steps)
    end
  end
  for _, path in ipairs(action_paths()) do
    take(path, read_as(ACTION, path, (assert(Fs.read(path)))).runs.steps)
  end
  assert(seen > 0 and pins["actions/checkout"] ~= nil, "no pinned action was found")
end

--- The string input `key` of `step`'s `with`; a step that has none fails.
local function param(step: Step, key: string): string
  local value = with_of(step)[key]
  assert(value is string, "step " .. tostring(step.name or step.uses) .. " has no input " .. key)
  return value
end

local function map_of(map: {string: string}?): {string: string}
  return map or {}
end

--- How a job takes its matrix from ci/jobs.tl, by the kinds of run
--- [`Jobs.platform`] names: the platform job, which spells a pull request's
--- (`pr`), and the checked job. Where the output is lost, `fromJSON` fails the
--- run: no other list stands in for it.
local PLATFORM_CHOICE <const> = "^%${{ fromJSON%(github%.event_name == 'pull_request' && '(%[[^']-%])' || needs%.jobs%.outputs%.platform%) }}$"
local CHECKED_CHOICE <const> = "${{ fromJSON(needs.jobs.outputs.checked) }}"

--- What every run but a pull request's runs: a train, main's
--- push, the scheduled and a manual run.
local PR_SKIPS <const> = "github.event_name != 'pull_request'"
--- The runs of whole legs: the scheduled and a manual run.
local FULL_RUNS <const> = "github.event_name == 'schedule' || github.event_name == 'workflow_dispatch'"
--- A train's push: ci.yml's `push` names main and train/** alone.
local ON_TRAIN <const> = "github.event_name == 'push' && github.ref != 'refs/heads/main'"
--- How a job that restores a cache starts: only where the run's jobs are
--- chosen and, on a train, the check of its ref passed (`jobs`).
local REF_CHECKED <const> = "!cancelled() && (github.event_name == 'pull_request' || needs.jobs.result == 'success')"
--- The parts of a leg ([`expand`]'s `part`) a step runs in: a whole leg
--- (`all`) runs every part; a pull request and a train run some, each a job.
local SUITE_PART <const> = "(matrix.part == 'all' || matrix.part == 'suite')"
--- Assemble and the regressions.
local PRODUCT_PART <const> = "(matrix.part == 'all' || matrix.part == 'product')"
local CHECK_PART <const> = "(matrix.part == 'all' || matrix.part == 'check')"
--- What follows a leg's native suite on its host, which every run but a
--- pull request's runs, on a train in its `suite` job. The native suite
--- and the darwin suite run on a pull request too ([`SUITE_PART`] alone).
local SUITE_RUNS <const> = PR_SKIPS .. " && " .. SUITE_PART
--- The portable suite, the attestation and the product, which only a whole leg runs.
local WHOLE_LEG <const> = "matrix.part == 'all'"

local function strings_of(value: any, what: string): {string}
  local list, err = Shape.into(value, Shape.list(Shape.string))
  return (assert(list, what .. ": " .. tostring(err)))
end

local function object_of(value: any, what: string): {string: any}
  local map, err = Shape.into(value, Shape.map(Shape.any))
  return (assert(map, what .. ": " .. tostring(err)))
end

local function needs_of(job: Job): {string}
  local needs = job.needs
  if needs == nil then return {} end
  if needs is string then return { needs } end
  return strings_of(needs, "needs")
end

--- `map`'s values as text: a string as it is, any other value as `json:` and
--- its JSON, so a boolean never equals the string that spells it.
local function texts_of(map: {string: any}): {string: string}
  local out: mut {string: string} = {}
  for k, v in pairs(map) do
    out[k] = if v is string then v else "json:" .. assert(Json.encode_any(v)) end
  end
  return out
end

--- The command that names a run only where its commit is in main's
--- history: a job that runs it is a gate.
local GATE <const> = "cosmic-ci prerelease-next"

local function runs_a_gate(steps: {Step}): boolean
  for _, step in ipairs(steps) do
    if step.run == GATE then return true end
  end
  return false
end

--- A job that holds a token that writes, in a workflow a workflow_run
--- starts, runs main's copy of the workflow in main's context, but the
--- run it follows may be of any ref: a run of a tag or a branch named
--- main shows `head_branch` main too, and GitHub compares strings
--- ignoring case. So each such job runs main's own code, and takes the
--- run's head as data:
---
--- - it checks out no other repository, and the run's commit (`ref`
---   unset or `github.sha`, main's), or a commit a gate job it needs
---   wrote out (`needs.<gate>.outputs.*`), a gate being a job that runs
---   GATE (ci/prerelease_next.tl);
--- - a step names the run's head (`workflow_run.head_*`) only in its
---   env, as data main's code reads.
local function test_a_workflow_run_job_that_writes_holds_the_runs_head_to_main()
  local writers = 0
  for path, workflow in pairs(decoded_workflows()) do
    if workflow["on"]["workflow_run"] ~= nil then
      for name, job in pairs(workflow.jobs) do
        if job_writes(workflow, job) then
          writers = writers + 1
          local named = path .. ": job " .. name
          local gated_by: mut {string:boolean} = {}
          for _, need in ipairs(needs_of(job)) do
            local needed = workflow.jobs[need]
            if needed ~= nil and runs_a_gate(needed.steps) then gated_by[need] = true end
          end
          for _, step in ipairs(job.steps) do
            if (step.uses or ""):find("^actions/checkout@") ~= nil then
              local with = with_of(step)
              assert(with["repository"] == nil, named .. " holds a token that writes and checks out another repository")
              local ref = with["ref"]
              local gate = if ref is string then ref:match("^%${{ needs%.([%w_-]+)%.outputs%.[%w_]+ }}$") else nil end
              assert(ref == nil or ref == "${{ github.sha }}" or (gate ~= nil and gated_by[gate] == true),
                named .. " holds a token that writes on workflow_run and checks out " .. tostring(ref) ..
                  ", not main's commit (github.sha) or one a gate job it needs wrote out")
            end
            local outside: Step = { uses = step.uses, run = step.run, with = step.with, ["if"] = step["if"] }
            local text = assert(Json.encode_any(outside))
            assert(text:find("workflow_run.head_", 1, true) == nil,
              named .. " holds a token that writes and names the triggering run's head outside a step's env")
          end
        end
      end
    end
  end
  assert(writers > 0, "no job that writes runs on workflow_run; prerelease.yml's do")
end

--- A matrix's `include` or `exclude` entries, each value as its text.
local function entries_of(value: any): {{string: string}}
  if value == nil then return {} end
  local list, err = Shape.into(value, Shape.list(Shape.map(Shape.any)))
  local out: mut {{string: string}} = {}
  for _, entry in ipairs((assert(list, "a matrix entry: " .. tostring(err)))) do
    out[#out + 1] = texts_of(entry)
  end
  return out
end

--- ci-images.yml's `join` tags what main's `publish` pushed, once all of
--- it is there, and names each image and architecture that was built. Both
--- run on main alone and only where all before them passed, and tag a
--- weekly fresh build apart from a push's (ci/images.tl's `tag`).
local function test_ci_images_joins_every_image_it_pushed()
  local workflow = assert(decoded_workflows()[DIR .. "/ci-images.yml"])
  local publish, join = assert(workflow.jobs["publish"]), assert(workflow.jobs["join"])
  local on_main <const> = "github.repository == 'cosmic-lua/cosmic' && github.ref == 'refs/heads/main' && github.ref_protected"
  assert(join.needs == "publish" and join["if"] == on_main and publish["if"] == on_main,
    "ci-images.yml's join runs other than after publish passed, on main")
  assert(publish["continue-on-error"] == nil, "ci-images.yml joins what publish failed to push")
  local variant = "${{ (github.event_name == 'schedule' || inputs.fresh) && format('fresh-{0}', github.run_id) || '' }}"
  assert(map_of(workflow.env)["VARIANT"] == variant, "ci-images.yml's fresh builds are tagged otherwise")
  local ran: mut {string} = {}
  for _, step in ipairs(join.steps) do
    if step.run ~= nil then ran[#ran + 1] = step.run end
    assert(map_of(step.env)["VARIANT"] == nil, "ci-images.yml's join sets a tag of its own")
  end
  assert(table.concat(ran, "|") == "cosmic-ci image-publish", table.concat(ran, "|"))
  local pushed: mut {string: string} = {}
  for _, entry in ipairs(entries_of(assert(publish.strategy).matrix!["include"])) do
    local image, arch = assert(entry["image"]), assert(entry["arch"])
    local before = pushed[image]
    pushed[image] = if before == nil then arch else before .. " " .. arch end
  end
  assert(next(pushed) ~= nil, "ci-images.yml pushes no image")
  for _, entry in ipairs(entries_of(assert(join.strategy).matrix!["include"])) do
    local image = assert(entry["image"])
    assert(pushed[image] == entry["arches"], "ci-images.yml joins other than what it pushed of " .. image)
    pushed[image] = nil
  end
  assert(next(pushed) == nil, "ci-images.yml does not join every image it pushes")
end

--- A matrix's combinations on a run of `kind` ([`Jobs.platform`]), each the values it gets, as GitHub's docs
--- ("Expanding or adding matrix configurations") expand them: every
--- combination of the dimensions, less each one an `exclude` entry matches (every
--- dimension it names holds the value it gives, a partial match), then
--- each `include` entry added to every one of those
--- original combinations whose dimensions it does not contradict,
--- overwriting what an earlier entry added, or, where it contradicts
--- all of them, a combination of its own, which no later entry is
--- added to. With no dimension, each entry is a combination. An
--- `include` that is an expression ([`PLATFORM_CHOICE`], [`CHECKED_CHOICE`])
--- is the list `kind` takes.
local function expand(matrix: {string: Json.Value}, kind: string): {{string: string}}
  local dims: mut {string} = {}
  for key in pairs(matrix) do
    if key ~= "include" and key ~= "exclude" then dims[#dims + 1] = key end
  end
  table.sort(dims)
  local combos: mut {{string: string}} = {}
  if #dims > 0 then combos = { {} } end
  for _, dim in ipairs(dims) do
    local value = matrix[dim]
    local next_combos: mut {{string: string}} = {}
    for _, combo in ipairs(combos) do
      for _, v in ipairs(strings_of(value, "matrix " .. dim)) do
        local c: mut {string: string} = {}
        for k, x in pairs(combo) do
          c[k] = x
        end
        c[dim] = v
        next_combos[#next_combos + 1] = c
      end
    end
    combos = next_combos
  end
  -- GitHub's docs: "All include combinations are processed after
  -- exclude", so an entry never takes back an excluded combination,
  -- and an exclusion holds back none an entry creates.
  local kept: mut {{string: string}} = {}
  for _, combo in ipairs(combos) do
    local excluded = false
    for _, entry in ipairs(entries_of(matrix["exclude"])) do
      local matches = true
      for k, v in pairs(entry) do
        assert(combo[k] ~= nil or matrix[k] ~= nil, "an exclusion names no dimension: " .. k)
        if combo[k] ~= v then matches = false end
      end
      if matches then excluded = true end
    end
    if not excluded then kept[#kept + 1] = combo end
  end
  combos = kept
  -- An original combination's dimensions are never overwritten, so
  -- each still holds its own.
  local created: mut {{string: string}} = {}
  local include: Json.Value? = matrix["include"]
  if include is string then
    local pr = include:match(PLATFORM_CHOICE)
    assert(pr ~= nil or include == CHECKED_CHOICE, "the include is chosen other than by the kind of run: " .. include)
    local chosen = if pr == nil and kind == "full" then TrainSuites.unshared() elseif pr == nil then TrainSuites.matrix(0, true)
      elseif kind == "pr" then pr else Jobs.platform(kind) end
    local chosen_include, include_trouble = Json.decode(chosen)
    assert(chosen_include ~= nil, include_trouble)
    include = chosen_include
  end
  for _, entry in ipairs(entries_of(include)) do
    local added = false
    for _, combo in ipairs(combos) do
      local fits = true
      for _, dim in ipairs(dims) do
        if entry[dim] ~= nil and entry[dim] ~= combo[dim] then fits = false end
      end
      if fits then
        added = true
        for k, v in pairs(entry) do
          combo[k] = v -- checked: view_written
        end
      end
    end
    if not added then
      local c: mut {string: string} = {}
      for k, v in pairs(entry) do
        c[k] = v
      end
      created[#created + 1] = c
    end
  end
  for _, c in ipairs(created) do
    combos[#combos + 1] = c
  end
  return combos
end

--- A job's matrix legs on a run of `kind`, as [`expand`] gives them.
local function legs_of(job: Job, kind: string): {{string: string}}
  return expand(assert(Json.to_object(assert(assert(job.strategy).matrix))), kind)
end

--- [`expand`] gives the combinations GitHub's docs give for their
--- example of `include`: an entry that fits no original combination
--- is one of its own, which a later entry does not extend.
local function test_a_matrix_expands_as_githubs_docs_say()
  local got = expand(assert(Json.decode_object([=[{
    "fruit": ["apple", "pear"], "animal": ["cat", "dog"],
    "include": [
      { "color": "green" }, { "color": "pink", "animal": "cat" }, { "fruit": "apple", "shape": "circle" },
      { "fruit": "banana" }, { "fruit": "banana", "animal": "cat" } ] }]=])), "full")
  local lines: mut {string} = {}
  for _, combo in ipairs(got) do
    local parts: mut {string} = {}
    for k, v in pairs(combo) do
      parts[#parts + 1] = k .. "=" .. v
    end
    table.sort(parts)
    lines[#lines + 1] = table.concat(parts, ",")
  end
  table.sort(lines)
  assert(table.concat(lines, " ") == table.concat({
    "animal=cat,color=pink,fruit=apple,shape=circle",
    "animal=cat,color=pink,fruit=pear",
    "animal=cat,fruit=banana",
    "animal=dog,color=green,fruit=apple,shape=circle",
    "animal=dog,color=green,fruit=pear",
    "fruit=banana",
  }, " "), "the docs' example expands to " .. table.concat(lines, " "))
end

--- The platform legs by name, on a run of `kind`.
local function platform_legs(kind: string): {string: {string: string}}
  local ci = ci_workflow()
  local out: mut {string: {string: string}} = {}
  for _, leg in ipairs(legs_of(assert(ci.jobs["platform"]), kind)) do
    local name = assert(leg["name"])
    assert(out[name] == nil, "two legs named " .. name)
    out[name] = leg
  end
  return out
end

--- The names of `legs`, sorted, as one line.
local function names_of(legs: {string: {string: string}}): string
  local out: mut {string} = {}
  for name in pairs(legs) do
    out[#out + 1] = name
  end
  table.sort(out)
  return table.concat(out, " ")
end

--- The path and branch filters of each trigger in `on`; `schedule` takes none.
local function filters_of(on: {string: any}): {string: Branches}
  local out: mut {string: Branches} = {}
  for trigger, raw in pairs(on) do
    if not Json.is_array(raw) then
      local spec, err = BRANCHES:into(raw)
      out[trigger] = assert(spec, trigger .. ": " .. tostring(err))
    end
  end
  return out
end

--- A workflow runs only when a path its filters name changes, so a
--- path that no longer exists is a check that silently stops running,
--- or one that never stops: every trigger's `paths` and `paths-ignore`
--- must name what exists.
local function test_each_path_filter_names_what_exists()
  local count = 0
  for path, workflow in pairs(decoded_workflows()) do
    for trigger, spec in pairs(filters_of(workflow["on"])) do
      for _, field in ipairs({ "paths", "paths-ignore" }) do
        local entries = if field == "paths" then spec.paths else spec["paths-ignore"] end
        local where = path .. "'s " .. trigger .. "." .. field
        assert(entries == nil or #entries > 0, where .. " is empty")
        for _, entry in ipairs(entries or {}) do
          count = count + 1
          -- A `!` excludes what it names, which must exist all the same.
          local fixed = entry:gsub("^!", ""):gsub("/%*%*$", "")
          -- internal/build/ci_tree_test.tl, which reads the whole tree, holds those of these three to it.
          if path ~= DIR .. "/macos.yml" and path ~= DIR .. "/desktop.yml" and path ~= DIR .. "/js.yml" then
            assert(not fixed:find("*", 1, true), where .. ": " .. entry .. ": only a trailing /** is checked")
            assert(assert(Fs.status(fixed)).exists, entry .. " is in " .. where .. ", and does not exist")
          end
        end
      end
    end
  end
  assert(count > 0, "no workflow has a path filter")
end

local SCRIPTS <const> = ".github/scripts"

--- `path` with its `.` and `..` segments resolved. One that climbs out
--- of the checkout's root raises: a step that starts somewhere other
--- than its author thought -- a composite action's step, which takes no
--- job's `working-directory` -- would otherwise find a script there all
--- the same.
local function normal(path: string): string
  local parts: mut {string} = {}
  for part in path:gmatch("[^/]+") do
    if part == ".." then
      if #parts == 0 then error(path .. " climbs out of the checkout", 0) end
      table.remove(parts)
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return table.concat(parts, "/")
end

--- The directory under the checkout a step's `run` starts in: the
--- step's own `working-directory`, else each of `holders`' default in
--- turn (a job's `defaults`, then its workflow's; a composite action's
--- steps take none), else the checkout's root.
local function directory(step: Step, holders: {{string: string}}): string
  if step["working-directory"] ~= nil then return assert(step["working-directory"]) end
  for _, holder in ipairs(holders) do
    if holder["working-directory"] ~= nil then return assert(holder["working-directory"]) end
  end
  return "."
end

--- The defaults for `run` steps of `job`, then of its `workflow`.
local function run_defaults(job: Job, workflow: Workflow): {{string: string}}
  local out: mut {{string: string}} = {}
  for _, defaults in ipairs({ job.defaults or {}, workflow.defaults or {} }) do
    if defaults["run"] ~= nil then out[#out + 1] = assert(defaults["run"]) end
  end
  return out
end

--- What an `actions/checkout` step brings in: nil for the whole tree,
--- else the paths its `sparse-checkout` names, without their slashes at
--- either end. A `${{ env.NAME }}` value is read from `env`, the job's
--- variables over the workflow's; a name neither sets fails.
local function checked_out(step: Step, env: {string: string}): {string}?
  local given = with_of(step)["sparse-checkout"]
  if not given is string then return nil end
  local sparse: string = given
  local named = sparse:match("^%${{%s*env%.([%w_]+)%s*}}$")
  if named ~= nil then
    local value = env[named]
    assert(value ~= nil, "a checkout's sparse-checkout names env." .. named .. ", which no job or workflow sets")
    sparse = value
  end
  local paths: mut {string} = {}
  for line in sparse:gmatch("[^\n]+") do
    paths[#paths + 1] = (line:gsub("^%s*/?", ""):gsub("/?%s*$", ""))
  end
  return paths
end

--- Whether a checkout of `sparse` (nil for the whole tree) holds `path`:
--- it is, or lies under, a path `sparse` names.
local function holds(sparse: {string}?, path: string): boolean
  if sparse == nil then return true end
  for _, prefix in ipairs(sparse) do
    if path == prefix or String.starts_with(path, prefix .. "/") then return true end
  end
  return false
end

--- What `script`, which holds `text`, says it and what it starts read of
--- the checkout: the paths of its `# reads:` lines, each a file or
--- directory there is. A script a job runs from a sparse checkout must
--- name some, since the job would otherwise find a file it lacks missing
--- only when it runs.
local function reads_of(script: string, text: string): {string}
  local paths: mut {string} = {}
  for line in ("\n" .. text):gmatch("\n# reads:([^\n]*)") do
    for path in line:gmatch("%S+") do
      local named = normal(path)
      assert(assert(Fs.status(named)).exists, script .. " says it reads " .. path .. ", which is not there")
      paths[#paths + 1] = named
    end
  end
  assert(#paths > 0, script .. " runs from a sparse checkout and its `# reads:` lines name nothing: " ..
      "name there each path of the checkout that it reads, or the script itself where it reads no other")
  return paths
end

--- The metadata file of the local action in `dir`, its `action.yml` or
--- `action.yaml`, or nil when it has neither.
local function action_file(dir: string): string?
  for _, name in ipairs({ "action.yml", "action.yaml" }) do
    local st, _ = Fs.stat(dir .. "/" .. name)
    if st ~= nil and st.kind == "file" then return dir .. "/" .. name end
  end
  return nil
end

--- What a job's steps have checked out so far, and what they ran.
local record Walk
  mut checkout: boolean
  mut sparse?: {string}
  --- The variables a step's expressions read: the job's over the workflow's.
  mut env: {string: string}
  scripts: mut {string}
  actions: mut {string: boolean}
end

--- Checks `steps` in order against what `walk` has checked out, as
--- `where` (a job, or an action a job uses) runs them, their `run`
--- starting where `directory` says with `holders` for defaults.
--- A `uses: ./...` step runs a local action from the checkout, so it
--- needs a checkout before it that holds the action's directory, and
--- its own steps are walked in turn, their scripts held to the same
--- checkout.
local function walk_steps(where: string, steps: {Step}, holders: {{string: string}}, walk: Walk)
  for _, step in ipairs(steps) do
    local uses = step.uses
    if uses is string and uses:match("^actions/checkout@") ~= nil then
      walk.checkout, walk.sparse = true, checked_out(step, walk.env)
    elseif uses is string and uses:match("^%./") ~= nil then
      local dir = normal(uses)
      assert(walk.checkout, where .. " uses " .. dir .. " before any checkout")
      assert(holds(walk.sparse, dir), where .. "'s sparse checkout does not hold " .. dir ..
          ", the action a step uses")
      local file = action_file(dir)
      assert(file ~= nil, where .. " uses " .. dir .. ", which holds no action.yml")
      walk.actions[dir] = true
      walk_steps(where .. " (through " .. dir .. ")", read_as(ACTION, file, (assert(Fs.read(file)))).runs.steps, {}, walk)
    end
    local run = step.run
    local sparse = walk.sparse
    if run is string and walk.checkout and sparse ~= nil then
      -- A `run` step starts in its working directory, so a sparse
      -- checkout must hold it: be it, or lie under or over a path it
      -- names.
      local here = normal(directory(step, holders))
      if here ~= "" then
        local present = false
        for _, prefix in ipairs(sparse) do
          if here == prefix or String.starts_with(here, prefix .. "/") or
              String.starts_with(prefix, here .. "/") then
            present = true
          end
        end
        assert(present, where .. "'s sparse checkout does not hold " .. here .. ", where a step runs")
      end
    end
    -- What `text` names under SCRIPTS, from `base` (a `run` starts in its
    -- step's working directory; the files a `hashFiles` hashes lie
    -- under the checkout's root wherever the step starts).
    local function scripts_in(text: string, base: string, runs: boolean)
      for named in text:gmatch("[%w_./%-]*%.github/scripts/[%w_./%-]+") do
        local script = normal(base .. "/" .. named)
        assert(walk.checkout, where .. " runs " .. script .. " before any checkout")
        assert(holds(walk.sparse, script), where .. "'s sparse checkout does not hold " .. script)
        if runs and walk.sparse ~= nil then
          for _, path in ipairs(reads_of(script, (assert(Fs.read(script))))) do
            assert(holds(walk.sparse, path), where .. "'s sparse checkout does not hold " .. path .. ", which " ..
                script .. " reads")
          end
        end
        walk.scripts[#walk.scripts + 1] = script
      end
    end
    local texts: mut {string} = {}
    if run is string then texts[#texts + 1] = run end
    for _, value in pairs(map_of(step.env)) do
      texts[#texts + 1] = value
    end
    for _, text in ipairs(texts) do
      local hashed: mut {string} = {}
      local rest = text:gsub("hashFiles%b()", function(call: string): string
        hashed[#hashed + 1] = call
        return ""
      end)
      -- Only a `run` runs what it names; an `env` value names what it hashes.
      if text == run then scripts_in(rest, directory(step, holders), true) end
      for _, call in ipairs(hashed) do
        scripts_in(call, ".", false)
      end
    end
  end
end

--- Every script under SCRIPTS a step of `workflow` runs, as the path from
--- the checkout's root its `run` resolves to from where it starts, and
--- every local action a step uses, by its directory. A job that runs
--- either must check out a tree holding it first: it comes from the
--- checkout, and a job that runs only on main would otherwise find it
--- missing only there. A sparse checkout must also hold the directory
--- each `run` step starts in, and what each script it runs says it reads
--- ([`reads_of`]). An action's own steps count as the job's.
local function scripts_run(path: string, workflow: Workflow): {string}, {string: boolean}
  local walk: Walk = { checkout = false, scripts = {}, actions = {}, env = {} }
  for name, job in pairs(workflow.jobs) do
    local env: mut {string: string} = {}
    for _, given in ipairs({ workflow.env or {}, job.env or {} }) do
      for key, value in pairs(given) do
        env[key] = value
      end
    end
    walk.checkout, walk.sparse, walk.env = false, nil, env
    walk_steps(path .. ": job " .. name, job.steps, run_defaults(job, workflow), walk)
  end
  return walk.scripts, walk.actions
end

--- The scripts the workflows run are the ones under SCRIPTS: each one a
--- step names is a file there, found from where the step starts, and
--- each file there is one some step or its script names. So are the local actions
--- under ACTIONS: each is one some workflow uses.
local function test_the_workflows_run_the_scripts_there_are()
  local named: mut {string: boolean} = {}
  local used: mut {string: boolean} = {}
  for path, workflow in pairs(decoded_workflows()) do
    local scripts, actions = scripts_run(path, workflow)
    for _, script in ipairs(scripts) do
      named[script] = true
      local st, _ = Fs.stat(script)
      assert(st ~= nil and st.kind == "file", path .. " runs " .. script .. ", which is no file")
    end
    for dir in pairs(actions) do
      used[dir] = true
    end
  end
  -- A wrapper may compile or run another file here. Follow its literal
  -- checkout-root names as dependencies, including files that no step
  -- names directly; dynamic script dependencies still need a declaration.
  local pending: mut {string} = {}
  for script in pairs(named) do
    pending[#pending + 1] = script
  end
  local at = 1
  while at <= #pending do
    local script = pending[at]
    at = at + 1
    local text = assert(Fs.read(assert(script)))
    for reference in text:gmatch("%.github/scripts/[%w_./%-]+") do
      local dependency = normal(reference)
      local st, _ = Fs.stat(dependency)
      assert(st ~= nil and st.kind == "file", assert(script) .. " names " .. dependency .. ", which is no file")
      if named[dependency] ~= true then
        named[dependency] = true
        pending[#pending + 1] = dependency
      end
    end
  end
  for _, name in ipairs((assert(Fs.list(SCRIPTS)))) do
    local script = SCRIPTS .. "/" .. name
    assert(named[script] == true, script .. " is named by no workflow or its scripts")
  end
  for _, file in ipairs(action_paths()) do
    local dir = file:match("^(.*)/[^/]+$")
    assert(used[assert(dir)] == true, assert(dir) .. " is used by no workflow")
  end
end

--- What [`scripts_run`] refuses in a workflow of one job with `steps`,
--- or "" when it takes it.
local function refusal(steps: {Step}, env?: {string: string}): string
  local ok, err = pcall(scripts_run, "w.yml", read_as(WORKFLOW, "w.yml",
    '{"name":"w","on":{},"env":' .. assert(Json.encode_any(env or { KEPT = "" })) ..
      ',"jobs":{"j":{"steps":' .. assert(Json.encode_any(steps)) .. '}}}'))
  if ok then return "" end
  return tostring(err)
end

local CHECKOUT <const> = "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1"
local DRIVER <const> = "./.github/actions/cosmic-driver"

local function test_a_local_action_needs_a_checkout_before_it()
  local got = refusal({ { uses = DRIVER }, { uses = CHECKOUT } })
  assert(got:find("job j uses .github/actions/cosmic-driver before any checkout", 1, true), got)
  assert(refusal({ { uses = CHECKOUT }, { uses = DRIVER } }) == "")
end

--- Every job that checks out only what the pinned CI driver needs (a
--- sparse checkout holding .github/scripts/cosmic-driver.sh) checks out
--- the same paths, in whichever workflow: GitHub shares no value between
--- workflows, so each keeps its own copy, and a file the driver comes to
--- need is added to all of them or the jobs that lack it fail on main.
local function test_every_driver_only_checkout_holds_the_same_paths()
  local first, first_where: string?, string = nil, ""
  local count = 0
  for path, workflow in pairs(decoded_workflows()) do
    for name, job in pairs(workflow.jobs) do
      local env: mut {string: string} = {}
      for _, given in ipairs({ workflow.env or {}, job.env or {} }) do
        for key, value in pairs(given) do
          env[key] = value
        end
      end
      for _, step in ipairs(job.steps) do
        local uses = step.uses
        local paths = if uses is string and uses:match("^actions/checkout@") ~= nil then checked_out(step, env) else nil end
        if paths ~= nil and holds(paths, ".github/scripts/cosmic-driver.sh") then
          local sorted: mut {string} = {}
          for _, p in ipairs(paths) do
            sorted[#sorted + 1] = p
          end
          table.sort(sorted)
          local key = table.concat(sorted, "\n")
          local where = path .. " job " .. name
          count = count + 1
          if first == nil then
            first, first_where = key, where
          else
            assert(key == first, where .. " checks out\n" .. key .. "\nfor the driver, " .. first_where .. "\n" .. first)
          end
        end
      end
    end
  end
  assert(count >= 3, "only " .. tostring(count) .. " driver-only checkouts")
end

local function test_a_sparse_checkout_holds_the_local_actions_a_job_uses()
  local function sparse(paths: string): Step
    return read_as(STEP, "a checkout", '{"uses":"' .. CHECKOUT .. '","with":{"sparse-checkout":' ..
        assert(Json.encode(paths)) .. '}}')
  end
  local got = refusal({ sparse("/ci/\n/bin/cosmic-bootstrap\n/.github/scripts/cosmic-driver.sh\n"), { uses = DRIVER } })
  assert(got:find("job j's sparse checkout does not hold .github/actions/cosmic-driver, the action", 1, true), got)
  -- The action's own steps are the job's: the script it runs must be
  -- there too, and the directory it starts in.
  got = refusal({ sparse("/ci/\n/.github/actions/cosmic-driver/\n"), { uses = DRIVER } })
  assert(got:find("(through .github/actions/cosmic-driver)'s sparse checkout does not hold " ..
      ".github/scripts/cosmic-driver.sh", 1, true), got)
  got = refusal({ sparse("/.github/\n"), { uses = DRIVER } })
  assert(got:find("does not hold ci, where a step runs", 1, true), got)
  -- So must what the script says it reads.
  got = refusal({ sparse("/ci/\n/.github/scripts/cosmic-driver.sh\n/.github/actions/cosmic-driver/\n"), { uses = DRIVER } })
  assert(got:find("does not hold bin/cosmic-bootstrap, which .github/scripts/cosmic-driver.sh reads", 1, true), got)
  -- One that does not say is refused, in a sparse checkout alone.
  local silent = { run = "sh .github/scripts/root-tests.sh" }
  got = refusal({ sparse("/.github/\n"), silent })
  assert(got:find(".github/scripts/root-tests.sh runs from a sparse checkout and its `# reads:` lines name nothing", 1, true), got)
  assert(refusal({ { uses = CHECKOUT }, silent }) == "")
  assert(refusal({ sparse("/.github/\n"), { env = { KEY = "${{ hashFiles('.github/scripts/root-tests.sh') }}" } } }) == "")
  -- A list in the workflow's env is read as one in the step.
  local whole = "/ci/\n/bin/cosmic-bootstrap\n/.github/scripts/cosmic-driver.sh\n/.github/actions/cosmic-driver/\n"
  assert(refusal({ sparse(whole), { uses = DRIVER } }) == "")
  assert(refusal({ sparse("${{ env.FILES }}"), { uses = DRIVER } }, { FILES = whole }) == "")
  got = refusal({ sparse("${{ env.FILES }}"), { uses = DRIVER } }, { FILES = "/ci/\n" })
  assert(got:find("job j's sparse checkout does not hold .github/actions/cosmic-driver", 1, true), got)
  got = refusal({ sparse("${{ env.ELSEWHERE }}"), { uses = DRIVER } }, { FILES = whole })
  assert(got:find("names env.ELSEWHERE, which no job or workflow sets", 1, true), got)
end

--- Every `# reads:` line counts, and each path of one is there.
local function test_a_scripts_reads_are_paths_there_are()
  local got = reads_of("a.sh", "# reads: ci/ ./bin/zig.pin\nset -eu\n# reads: bin/cosmic-bootstrap\n")
  assert(table.concat(got, ",") == "ci,bin/zig.pin,bin/cosmic-bootstrap", table.concat(got, ","))
  local ok, err = pcall(reads_of, "a.sh", "# reads: ci/gone.pin\n")
  assert(not ok and tostring(err):find("a.sh says it reads ci/gone.pin, which is not there", 1, true) ~= nil, tostring(err))
end

--- A job whose `run` steps default to a shell of their own -- one that
--- drops to an unprivileged user -- passes that shell to each local
--- action it uses that takes one, since `defaults.run` does not reach a
--- composite action's steps: its bootstrap would otherwise run as root.
--- Such a job runs no job container, where an action would restore as
--- root what its steps then could not write: it starts its container in
--- a step (leg-setup), as ci.yml's Linux legs and fuzz.yml do, and its
--- actions restore on the host as that user's uid.
local function test_a_job_passes_its_shell_to_its_actions()
  local count = 0
  for path, workflow in pairs(decoded_workflows()) do
    for name, job in pairs(workflow.jobs) do
      local shell: string? = nil
      for _, holder in ipairs(run_defaults(job, workflow)) do
        shell = shell or holder["shell"]
      end
      for _, step in ipairs(if shell ~= nil then job.steps else {} end) do -- checked: literal_needs_type
        local uses = step.uses
        local dir = (uses is string and uses:match("^%./") and normal(uses)) or nil
        local file = (dir and action_file(dir)) or nil
        if dir ~= nil and file ~= nil then
          local inputs = read_as(ACTION, file, (assert(Fs.read(file)))).inputs or {}
          if inputs["shell"] ~= nil then
            count = count + 1
            local given = param(step, "shell")
            assert(given == shell, path .. ": job " .. name .. " runs its steps with " .. tostring(shell) ..
                ", and passes " .. dir .. " the shell " .. tostring(given))
            assert(job.container == nil, path .. ": job " .. name .. " runs its steps with " .. tostring(shell) ..
                " in a job container, where " .. dir .. " restores as root")
          end
        end
      end
    end
  end
  assert(count > 0, "no job with a shell of its own uses an action that takes one")
end

local function test_a_path_that_climbs_out_of_the_checkout_is_refused()
  assert(normal("ci/../.github/scripts/cosmic-driver.sh") == ".github/scripts/cosmic-driver.sh")
  local ok, err = pcall(normal, "./../.github/scripts/cosmic-driver.sh")
  assert(not ok and tostring(err):find("climbs out of the checkout", 1, true) ~= nil, tostring(err))
end

local function test_a_local_action_is_one_there_is()
  local got = refusal({ { uses = CHECKOUT }, { uses = "./.github/actions/nowhere" } })
  assert(got:find("uses .github/actions/nowhere, which holds no action.yml", 1, true), got)
end

--- Every workflow and action is already in [`internal.build.flow`]'s layout: `cosmic fix <path>` lays one out.
local function test_each_workflow_and_action_is_laid_out()
  local count = 0
  for _, files in ipairs({ flow_workflows(), flow_files(action_paths()) }) do
    for path, text in pairs(files) do
      count = count + 1
      local out, why = flow.format(text)
      assert(out ~= nil, path .. ": " .. tostring(why))
      assert(out == text, path .. " is not laid out: run `cosmic fix " .. path .. "`")
    end
  end
  assert(count > 0, "no workflow or action")
end

--- Each of CI's images is pinned to one digest in every workflow that
--- names it and in ci/jobs.tl, so moving one
--- leaves none of them on the old one.
local function test_each_image_has_one_digest_everywhere()
  local seen: mut {string: string} = {}
  local where: mut {string: string} = {}
  local count = 0
  local texts: mut {string: string} = { ["ci/jobs.tl"] = Jobs.platform("full") }
  for path, text in pairs(flow_workflows()) do
    texts[path] = text
  end
  for path, text in pairs(texts) do
    for image, digest in text:gmatch("(ghcr%.io/[%w%-_./]+)@sha256:(%x+)") do
      count = count + 1
      local before = seen[image]
      if before ~= nil and before ~= digest then
        error(path .. " pins " .. image .. " to " .. digest .. ", " .. assert(where[image]) .. " to " .. before)
      end
      seen[image], where[image] = digest, path
    end
  end
  assert(count > 0, "no workflow pins an image by digest")
end

--- A leg's verdict cache is named by the host's kernel as well as its
--- container, or on macOS its runner (the driver's `leg-host-id`, which
--- reads the kernel itself, so it runs after the driver is
--- bootstrapped, and in ci/ with the driver's other commands): every
--- declared-key verdict's key holds it (internal/build/declared_key.tl's
--- `host_identity`), and a leg's runners may not share one, so a
--- cache named by the container alone could restore another host's
--- verdicts, none of which would stand.
local function test_the_verdict_cache_is_named_by_the_host_too()
  local action = local_action(LEG_VERDICTS)
  local steps = action.runs.steps
  local host = step_with_id(steps, "host-id")
  local run = assert(host.run)
  assert(run:find("cosmic-ci leg-host-id ", 1, true) == 1, run)
  assert(run:find("host-features", 1, true) == nil, "the features are no argument: " .. run)
  assert(host["working-directory"] == "ci", "the driver runs in ci/")
  -- STARTED is what names the container's options inside every
  -- verdict key: an input moved renames every verdict cache.
  assert(map_of(host.env)["STARTED"] == "${{ hashFiles('.github/seccomp/**', " ..
      "'.github/scripts/leg-container.sh', '.github/scripts/seccomp-profile.sh') }}", run)
  assert(run:find('"$STARTED"', 1, true) ~= nil, run)
  local restore = step_with_id(steps, "verdicts-restore")
  assert(param(restore, "path") == "${{ runner.temp }}/verdicts" and
      param(restore, "key") == "${{ steps.host-id.outputs.verdicts }}" and
      param(restore, "restore-keys") == "${{ steps.host-id.outputs.verdicts }}\n",
    "a verdict cache restored by its container alone")
  local outputs = assert(action.outputs)
  assert(assert(outputs["key"])["value"] == "${{ steps.host-id.outputs.verdicts }}" and
      assert(outputs["matched-key"])["value"] == "${{ steps.verdicts-restore.outputs.cache-matched-key }}",
    "the action forwards another cache name")
  local jobs = ci_workflow().jobs
  for _, name in ipairs(LEG_JOBS) do
    local job_steps = job_of(jobs, name).steps
    local _, setup_at = step_with_id(job_steps, "setup")
    local verdicts, verdicts_at = step_with_id(job_steps, "verdicts")
    assert(verdicts.uses == LEG_VERDICTS and setup_at < verdicts_at,
      name .. " names its host before the driver is bootstrapped")
    local saved = 0
    for _, step in ipairs(job_steps) do
      local with = with_of(step)
      if step.with ~= nil and (with["path"] == "${{ runner.temp }}/verdicts" or with["path"] == "${{ runner.temp }}/verdicts-commit") then
        saved = saved + 1
        assert(param(step, "key"):find("steps.verdicts.outputs.key", 1, true) ~= nil,
          "a verdict cache named by its container alone: " .. param(step, "key"))
      end
    end
    assert(saved == 1, name .. " saves its verdicts " .. tostring(saved) .. " times")
  end
end

--- The condition on which a push to main and the scheduled run, and
--- no other, save a cache: ci.yml's COSMIC_CI_SAVES, which each save's
--- condition reads.
local MAIN_SAVES <const> = "${{ " .. MAIN_GUARD .. " && " ..
  "(github.event_name == 'push' || github.event_name == 'schedule') }}"
local SAVES <const> = "env.COSMIC_CI_SAVES == 'true'"

--- The step of `steps` whose `run` holds `text`, and where it stands.
local function step_running(steps: {Step}, text: string): Step, integer
  for i, step in ipairs(steps) do
    local run = step.run
    if run is string and run:find(text, 1, true) ~= nil then return step, i end
  end
  error("no step runs " .. text)
end

local CACHE_NAMES <const> = "./.github/actions/cache-names"

local function cache_names(): Action
  return read_as(ACTION, CACHE_NAMES, (assert(Fs.read(CACHE_NAMES .. "/action.yml"))))
end

--- A job that moves its tree (.github/scripts/place-tree.sh)
--- moves it once, after the driver's bootstrap, and puts it back once,
--- after its last other step that runs the CI driver, only where the
--- bootstrap succeeded (the move came after it) and before checkout's
--- post step: the script keeps the tree
--- one directory deep, as deep as the workspace, so actions/cache's
--- paths relative to the workspace resolve with it moved and nothing
--- puts it back for a save. What a cache step names while it is moved
--- is under the runner's temporary directory, which those paths reach.
local function test_a_job_moves_its_tree_once_and_puts_it_back_once()
  local placed = 0
  for path, workflow in pairs(decoded_workflows()) do
    for job_name, job in pairs(workflow.jobs) do
      local where = path .. " " .. job_name
      local steps = job.steps
      local moves: mut {integer} = {}
      local backs: mut {integer} = {}
      local last_driver = 0
      for i, step in ipairs(steps) do
        local run = step.run
        if run is string then
          if run:match("/place%-tree%.sh%s*$") ~= nil then moves[#moves + 1] = i end
          if run:find("/place-tree.sh --restore", 1, true) ~= nil then
            backs[#backs + 1] = i
          elseif run:find("cosmic-driver ", 1, true) ~= nil then
            last_driver = i
          end
        end
        if step.uses == DRIVER or step.uses == LEG_SETUP then last_driver = i end
        if step.uses == LEG_TEARDOWN then backs[#backs + 1] = i end
      end
      if #moves > 0 or #backs > 0 then
        placed = placed + 1
        assert(#moves == 1, where .. " moves its tree " .. tostring(#moves) .. " times")
        assert(#backs == 1, where .. " puts its tree back " .. tostring(#backs) .. " times")
        local move, back = moves[1], backs[1]
        assert(move < back, where .. " puts its tree back before it moves it")
        assert(last_driver < back, where .. " runs the CI driver after it puts its tree back")
        local back_step = assert(steps[back])
        if back_step.uses == LEG_TEARDOWN then
          assert(back_step["if"] == "always()" and param(back_step, "setup") == "${{ steps.setup.outcome }}",
            where .. " tears its leg down otherwise: " .. tostring(back_step["if"]))
        else
          assert(back_step["if"] == "always() && steps.driver.outcome == 'success'",
            where .. " puts its tree back only where the job has not failed, or without a driver: " ..
              tostring(back_step["if"]))
        end
        -- The bootstrap (the step with id "driver", or leg-setup, whose
        -- last step it is) comes first.
        local bootstrap = 0
        for i, step in ipairs(steps) do
          if (step.id == "driver" and step.uses == DRIVER) or (step.id == "setup" and step.uses == LEG_SETUP) then
            bootstrap = i
          end
        end
        assert(bootstrap > 0 and bootstrap < move, where .. " moves its tree before it bootstraps the driver")
        assert(assert(steps[move])["working-directory"] ~= ".", where .. " runs the driver outside ci/")
        for i = move + 1, back - 1 do
          local uses = (assert(steps[i]).uses or "")
          if uses:find("^actions/cache") ~= nil then
            local cached = param(assert(steps[i]), "path")
            assert(cached:find("^%${{ runner%.temp }}/") ~= nil,
              where .. " caches " .. cached .. " with its tree moved")
          end
        end
      end
    end
  end
  assert(placed >= 2, "only " .. tostring(placed) .. " jobs move their tree")
  -- leg-setup's last step bootstraps the driver, so its outcome says the
  -- driver is there; leg-teardown's last step puts the tree back, where
  -- it is.
  local setup_steps = local_action(LEG_SETUP).runs.steps
  local last_setup = assert(setup_steps[#setup_steps])
  assert(last_setup.id == "driver" and last_setup.uses == DRIVER, "leg-setup ends otherwise than with the driver")
  local teardown_steps = local_action(LEG_TEARDOWN).runs.steps
  local last = assert(teardown_steps[#teardown_steps])
  assert((last.run or ""):find("/place-tree.sh --restore", 1, true) ~= nil and
      last["if"] == "always() && inputs.setup == 'success'", "leg-teardown puts the tree back otherwise")
  assert(step_named(teardown_steps, "say again what failed")["if"] ==
      "always() && inputs.status != 'success' && inputs.setup == 'success'",
    "leg-teardown says again what failed otherwise, or not on a cancelled job")
  for _, step in ipairs(teardown_steps) do
    -- A composite action's status functions see only its own steps.
    local condition = step["if"] or ""
    assert(condition:find("always()", 1, true) == 1 and condition:find("failure()", 1, true) == nil and
        condition:find("cancelled()", 1, true) == nil, "leg-teardown reads its own status: " .. tostring(step.name))
  end
end

--- Each leg job passes its leg actions the shell its own steps run
--- under and one image: a container shell left out runs the driver as
--- the host's user, and an image the teardown is not given leaves the
--- container running.
local function test_a_leg_job_gives_its_leg_actions_one_shell_and_image()
  local workflow = ci_workflow()
  for _, name in ipairs(LEG_JOBS) do
    local job = job_of(workflow.jobs, name)
    local shell = assert(assert(run_defaults(job, workflow)[1])["shell"])
    local images: mut {string: boolean} = {}
    local used = 0
    for _, step in ipairs(job.steps) do
      if step.uses == LEG_SETUP or step.uses == LEG_VERDICTS or step.uses == LEG_TEARDOWN then
        used = used + 1
        assert(param(step, "shell") == shell, name .. " passes " .. tostring(step.uses) .. " another shell")
        images[param(step, "image")] = true
      end
    end
    local count = 0
    for _ in pairs(images) do
      count = count + 1
    end
    assert(used == 3 and count == 1, name .. " uses its leg actions " .. tostring(used) .. " times, with " ..
        tostring(count) .. " images")
  end
end

--- A job whose steps run as an unprivileged user runs them in a leg's
--- container, through `leg-shell` (.github/scripts/leg-container.sh),
--- never by dropping from a job container's root (`setpriv`), whose
--- actions restore as root what its steps could not write. Each job that
--- starts that container passes leg-setup its own shell and removes the
--- container whatever happened: through leg-teardown, or a step of its
--- own under always(); one left running holds the runner's next job.
local function test_a_job_that_starts_a_leg_container_removes_it()
  local checked = 0
  for path, workflow in pairs(decoded_workflows()) do
    for job_name, job in pairs(workflow.jobs) do
      local where = path .. " " .. job_name
      local shell = ""
      for _, defaults in ipairs(run_defaults(job, workflow)) do
        shell = defaults["shell"] or shell
      end
      assert(shell:find("setpriv", 1, true) == nil, where .. " drops to a user with setpriv: start a leg's container")
      local started, removed = false, false
      for _, step in ipairs(job.steps) do
        local image = with_of(step)["image"]
        assert(started or step.run == nil or step.shell == "sh" or shell:find("leg-shell", 1, true) == nil,
          where .. " runs a step in its leg's container before leg-setup starts it: " .. tostring(step.name))
        if step.uses == LEG_SETUP and image is string and image ~= "" then
          started = true
          assert(param(step, "shell") == shell, where .. " passes leg-setup another shell than its steps'")
        end
        local condition = step["if"] or ""
        if step.uses == LEG_TEARDOWN or ((step.run or ""):find("docker rm -f cosmic-leg", 1, true) ~= nil and
            condition:find("always()", 1, true) == 1) then
          removed = true
        end
      end
      if started then
        checked = checked + 1
        assert(removed, where .. " starts a leg's container and does not always remove it")
      end
    end
  end
  assert(checked >= 3, "only " .. tostring(checked) .. " jobs start a leg's container")
end

--- The names of the variables `leg-shell` hands a step's script in the
--- leg's container, as Lua patterns: the alternatives of the `case`
--- line in .github/scripts/leg-container.sh that adds `-e "$name"`.
local function leg_shell_passes(): {string}
  local script = assert(Fs.read(".github/scripts/leg-container.sh"))
  local line = script:match("\n%s*([^\n]-)%)%s*set %-%- \"%$@\" %-e \"%$name\"")
  assert(line ~= nil, ".github/scripts/leg-container.sh has no case line that passes a variable on")
  local patterns: mut {string} = {}
  for alternative in line:gmatch("[^|%s]+") do
    assert(alternative:match("^[%u%d_]+%*?$") ~= nil,
      "leg-container.sh passes on " .. alternative .. ", which this test cannot read")
    local literal = alternative:gsub("%*$", "")
    patterns[#patterns + 1] = "^" .. literal .. (if alternative:sub(-1) == "*" then "" else "$" end)
  end
  assert(#patterns >= 4, "leg-container.sh passes on only " .. tostring(#patterns) .. " kinds of variable")
  return patterns
end

--- A step that runs in a leg's container, through `leg-shell`, sees only
--- the variables leg-container.sh hands it (GitHub's, the runner's and cosmic's own):
--- any other a step's `env` sets stays on the runner, and the script
--- reads it empty. Such a step names its variables as leg-shell passes
--- them, or runs on the runner (`shell: sh`).
local function test_a_step_in_a_leg_container_sets_only_what_leg_shell_passes()
  local passes = leg_shell_passes()
  local function passed(name: string): boolean
    for _, pattern in ipairs(passes) do
      if name:match(pattern) ~= nil then return true end
    end
    return false
  end
  local checked = 0
  for path, workflow in pairs(decoded_workflows()) do
    for job_name, job in pairs(workflow.jobs) do
      -- The job's defaults over the workflow's.
      local shell = ""
      for _, defaults in ipairs(run_defaults(job, workflow)) do
        if shell == "" then shell = defaults["shell"] or "" end
      end
      for _, step in ipairs(job.steps) do
        local own = step.shell or shell
        if step.run ~= nil and own:find("leg-shell", 1, true) ~= nil then
          checked = checked + 1
          for name, _ in pairs(map_of(step.env)) do
            assert(passed(name), path .. " " .. job_name .. "'s step " .. tostring(step.name) .. " sets " .. name ..
                ", which leg-shell does not pass into the leg's container: name it COSMIC_..., or run the step with shell sh")
          end
        end
      end
    end
  end
  assert(checked >= 20, "only " .. tostring(checked) .. " steps run through leg-shell")
end

--- A job a push to a branch starts and skips still shows as a
--- check on the branch's PR, a skipped one whose matrix, if it has one,
--- never expands in its name. So a job that runs only on main or on
--- other events -- one whose `if` names main's ref, or refuses a push --
--- lives in a workflow a branch push does not start: one on a
--- workflow_run from main (prerelease.yml), or on a push to main alone; or it is steps of a job that always runs, as
--- ci.yml's provenance join is. A step may still skip on a branch. So
--- does a job that runs only where a job it needs found something (an
--- output `!= ''`), which a branch push's never does. The jobs skipped on a
--- branch all the same are named in SKIPPED_ON_A_BRANCH.
local BRANCH_SKIPS <const> = { "refs/heads/main", "ref_name == 'main'", "event_name != 'push'" }
local SKIPPED_ON_A_BRANCH <const>: {string: boolean} = {
  -- One job builds a branch's images with a token that reads, the other main's with one that writes
  -- packages: a job's permissions take no expression, so a branch push shows `publish` and `join` skipped (and
  -- `build`'s if names main only to leave main out).
  [DIR .. "/ci-images.yml build"] = true,
  [DIR .. "/ci-images.yml publish"] = true,
  [DIR .. "/ci-images.yml join"] = true,
  -- A train is the one branch whose push starts ci.yml, and it runs each of these: their ifs name main
  -- to tell its push from a train's (test_a_train_runs_each_part_in_a_job, test_a_train_refuses_its_own_refs_caches).
  [DIR .. "/ci.yml platform"] = true,
  [DIR .. "/ci.yml checked"] = true,
  -- Main's push alone takes what a train left, before its suites start (`platform` waits for it).
  [DIR .. "/ci.yml carry"] = true,
  [DIR .. "/ci.yml carry-core"] = true,
}

--- Every job of the run gates it: none continues on error, so a failed
--- job always fails the run. All but `carry` and `carry-core`, which test nothing: where one
--- fails, main's suites run and build what it would have let stand.
local function test_every_job_gates_the_run()
  local jobs = ci_workflow().jobs
  for id, job in pairs(jobs) do
    assert((job["continue-on-error"] == true) == (id == "carry" or id == "carry-core"), id .. " gates the run otherwise")
  end
end

--- What a manual run was given is text anyone who starts it chose: a script that holds the expression runs it as
--- code. A step takes an input from its environment. The workflows' own steps are read here, not the local actions'.
local function holds_an_input(script: string): boolean
  for expression in script:lower():gmatch("%${{(.-)}}") do
    -- `github.event` holds the inputs too, `github` whole or by index the event, and `env` what a step gave it; a name
    -- such as github.event_name does not.
    if expression:find("%f[%w_]inputs%f[^%w_]") ~= nil or expression:find("%f[%w_]env%f[^%w_]") ~= nil or
        expression:find("github%.event%f[^%w_]") ~= nil or expression:find("github%s*[%[%)]") ~= nil then
      return true
    end
  end
  return false
end

local function test_no_script_holds_an_input()
  for _, held in ipairs({ "x ${{ inputs.tests }}", "${{ Inputs['a'] }}", "${{ github.event.inputs.a }}", "${{ toJSON(github) }}", "${{ github['event'].a }}", "${{ env.TESTS }}" }) do
    assert(holds_an_input(held), held)
  end
  for _, clean in ipairs({ "echo inputs", "${{ github.event_name }}", "${{ steps.x.outputs.inputs_sha }}" }) do
    assert(not holds_an_input(clean), clean)
  end
  for path, workflow in pairs(decoded_workflows()) do
    for job_name, job in pairs(workflow.jobs) do
      for _, step in ipairs(job.steps) do
        assert(not holds_an_input(step.run or ""), path .. " " .. job_name .. "'s step " .. tostring(step.name) ..
            " holds an input in its script: give it to the step in `env`, and read the variable")
      end
    end
  end
end

--- GitHub's default policy for a public repository starts no
--- pull_request_target run: each ends in startup_failure, with no job and
--- no log, so the check it holds never runs. A workflow takes pull_request instead.
local function test_no_workflow_runs_on_pull_request_target()
  for path, workflow in pairs(decoded_workflows()) do
    assert(workflow["on"]["pull_request_target"] == nil,
      path .. ": runs on pull_request_target, which GitHub's policy for this public repository never starts; " ..
        "run it on pull_request")
  end
end

local function test_a_branch_push_starts_no_job_it_skips()
  local count = 0
  for path, workflow in pairs(decoded_workflows()) do
    local push = filters_of(workflow["on"])["push"]
    local branches = push and push.branches
    local main_only = branches ~= nil and #branches == 1 and branches[1] == "main"
    if push ~= nil and not main_only then
      for name, job in pairs(workflow.jobs) do
        count = count + 1
        local condition = job["if"] or ""
        local excepted = SKIPPED_ON_A_BRANCH[path .. " " .. name]
        for _, skip in ipairs(BRANCH_SKIPS) do
          assert(excepted == true or condition:find(skip, 1, true) == nil,
            path .. ": job " .. name .. "'s if names " .. skip .. ", so a branch push shows it skipped")
        end
        assert(excepted == true or condition:find("needs%.[%w_-]+%.outputs%.[%w_-]+ != ''") == nil,
          path .. ": job " .. name ..
            " runs only where a job it needs found something, so a branch push shows it skipped")
      end
    end
  end
  assert(count > 0, "no workflow a branch push starts")
end

--- A value of a workflow expression: a string, or a comparison's
--- boolean.
local type Value = string | boolean

--- What `${{ <text> }}` gives on a run of `event` to `ref`, for a leg
--- of `leg`'s values, in as much of GitHub's expression syntax as a
--- leg's switches use: string literals, `matrix.<key>`,
--- `github.event_name`, `github.ref`, `cancelled()` (false) and any other name `named` holds,
--- `==`, `!=`, `!`, `&&`, `||` and parentheses. As GitHub's docs ("Operators") say, '' and false are
--- falsy, and `a && b` and `a || b` give an operand, not a boolean.
--- It compares two strings ignoring case, as GitHub does, so a
--- literal cased otherwise than the value it names compares as it would
--- there; a comparison of a string with a boolean, which GitHub coerces
--- to numbers, it refuses.
local function evaluate(text: string, leg: {string: string}, event: string, ref: string,
                        named?: {string: Value}): Value
  local inner = assert(text:match("^%${{ (.*) }}$"), "not an expression: " .. text)
  local tokens: mut {string} = {}
  local at = 1
  while at <= #inner do
    local space = inner:match("^%s+", at)
    if space ~= nil then
      at = at + #space
    else
      local token = inner:match("^'[^']*'", at) or inner:match("^cancelled%(%)", at) or inner:match("^[%a_][%w_.-]*", at) or
        inner:match("^[=!]=", at) or inner:match("^&&", at) or inner:match("^||", at) or
        inner:match("^[!()]", at)
      assert(token ~= nil, "an expression this test cannot read: " .. inner:sub(at))
      tokens[#tokens + 1] = token
      at = at + #token
    end
  end
  local i = { value = 1 }
  local function truthy(v: Value): boolean return v ~= "" and v ~= false end
  local disjunction: function(): Value
  local function primary(): Value -- checked: not_assigned
    local token = assert(tokens[assert(i["value"])], "an expression ends early: " .. inner)
    i["value"] = assert(i["value"]) + 1
    if token == "(" then
      local v = disjunction()
      assert(tokens[assert(i["value"])] == ")", "an unclosed parenthesis: " .. inner)
      i["value"] = assert(i["value"]) + 1
      return v
    elseif token == "!" then
      return not truthy(primary())
    elseif token:sub(1, 1) == "'" then
      return token:sub(2, -2)
    elseif token:sub(1, 7) == "matrix." then
      return leg[token:sub(8)] or ""
    elseif token == "cancelled()" then
      return false
    elseif token == "github.event_name" then
      return event
    elseif token == "github.ref" then
      return ref
    end
    local v = if named ~= nil then named[token] else nil end
    if v ~= nil then return v end
    error("a name this test cannot answer: " .. token)
  end
  local function comparison(): Value
    local left = primary()
    local op = tokens[assert(i["value"])]
    if op == "==" or op == "!=" then
      i["value"] = assert(i["value"]) + 1
      local right = primary()
      assert(left is string and right is string,
        "a comparison of other than two strings this test cannot answer: " .. inner)
      local same = left:lower() == right:lower()
      if op == "==" then return same end
      return not same
    end
    return left
  end
  local function conjunction(): Value
    local v = comparison()
    while tokens[assert(i["value"])] == "&&" do
      i["value"] = assert(i["value"]) + 1
      local right = comparison()
      if truthy(v) then v = right end
    end
    return v
  end
  disjunction = function(): Value
    local v = conjunction()
    while tokens[assert(i["value"])] == "||" do
      i["value"] = assert(i["value"]) + 1
      local right = conjunction()
      if not truthy(v) then v = right end
    end
    return v
  end
  local v = disjunction()
  assert(tokens[assert(i["value"])] == nil, "an expression with more after its end: " .. inner)
  return v
end

--- [`evaluate`] returns what GitHub does where `&&` and `||`
--- choose between strings, and where a comparison is grouped.
local function test_an_expression_evaluates_as_github_says()
  local leg = { name = "linux-x86_64" }
  local function e(text: string, event: string): Value
    return evaluate("${{ " .. text .. " }}", leg, event, "refs/heads/main")
  end
  assert(e("matrix.name == 'linux-x86_64' && 'run' || 'skip'", "push") == "run")
  assert(e("matrix.name == 'alpine-x86_64' && 'run' || 'skip'", "push") == "skip")
  assert(e("(matrix.name == 'linux-x86_64' && github.event_name != 'schedule') && 'run' || 'skip'",
    "schedule") == "skip")
  assert(e("!(github.event_name == 'push') && 'a' || 'b'", "schedule") == "a")
  assert(e("matrix.image && '1' || '0'", "push") == "0", "an empty value is truthy")
  assert(e("github.ref == 'refs/heads/main'", "push") == true)
  assert(e("github.event_name == 'Schedule' && 'a' || 'b'", "schedule") == "a",
    "a comparison of strings minds their case")
  assert(e("github.event_name != 'SCHEDULE' && 'a' || 'b'", "schedule") == "b",
    "a comparison of strings minds their case")
end

--- Every job that names COSMIC_CI_EVENT gives it `push`, which stands on
--- verdicts (ci/orchestration.tl's `stands`), on a push, the daily
--- scheduled run and a manual run, and keeps the run's own event, which
--- runs every test, on the weekly run and a manual run with `every_test`.
--- Main tested alone (ci/train.tl) runs every test too.
local function test_a_manual_run_stands_on_verdicts_unless_it_asks_for_every_test()
  local record Case
    event: string
    schedule: string
    every: boolean
    alone?: string
    want: string
  end
  local cases: {Case} = {
    { event = "push", schedule = "", every = false, want = "push" },
    { event = "push", schedule = "", every = false, alone = "run", want = "alone" },
    { event = "schedule", schedule = "41 3 * * 1-6", every = false, want = "push" },
    { event = "schedule", schedule = "41 3 * * 0", every = false, want = "schedule" },
    { event = "workflow_dispatch", schedule = "", every = false, want = "push" },
    { event = "workflow_dispatch", schedule = "", every = true, want = "workflow_dispatch" },
  }
  local seen = 0
  for id, job in pairs(ci_workflow().jobs) do
    local text = if job.env ~= nil then job.env["COSMIC_CI_EVENT"] else nil end
    if text ~= nil then
      seen = seen + 1
      for _, case in ipairs(cases) do
        local got = evaluate(text, {}, case.event, "refs/heads/main",
          { ["github.event.schedule"] = case.schedule, ["inputs.every_test"] = case.every,
            ["needs.jobs.outputs.alone"] = case.alone or "" })
        assert(got == case.want, id .. " on " .. case.event .. " " .. case.schedule ..
            " every_test=" .. tostring(case.every) .. ": " .. tostring(got))
      end
    end
  end
  assert(seen == 2, "jobs that name COSMIC_CI_EVENT: " .. tostring(seen))
end

--- The vendor part of the zig build cache's key hashes the vendored
--- trees and their records, but not the applier, [`internal/build/patch.tl`],
--- which names each patched tree by the bytes it writes: an edit to it
--- that writes the same trees moves no object's path, so it must not
--- move the key and send main's next run to a cold cache (main
--- restores no other vendor part's entry).
local function test_the_vendor_part_hashes_the_trees_and_records_but_not_the_applier()
  local action = cache_names()
  local named = assert(action.runs.steps[1])
  local vendor = map_of(named.env)["VENDOR"]
  assert(vendor == "${{ hashFiles('bin/zig.pin', 'build.zig', 'internal/build/aws_lc.zig', 'internal/build/vendor_libs.zig', 'internal/build/wasm.zig', 'build.zig.zon', 'internal/build/zig.tl', " ..
      "'vendor/**', '!vendor/tzdata/**', '!vendor/cacert/**', '!vendor/onecrl/**', '!vendor/htmx/**', '!vendor/htmx-ext-sse/**', '!vendor/wpt-url/**', '!vendor/html5lib-tokenizer/**', '!vendor/*-tests/**', '!vendor/wpt-html-parsing/**', 'patch/**', " ..
      "'core/bytes.h', 'core/chars.h', " ..
      "'core/shortest.c', 'core/shortest.h', 'core/simd_text.cpp', 'core/simd_text.h', 'core/vendor_symbols.zig', " ..
      "'core/checked-libc/**', 'core/wasm/include/**') }}", "the vendor cache hashes different inputs: " .. assert(vendor))
  for _, wanted in ipairs({ "'vendor/**'", "'patch/**'", "'build.zig'", "'internal/build/zig.tl'" }) do
    assert(assert(vendor):find(wanted, 1, true), "the vendor part hashes no " .. wanted .. ": " .. assert(vendor))
  end
  -- Each path under core/ that the vendored libraries compile from: a file, or a directory, whose name has no dot.
  local count = 0
  for path in assert(Fs.read("internal/build/vendor_libs.zig")):gmatch('"(core/[^"]*)"') do
    local wanted = "'" .. (if path:find(".", 1, true) == nil then path .. "/**" else path end) .. "'"
    count = count + 1
    assert(assert(vendor):find(wanted, 1, true), "the vendor part hashes no " .. wanted .. ": " .. assert(vendor))
  end
  assert(count > 0, "internal/build/vendor_libs.zig names no path under core/")
  assert(not assert(vendor):find("internal/build/patch.tl", 1, true),
    "the vendor part hashes the applier, whose edits write the same trees: " .. assert(vendor))
end

--- Both jobs receive the same cache-name outputs before restoring or
--- moving the checkout. A change to this policy invalidates either
--- job's passing driver marker.
local function test_cache_names_reach_both_jobs_before_their_restores()
  local action = cache_names()
  local steps = action.runs.steps
  assert(#steps == 1 and steps[1].id == "names" and steps[1].shell == "sh" and
      steps[1]["working-directory"] == ".", "cache names run outside the host checkout")
  local env = map_of(steps[1].env)
  assert(env["LEG"] == "${{ inputs.leg }}" and
      env["CORE"] == "${{ hashFiles('core/*.c', 'core/*.h', 'core/*.zig', 'core/wasm/*', 'test/portable/*.c') }}",
    "cache names use another leg or core inputs")
  local outputs = assert(action.outputs)
  for _, name in ipairs({ "vendor", "core", "since" }) do
    assert(assert(outputs[name])["value"] == "${{ steps.names.outputs." .. name .. " }}",
      "the action does not forward " .. name)
  end
  local named = false
  for _, step in ipairs(local_action(LEG_SETUP).runs.steps) do
    if step.id == "names" then
      assert(step.uses == CACHE_NAMES and step["if"] == nil, "leg-setup does not always name its caches")
      named = true
    end
    if step.id == "zig-cache-restore" then
      assert(named, "leg-setup names its caches after restoring them")
    end
  end
  assert(named, "leg-setup has no cache names")
  local jobs = ci_workflow().jobs
  for _, job in ipairs(LEG_JOBS) do
    local set_up = false
    for _, step in ipairs(job_of(jobs, job).steps) do
      if step.id == "setup" then
        assert(step.uses == LEG_SETUP and step["if"] == nil, job .. " does not always set its leg up")
        set_up = true
      end
      if step.id == "compiles-restore" or (step.run or ""):find("/place-tree.sh", 1, true) ~= nil then
        assert(set_up, job .. " names its caches after restoring them or moving the tree")
      end
    end
    assert(set_up, job .. " has no cache names")
  end
end

--- A project-script proof may write build metadata, so it runs after the
--- native suite.
local function test_the_credential_proof_follows_the_native_suite()
  local jobs = ci_workflow().jobs
  local steps = job_of(jobs, "platform").steps
  local _, suite = step_running(steps, "cosmic-ci platform local-suite")
  local compile, compiled = step_running(steps, "credentials-build.sh")
  local proof, proved = step_running(steps, "credentials-proof.sh")
  local wrapper = assert(Fs.read(SCRIPTS .. "/credentials-build.sh"))
  assert(wrapper:find('"$root/bin/zig" cc', 1, true) and
      wrapper:find('"$root/.github/scripts/credentials-probe.c"', 1, true),
    "credential proof wrapper does not compile the transition helper")
  assert(suite < compiled and compiled < proved,
    "credential proof setup or dispatch runs before the native suite")
  assert(compile["if"] == "runner.os == 'Linux' && " .. SUITE_RUNS and proof["if"] == compile["if"],
    "credential proof must remain required on every Linux leg's suite but a pull request's")
  assert(proof.shell == "leg-shell --root {0}" and proof["continue-on-error"] == nil,
    "credential proof lost its privileged failure gate")
  local runner, ran = step_running(steps, "run-local-proof.sh")
  assert(proved < ran, "local runner proof must follow the credential proof")
  assert(runner["if"] == compile["if"] and runner.shell == "leg-shell --root {0}" and
      runner["continue-on-error"] == nil, "local runner proof lost its required privileged Linux gate")
  local early = step_running(steps, "run-local-proof.sh changed")
  assert(early["if"]!:find("github.event_name == 'pull_request' && matrix.part == 'check'", 1, true) ~= nil and
      early.shell == runner.shell and early["continue-on-error"] == nil, "a pull request does not prove its local runner")
end

--- `leg-shell --admin` runs a step as root in the leg's container that
--- holds CAP_SYS_ADMIN (.github/scripts/leg-container.sh): the root tests
--- alone, which make idmapped mounts, and no other step of any workflow.
local function test_only_the_root_tests_run_in_the_admin_container()
  local admins: mut {string} = {}
  local function look(where: string, steps: {Step}, shell: string)
    for _, step in ipairs(steps) do
      if step.run ~= nil and (step.shell or shell):find("--admin", 1, true) ~= nil then
        local line = where .. ": " .. tostring(step.run)
        admins[#admins + 1] = line
      end
    end
  end
  for path, workflow in pairs(decoded_workflows()) do
    for name, job in pairs(workflow.jobs) do
      local shell = ""
      for _, defaults in ipairs(run_defaults(job, workflow)) do
        if shell == "" then shell = defaults["shell"] or "" end
      end
      look(path .. " " .. name, job.steps, shell)
    end
  end
  for _, path in ipairs(action_paths()) do
    look(path, read_as(ACTION, path, (assert(Fs.read(path)))).runs.steps, "")
  end
  assert(#admins == 1 and admins[1]:find(" platform: sh .github/scripts/root-tests.sh", 1, true) ~= nil,
    "steps that run with CAP_SYS_ADMIN: " .. table.concat(admins, "; "))
end

--- The proof runs as root with caches of its own, under which the
--- resolver would name another build directory than the one the build
--- step built the helper in (and would refuse the runner's): the build
--- step publishes its directory, and the proof takes it from there and
--- resolves none itself. Root sets up its own caches before it runs
--- anything, and runs the proof driver standalone, building nothing.
local function test_the_credential_proof_takes_the_build_steps_directory_and_its_own_caches()
  local build = assert(Fs.read(SCRIPTS .. "/credentials-build.sh"))
  assert(build:find("COSMIC_CREDENTIALS_BUILD=%s", 1, true) and build:find('>> "$GITHUB_ENV"', 1, true),
    "the build step does not publish its build directory")
  local proof = assert(Fs.read(SCRIPTS .. "/credentials-proof.sh"))
  assert(proof:find("output=${COSMIC_CREDENTIALS_BUILD:?", 1, true),
    "the credential proof does not take the build step's directory")
  assert(not proof:find("internal/build/paths.tl", 1, true), "the credential proof resolves a build directory itself")
  local cache = assert(proof:find('export XDG_CACHE_HOME="$proof/cache"', 1, true))
  local portable = assert(proof:find('export COSMIC_PORTABLE_CACHE="$proof/cache/cores"', 1, true))
  local standalone = assert(proof:find("export COSMIC_STANDALONE=1", 1, true))
  local run = assert(proof:find('"$output/credentials-probe" setup', 1, true))
  assert(cache < run and portable < run and standalone < run,
    "credential proof runs before isolating root's caches")
end

--- Each leg that runs a suite (the platform legs of a light and a full run,
--- the checked job, the root caller's tests, and tailnet-interop.yml's job, which runs
--- cosmic/tailnet/interop_test.tl) has an entry in ci/capabilities.json,
--- and each entry is such a leg: a renamed or mistyped leg would promise
--- nothing, silently. The test step of tailnet-interop.yml, and root-tests.sh, give
--- `cosmic test` their entry's list themselves.
local function test_every_leg_has_its_promises_and_no_other_does()
  local record Capabilities
    legs: {string: {string}}
  end
  local CAPABILITIES <const> = Shape.record_of("Capabilities")
  local text = assert(Fs.read("ci/capabilities.json"))
  local loaded, why = CAPABILITIES:decode_into(text)
  assert(loaded ~= nil, why)
  local promised: mut {string: boolean} = {}
  for name in pairs(loaded.legs) do
    promised[name] = true
  end
  local ran: mut {string: boolean} = {}
  for _, kind in ipairs({ "pr", "train", "push", "full", "dispatch" }) do
    for _, leg in pairs(platform_legs(kind)) do
      ran[assert(leg["leg"])] = true
    end
  end
  local checked = job_of(ci_workflow().jobs, "checked")
  assert(map_of(checked.env)["COSMIC_WORKER"] == "${{ matrix.worker }}", "the checked job names its worker otherwise")
  for _, kind in ipairs({ "train", "full", "dispatch" }) do
    for _, entry in ipairs(legs_of(checked, kind)) do
      ran[assert(entry["worker"])] = true
    end
  end
  local interop = job_of(assert(decoded_workflows()[DIR .. "/tailnet-interop.yml"]).jobs, "interop")
  local run = step_named(interop.steps, "run the interop test", "tailnet-interop.yml: ")
  local run_env = map_of(run.env)
  local interop_leg = assert(run_env["COSMIC_TEST_LEG"], "tailnet-interop.yml's test names no COSMIC_TEST_LEG")
  ran[interop_leg] = true
  assert(run_env["COSMIC_TEST_PROMISES"] == table.concat(loaded.legs[interop_leg] or {}, ","),
    "tailnet-interop.yml's COSMIC_TEST_PROMISES is not capabilities.json's " .. interop_leg)
  local root_tests = assert(Fs.read(".github/scripts/root-tests.sh"))
  local root_leg = assert(root_tests:match("\nCOSMIC_TEST_LEG=(%S+) \\\n"), "root-tests.sh names no COSMIC_TEST_LEG")
  ran[root_leg] = true
  assert(root_tests:match("\nCOSMIC_TEST_PROMISES=(%S+) \\\n") == table.concat(loaded.legs[root_leg] or {}, ","),
    "root-tests.sh's COSMIC_TEST_PROMISES is not capabilities.json's " .. root_leg)
  for name in pairs(ran) do
    assert(promised[name] == true, name .. ": a leg with no entry in capabilities.json")
  end
  for name in pairs(promised) do
    assert(ran[name] == true, name .. ": capabilities.json names no such leg")
  end
end

--- find.yml tests a commit as ci.yml's leg does: the same worker, target, shell, set-up and boot, and the vendor
--- libraries from source. The worker is a checked suite's where that is the leg, as in ci.yml's `checked`.
local function test_a_search_tests_as_the_leg_does()
  local find = assert(decoded_workflows()[DIR .. "/find.yml"])
  local at, platform = job_of(find.jobs, "at"), job_of(ci_workflow().jobs, "platform")
  assert(map_of(at.env)["TARGET"] == map_of(platform.env)["TARGET"], "find.yml names another TARGET")
  assert(map_of(at.env)["COSMIC_WORKER"] == map_of(job_of(ci_workflow().jobs, "checked").env)["COSMIC_WORKER"],
    "find.yml names another COSMIC_WORKER")
  step_running(at.steps, "cosmic-ci platform boot")
  step_running(at.steps, "cosmic-ci platform named-suite")
  assert(map_of(at.env)["COSMIC_CI_NAMED_TESTS"] == "${{ needs.choose.outputs.tests }}")
end

--- tests.yml runs the tests it is given as ci.yml's leg of that platform runs its suite: on the same runner, in the same
--- image, for the same target, under the same switches, whichever platform it offers. It offers each.
local function test_a_manual_test_run_is_each_leg()
  local workflow = assert(decoded_workflows()[DIR .. "/tests.yml"])
  local job, platform = job_of(workflow.jobs, "tests"), job_of(ci_workflow().jobs, "platform")
  local inputs = object_of(object_of(workflow["on"]["workflow_dispatch"], "workflow_dispatch")["inputs"], "inputs")
  local options = strings_of(object_of(inputs["platform"], "platform")["options"], "tests.yml's platforms")
  local setup = step_named(job.steps, "set up the leg", "tests.yml: ")
  local legs = platform_legs("full")
  local count = 0
  for name, leg in pairs(legs) do
    count = count + 1
    local offered = false
    for _, option in ipairs(options) do
      offered = offered or option == name
    end
    assert(offered, "tests.yml does not offer " .. name)
    local function here(text: string): Value
      return evaluate(text, {}, "workflow_dispatch", "refs/heads/a", { ["inputs.platform"] = name })
    end
    assert(here(assert(job["runs-on"])) == leg["runner"], name .. ": another runner")
    assert(here(param(setup, "image")) == leg["image"], name .. ": another image")
    assert(here(map_of(job.env)["TARGET"] or "") == leg["target"], name .. ": another target")
    for _, switch in ipairs({ "COSMIC_CI_REQUIRE_SANDBOX", "COSMIC_CI_DECLARED_KEYS" }) do
      assert(here(map_of(job.env)[switch] or "") == evaluate(assert(map_of(platform.env)[switch]), leg, "schedule", "refs/heads/main"),
        name .. ": another " .. switch)
    end
    local shell = assert(assert(run_defaults(job, workflow)[1])["shell"])
    assert(here(shell) == (if leg["image"] == "" then "sh" else "leg-shell {0}" end), name .. ": another shell")
  end
  assert(count == #options, "tests.yml offers a platform ci.yml has no leg of")
  assert(map_of(job.env)["COSMIC_WORKER"] == "${{ inputs.platform }}" and param(setup, "leg") == "${{ inputs.platform }}",
    "tests.yml's leg is not its platform")
  assert(map_of(job.env)["COSMIC_CI_TEST_WORDS"] == "${{ inputs.tests }}", "tests.yml runs other tests than it is given")
  step_running(job.steps, "cosmic-ci platform boot")
  step_running(job.steps, "cosmic-ci platform named-suite")
end

--- macos.yml runs what ci.yml's macOS leg does up to its native suite, on the same runner under the same switches, and
--- its check has the name a train asks for (ci/train.tl's `waits`), which no other job has. Its run wakes the train.
local function test_the_macos_check_is_the_macos_leg()
  local workflow = assert(decoded_workflows()[DIR .. "/macos.yml"])
  local job, platform = job_of(workflow.jobs, "macos"), job_of(ci_workflow().jobs, "platform")
  local leg = assert(platform_legs("full")["macos-aarch64"])
  assert(job.name == "macos" and assert(Fs.read("ci/train.tl")):find('pull.head.sha, "macos", true)', 1, true) ~= nil,
    "a train asks for another check than macos.yml's")
  for path, other in pairs(decoded_workflows()) do
    for id, each in pairs(other.jobs) do
      assert(path == DIR .. "/macos.yml" or (id ~= "macos" and each.name ~= "macos"), path .. " has a job named macos")
    end
  end
  assert(assert(Fs.read(DIR .. "/train.yml")):find('"macos"', 1, true) ~= nil, "macos.yml's end starts no train")
  assert(job["runs-on"] == leg["runner"], "another runner")
  assert(map_of(job.env)["TARGET"] == leg["target"] and map_of(job.env)["COSMIC_WORKER"] == leg["leg"], "another leg")
  for _, switch in ipairs({ "COSMIC_CI_REQUIRE_SANDBOX", "COSMIC_CI_DECLARED_KEYS" }) do
    assert(map_of(job.env)[switch] == evaluate(assert(map_of(platform.env)[switch]), leg, "schedule", "refs/heads/main"),
      "another " .. switch)
  end
  for _, phase in ipairs({ "boot", "local-suite", "darwin-suite" }) do
    step_running(job.steps, "cosmic-ci platform " .. phase)
  end
end

--- The check of desktop.yml is the one a train asks for, no other workflow has a job of that name, and main runs its tests for the
--- paths a pull request does. No job of it goes up but after the browser tests.
local function test_the_desktops_check_holds_trains_and_the_deploy()
  local workflow = assert(decoded_workflows()[DIR .. "/desktop.yml"])
  assert(job_of(workflow.jobs, "desktop").name == "desktop" and
      assert(Fs.read("ci/train.tl")):find('pull.head.sha, "desktop", true)', 1, true) ~= nil,
    "a train asks for another check than desktop.yml's")
  for path, other in pairs(decoded_workflows()) do
    for id, each in pairs(other.jobs) do
      assert(path == DIR .. "/desktop.yml" or (id ~= "desktop" and each.name ~= "desktop"), path .. " has a job named desktop")
    end
  end
  assert(assert(Fs.read(DIR .. "/train.yml")):find('"desktop"', 1, true) ~= nil, "desktop.yml's end starts no train")
  local filters = filters_of(workflow["on"])
  assert(table.concat(assert(assert(filters["push"]).paths), " ") == table.concat(assert(assert(filters["pull_request"]).paths), " "),
    "main tests the desktop for other paths than a pull request")
  local text = assert(Fs.read(DIR .. "/desktop.yml"))
  assert(text:find('needs: ["desktop", "site"]', 1, true) ~= nil and text:find('needs: "lay"', 1, true) ~= nil,
    "the desktop goes up with no wait for its tests")
end

--- The check of js.yml is one that a train asks for, and nothing goes up but after it.
local function test_the_check_of_the_javascript_modules_holds_trains_and_the_publish()
  assert(job_of(assert(decoded_workflows()[DIR .. "/js.yml"]).jobs, "js").name == "js" and
      assert(Fs.read("ci/train.tl")):find('pull.head.sha, "js", true)', 1, true) ~= nil, "a train asks for another check than js.yml's")
  for path, other in pairs(decoded_workflows()) do
    for id, each in pairs(other.jobs) do
      assert(path == DIR .. "/js.yml" or (id ~= "js" and each.name ~= "js"), path .. " has a job named js")
    end
  end
  assert(assert(Fs.read(DIR .. "/train.yml")):find('"js"', 1, true) ~= nil, "js.yml's end starts no train")
  assert(job_of(assert(decoded_workflows()[DIR .. "/js.yml"]).jobs, "safari").name == "safari" and
      assert(Fs.read("ci/train.tl")):find('pull.head.sha, "safari", true)', 1, true) ~= nil, "a train asks for no check of Safari")
  local text = assert(Fs.read(DIR .. "/js.yml"))
  local checked, laid = text:find("node js/check.mjs", 1, true), text:find("bin/cosmic pack -o", 1, true)
  assert(text:find('needs: ["release", "js"]', 1, true) ~= nil and checked ~= nil and laid ~= nil and checked < laid, "the modules go up with no wait for their check")
  local older, up = text:find('[ \\"$how\\" != behind ]', 1, true), text:find('"put them at Cloudflare"', 1, true)
  assert(older ~= nil and up ~= nil and older < up, "a run that is started once more names an older version as the latest")
end

local DOWNLOAD <const> = "actions/download-artifact@"
local RETRY_IF <const> = "^steps%.([%w_-]+)%.outcome == 'failure'$"

local function is_download(step: Step): boolean
  local uses = step.uses
  return uses ~= nil and String.starts_with(uses, DOWNLOAD) == true
end

--- A download that fails its job is tried twice. GitHub's artifact service
--- fails a download now and then; on a train each such failure fails
--- every change in it. The first try has an `id` and `continue-on-error: true`. The
--- second try has the same inputs, no `continue-on-error`, and runs `if:
--- steps.<id>.outcome == 'failure'` (after `!cancelled() && ` where the first runs whatever failed), so an artifact that is absent still
--- fails the job. Between them a step with that `if` sleeps and removes
--- what the first try may have left: its `path`, or for a `path` of
--- $RUNNER_TEMP itself (which holds more than the download) exactly the
--- paths its consumer stages. A download that tolerates failure and has no
--- second try (its consumer goes on without it) is not held to this.
local function test_a_gating_download_is_tried_twice()
  local retries = 0
  for file, workflow in pairs(decoded_workflows()) do
    for name, job in pairs(workflow.jobs) do
      local retried: mut {string: integer} = {}
      for i, step in ipairs(job.steps) do
        local where = file .. " " .. name .. " step " .. tostring(i) .. " " .. (step.name or "")
        local first_id = (step["if"] or ""):gsub("^!cancelled%(%) && ", ""):match(RETRY_IF)
        if is_download(step) and first_id ~= nil then
          retries = retries + 1
          assert(step["continue-on-error"] ~= true, where .. ": a second try that tolerates failure passes where the artifact is absent")
          local first, at = step_with_id(job.steps, first_id)
          assert(at < i, where .. ": the first try " .. first_id .. " comes after it")
          assert(is_download(first) and first["continue-on-error"] == true,
            where .. ": " .. first_id .. " is not a download that tolerates its failure")
          assert(first.uses == step.uses, where .. ": " .. first_id .. " is another action")
          assert(assert(Json.encode_any(first.with)) == assert(Json.encode_any(step.with)),
            where .. ": " .. first_id .. " downloads other inputs")
          retried[first_id] = (retried[first_id] or 0) + 1
          local waits = 0
          for k = at + 1, i - 1 do
            local between = assert(job.steps[k])
            if between["if"] == step["if"] and (between.run or ""):find("sleep ", 1, true) ~= nil then
              waits = waits + 1
              local run = assert(between.run)
              local path = param(first, "path")
              assert(String.starts_with(run, 'rm -rf "' .. path .. '"; sleep '), where .. ": the wait does not remove " .. path)
            end
          end
          assert(waits == 1, where .. ": " .. tostring(waits) .. " steps between the tries sleep and clear, under its `if`")
        elseif is_download(step) then
          assert(step["continue-on-error"] == true or job["continue-on-error"] == true, where .. ": no first try; run it first with continue-on-error and an id, then retry it `if: steps.<id>.outcome == 'failure'`")
        end
      end
      for id, count in pairs(retried) do
        assert(count == 1, file .. " " .. name .. ": " .. id .. " has " .. tostring(count) .. " retries")
      end
    end
  end
  assert(retries > 0, "no retried download found: the test reads nothing")
end

--- A pull request runs linux-x86_64's suite in two halves, `check` and `product`; a train those, linux-aarch64's suite and alpine-x86_64's in halves; a push to main `check` and
--- every Linux leg's suite; the daily scheduled run and a manual run of main all four. A leg has the same values whatever the
--- run, every entry sets the same values, and alpine-x86_64,
--- linux-x86_64's runner and target in the alpine image, is the only leg in
--- that image.
local function test_each_kind_of_run_has_its_legs()
  local spelled = assert(Json.to_object(assert(assert(job_of(ci_workflow().jobs, "platform").strategy).matrix)))["include"]
  assert(spelled is string and spelled:match(PLATFORM_CHOICE) == Jobs.platform("pr"),
    "ci.yml spells a pull request's jobs otherwise than ci/jobs.tl")
  local pr, train, push, full = platform_legs("pr"), platform_legs("train"), platform_legs("push"), platform_legs("full")
  assert(names_of(pr) == "check linux-x86_64-1of2 linux-x86_64-2of2 product", "a pull request's legs: " .. names_of(pr))
  assert(names_of(train) == "alpine-x86_64-1of2 alpine-x86_64-2of2 check linux-aarch64 linux-x86_64-1of2 linux-x86_64-2of2 product", "a train's legs: " .. names_of(train))
  -- The product's boot of its own tree (the self-driven fixture's) proves the next pin: the daily run and a manual run
  -- run it, a pull request and a train do not.
  assert(map_of(job_of(ci_workflow().jobs, "platform").env)["COSMIC_CI_SELF_BOOT"] ==
      "${{ (github.event_name == 'pull_request' || " .. ON_TRAIN .. ") && 'skip' || 'run' }}", "a train runs the product's self-boot, or a full run does not")
  local parts <const>: {string: string} = { check = "check", product = "product" }
  for name, job in pairs(train) do
    local part = parts[name] or "suite"
    local leg = assert(full[assert(job["leg"])], name .. " is of no leg a full run has")
    local whole, half = name:match("^(.*)%-(%d)of2$")
    assert(job["part"] == part and job["leg"] == (if part == "suite" then whole or name else "linux-x86_64" end) and
        job["shard"] == (if half == nil then "" else half .. "/2" end),
      name .. " runs " .. tostring(job["part"]) .. " of " .. tostring(job["leg"]))
    for _, key in ipairs({ "runner", "target", "image" }) do
      assert(job[key] == leg[key], "a train runs " .. name .. " on another host: " .. key)
    end
  end
  -- A pull request's jobs are a train's.
  for name, job in pairs(pr) do
    for key, value in pairs(job) do
      assert(assert(train[name])[key] == value, "a pull request runs " .. name .. " otherwise: " .. key)
    end
  end
  for _, legs in ipairs({ push, full }) do
    for name, job in pairs(legs) do
      assert(job["shard"] == "", name .. " runs a share of its suite")
    end
  end
  -- So are a push's, which fills the caches both restore. macOS's are the daily run's to save.
  assert(names_of(push) == "alpine-x86_64 check linux-aarch64 linux-x86_64", "a push's legs: " .. names_of(push))
  for name, job in pairs(push) do
    local half = train[name] == nil
    for key, value in pairs(job) do
      assert((half and (key == "name" or key == "shard")) or assert(train[name] or train[name .. "-1of2"])[key] == value,
        "a push runs " .. name .. " otherwise: " .. key)
    end
  end
  local zig_save = step_named(job_of(ci_workflow().jobs, "platform").steps, "save zig build outputs")
  -- A leg whose assemble fails after its boot (a fixture's limit, #4776) still saves what zig built, apart
  -- (`<vendor>part-`), and a later run restores it and saves the whole entry: else a cold-cache failure repeats on
  -- every run, as linux-aarch64's format-contract did on 20+ pushes.
  -- A run that restored such an entry of its core part and fails again saves none: one entry for a leg red for days.
  assert((zig_save["if"] or ""):find("steps.boot.outcome == 'success' && " ..
      "steps.assemble.outcome == 'failure' && !startsWith(steps.setup.outputs.build-matched-key, " ..
      "format('{0}part-{1}-', steps.setup.outputs.vendor, steps.setup.outputs.core))", 1, true) ~= nil,
    "a leg whose assemble failed after its boot saves no zig build outputs, or saves them again on every red run: " ..
      tostring(zig_save["if"]))
  assert(tostring(with_of(zig_save)["key"]):find("steps.assemble.outcome == 'failure' && format('{0}part-", 1, true) ~=
      nil, "a failed assemble's zig build outputs are saved as the leg's whole entry")
  local zig_restore = step_named(local_action(LEG_SETUP).runs.steps, "restore zig build outputs")
  local restore_keys = tostring(with_of(zig_restore)["restore-keys"])
  local whole_at = restore_keys:find("}}full-${{ steps.names.outputs.core }}-", 1, true)
  local part_at = restore_keys:find("}}part-${{ steps.names.outputs.core }}-", 1, true)
  assert(whole_at ~= nil and part_at ~= nil and whole_at < part_at,
    "a run restores no zig build outputs a failed assemble saved, or prefers them to a whole entry: " .. restore_keys)
  assert(names_of(full) == "alpine-x86_64 linux-aarch64 linux-x86_64 macos-aarch64",
    "a full run's legs: " .. names_of(full))
  -- A branch's manual run runs the full run's legs but macOS, unless it asks for it.
  local dispatch = platform_legs("dispatch")
  assert(names_of(dispatch) == "alpine-x86_64 linux-aarch64 linux-x86_64", "a branch's manual run's legs: " .. names_of(dispatch))
  for name, leg in pairs(dispatch) do
    for _, key in ipairs({ "name", "leg", "part", "shard", "runner", "target", "image" }) do
      assert(leg[key] == assert(full[name])[key], "a branch's manual run runs " .. name .. " otherwise: " .. key)
    end
  end
  local inputs = object_of(object_of(ci_workflow()["on"]["workflow_dispatch"], "workflow_dispatch")["inputs"], "inputs")
  local macos = object_of(inputs["macos"], "the macos input")
  assert(macos["type"] == "boolean" and macos["default"] == false,
    "a manual run cannot ask for macOS, or asks by default")
  local keys <const>: {string} = { "name", "leg", "part", "shard", "runner", "target", "image" }
  for name, leg in pairs(full) do
    local count = 0
    for _ in pairs(leg) do
      count = count + 1
    end
    assert(count == #keys, name .. " sets other values than " .. table.concat(keys, ", "))
    for _, key in ipairs(keys) do
      assert(leg[key] ~= nil, name .. " has no " .. key)
    end
    local alpine = assert(leg["image"]):find("^ghcr%.io/cosmic%-lua/cosmic%-ci%-alpine@sha256:") ~= nil
    assert(alpine == (name == "alpine-x86_64"), name .. "'s image: " .. assert(leg["image"]))
  end
  local alpine = assert(full["alpine-x86_64"])
  assert(alpine["runner"] == "ubuntu-24.04" and alpine["target"] == "x86_64-linux-musl",
    "alpine-x86_64's values: " .. tostring(alpine["runner"]) .. " " .. tostring(alpine["target"]))
  assert(assert(full["macos-aarch64"])["image"] == "", "macos-aarch64 has an image")
  local platform = job_of(ci_workflow().jobs, "platform")
  assert(platform.name == "${{ matrix.name }}" and map_of(platform.env)["COSMIC_WORKER"] == "${{ matrix.leg }}",
    "the legs' names: " .. tostring(platform.name))
  assert(assert(platform.strategy)["fail-fast"] == false, "a failed leg cancels the others")
end

--- The format check's runs: linux-x86_64's, on every run but the daily one.
local FORMAT_RUNS <const> = "matrix.leg == 'linux-x86_64' && " .. CHECK_PART .. " && " ..
  "github.event.schedule != '41 3 * * 1-6'"

--- Where the paths a commit changed, and the base they are read from, are found: a whole leg, `check`, and a pull request's
--- `product`, which picks the checked core's tests by them.
local PATHS_PART <const> = "(matrix.part == 'all' || matrix.part == 'check' || github.event_name == 'pull_request' && matrix.part == 'product')"
local BASE_RUNS <const> = "matrix.leg == 'linux-x86_64' && " .. PATHS_PART .. " && github.event.schedule != '41 3 * * 1-6'"

--- A train runs, before a change lands, the native suite of each Linux leg, the checks and the root tests, and
--- linux-x86_64's assemble and regressions, each part a job. The portable suite, the attestation and the product run in
--- whole legs alone.
local function test_a_train_runs_each_part_in_a_job()
  local jobs = ci_workflow().jobs
  local steps = job_of(jobs, "platform").steps
  for _, step in ipairs(steps) do
    assert((step["if"] or ""):find("github.event_name != 'push'", 1, true) == nil,
      tostring(step.name) .. " is skipped on a train")
  end
  for _, name in ipairs({ "run the product suite from fresh tracked source", "attest the exact executed product bytes",
      "upload the attested product" }) do
    assert(step_named(steps, name)["if"] == WHOLE_LEG, name .. " runs other than in a whole leg")
  end
  assert(step_named(steps, "run runtime, launcher, rebuild, and identity regressions")["if"] == PRODUCT_PART,
    "the regressions run other than in a whole leg or `product`")
  for _, name in ipairs({ "name the built tool for the root tests", "run the root caller's tests as root" }) do
    assert(step_named(steps, name)["if"] == "matrix.leg == 'linux-x86_64' && " .. CHECK_PART,
      name .. " runs other than in a whole leg or `check`")
  end
  for _, name in ipairs({ "checked" }) do
    assert(job_of(jobs, name)["if"] == REF_CHECKED .. " && " .. PR_SKIPS .. " && (github.event_name != 'push' || github.ref != 'refs/heads/main')", name .. " is skipped on a train")
  end
  -- Each job runs its part's phases, as GitHub would choose them.
  local named <const>: {string: Value} = {
    ["runner.os"] = "Linux", ["github.event.schedule"] = "",
    -- Which runs the changed tests in a pull request alone.
    ["steps.merge-base.outputs.sha"] = "base", ["steps.changed.outputs.paths"] = "changed-paths",
    ["steps.boot.outcome"] = "success", ["steps.assemble.outcome"] = "success",
  }
  local want <const>: {string: string} = {
    suite = "boot local-suite darwin-suite",
    product = "boot assemble fixtures",
    check = "boot format",
  }
  for name, leg in pairs(platform_legs("train")) do
    local ran: mut {string} = {}
    for _, step in ipairs(steps) do
      local phase = (step.run or ""):match("cosmic%-ci platform ([%w-]+)")
      local condition = step["if"]
      if phase ~= nil then
        local runs: Value = true
        if condition ~= nil then
          runs = evaluate("${{ " .. condition .. " }}", leg, "push", "refs/heads/train/1", named)
        end
        if runs ~= false and runs ~= "" then ran[#ran + 1] = phase end
      end
    end
    local part = assert(leg["part"])
    local expected = assert(want[part], name .. "'s part " .. part)
    assert(table.concat(ran, " ") == expected, name .. " runs " .. table.concat(ran, " "))
  end
  local suite = step_named(steps, "run release Cosmic's native suite")
  assert(suite["if"] == SUITE_PART,
    "the native suite is skipped on some run: " .. tostring(suite["if"]))
  local format = step_named(steps, "check the tree's format")
  assert(format["if"] == FORMAT_RUNS and map_of(format.env)["COSMIC_CI_FORMAT"] == "run" and
      map_of(job_of(jobs, "platform").env)["COSMIC_CI_FORMAT"] == "skip",
    "the format check runs elsewhere than on linux-x86_64, or in assemble too")
end

--- ci/'s tests are the tree's, run in each leg's suite, so no step or job
--- runs them apart on the pinned driver.
local function test_cis_tests_run_in_the_suites_alone()
  local jobs = ci_workflow().jobs
  local steps = job_of(jobs, "platform").steps
  local base = step_named(steps, "find the base on main")
  assert(base["if"] == BASE_RUNS, "the base is found on other runs than those that read it: " .. tostring(base["if"]))
  local leg_changed = step_with_id(steps, "changed")
  assert(leg_changed["run"] == "cosmic-ci changed-paths" and
      (leg_changed["if"] or ""):find("macos", 1, true) == nil,
    "a leg but linux-x86_64 names the paths changed: " .. tostring(leg_changed["if"]))
  for name, job in pairs(jobs) do
    assert(name ~= "driver", "a job checks the pinned driver apart from the tree's suite")
    for _, s in ipairs(job.steps) do
      local run = s.run or ""
      assert(run:find("cosmic-driver test cosmic_ci", 1, true) == nil and run:find("cosmic-driver test ci", 1, true) == nil and
          run:find("--check-types cosmic_ci", 1, true) == nil and run:find("--check-types ci", 1, true) == nil,
        name .. " runs ci/'s tests on the pinned driver, apart from the tree's suite")
    end
  end
  for _, s in ipairs(steps) do
    assert((s.run or ""):find("check-islands", 1, true) == nil,
      "a step checks the bootstrap's scripts apart from the tree's format, which `cosmic check` already runs on the pinned release")
  end
  assert(step_named(steps, "run release Cosmic's native suite")["if"] == SUITE_PART,
    "the native suite runs in `check` or `product`")
end

--- The terms `condition` ANDs at its top level, outside any parentheses.
local function conjuncts(condition: string): {string}
  local terms: mut {string} = {}
  local depth, start, at = 0, 1, 1
  while at <= #condition do
    local c = condition:sub(at, at)
    if c == "(" then
      depth = depth + 1
    elseif c == ")" then
      depth = depth - 1
    elseif depth == 0 and condition:sub(at, at + 3) == " && " then
      terms[#terms + 1] = condition:sub(start, at - 1)
      start = at + 4
      at = at + 3
    elseif depth == 0 and condition:sub(at, at + 3) == " || " then
      return {}
    end
    at = at + 1
  end
  terms[#terms + 1] = condition:sub(start)
  return terms
end

--- Only main's push and the scheduled runs save a cache (COSMIC_CI_SAVES):
--- every save of ci.yml ANDs it at the top of its own condition, and the
--- driver's action spells it out. Only `carry` and `carry-core`, on main's push, download
--- another run's artifacts: main's caches are all any other run takes from
--- another. Only the jobs that list a train's ref's caches, or find or take
--- a train's artifacts, read `actions`, and none writes it.
local function test_only_main_saves_and_only_its_push_takes_a_trains_artifacts()
  local ci = ci_workflow()
  assert(map_of(ci.env)["COSMIC_CI_SAVES"] == MAIN_SAVES, "the saves' condition: " .. tostring(map_of(ci.env)["COSMIC_CI_SAVES"]))
  for name, job in pairs(ci.jobs) do
    local actions = map_of(job.permissions)["actions"]
    assert(actions == nil or ((name == "jobs" or name == "ci" or name == "carry" or name == "carry-core") and actions == "read"), name .. " holds actions permission")
    for _, step in ipairs(job.steps) do
      local condition = step["if"] or ""
      if (step.uses or ""):find("actions/cache/save@", 1, true) ~= nil then
        local held = false
        for _, term in ipairs(conjuncts(condition)) do
          held = held or term == SAVES
        end
        assert(held, name .. "'s " .. tostring(step.name) .. " saves off main: " .. condition)
      end
      assert(with_of(step)["run-id"] == nil or name == "carry" or name == "carry-core",
        name .. "'s " .. tostring(step.name) .. " takes another run's artifact")
    end
  end
  -- Other workflows run the driver's action too, with no COSMIC_CI_SAVES.
  local saves = 0
  for _, step in ipairs(local_action(DRIVER).runs.steps) do
    if (step.uses or ""):find("actions/cache/save@", 1, true) ~= nil then
      saves = saves + 1
      assert("${{ " .. (step["if"] or "") .. " }}" == MAIN_SAVES:gsub("^%${{ ", "${{ steps.restore.outputs.cache-hit != 'true' && "),
        "the driver's action saves off main: " .. tostring(step["if"]))
    end
  end
  assert(saves == 1, "the driver's action saves " .. tostring(saves) .. " caches")
end

--- What main's push takes of the train that tested its commit (ci/carry.tl): `jobs` finds the train's run on main's push
--- alone, `carry` downloads that run's artifacts and no other's and saves them, and the suites wait for it. The train's
--- suites alone upload them, trimmed, from the very paths the legs restore, since a cache is found only under the path
--- it was saved from. The archive is unpacked apart from the driver, and only the two caches leave its directory.
local function test_mains_push_takes_what_its_train_left()
  local jobs = ci_workflow().jobs
  local gate, carry, platform = job_of(jobs, "jobs"), job_of(jobs, "carry"), job_of(jobs, "platform")
  local ON_MAIN = "github.event_name == 'push' && github.ref == 'refs/heads/main'"
  local find = step_with_id(gate.steps, "train")
  assert(find["if"] == ON_MAIN and find.run == "cosmic-ci carry-find" and map_of(find.env)["GH_TOKEN"] == "${{ github.token }}" and
      map_of(gate.outputs)["train"] == "${{ steps.train.outputs.run }}", "the train's run is found otherwise")
  assert(carry["if"] == REF_CHECKED .. " && " .. ON_MAIN .. " && needs.jobs.outputs.train != ''",
    "carry runs otherwise: " .. tostring(carry["if"]))
  assert(table.concat(needs_of(platform), ",") == "jobs,carry", "a suite starts before what the train left is saved")
  local download = step_with_id(carry.steps, "download")
  assert(is_download(download) and param(download, "pattern") == "carry-${{ matrix.leg }}*" and
      param(download, "path") == "${{ runner.temp }}/carry" and param(download, "run-id") == "${{ needs.jobs.outputs.train }}",
    "carry takes other artifacts")
  local legs: mut {string} = {}
  for name, leg in pairs(platform_legs("train")) do
    if leg["part"] == "suite" and not name:find("%-2of2$") then
      legs[#legs + 1] = assert(leg["leg"], name)
    end
  end
  table.sort(legs)
  local carried: mut {string} = {}
  for _, leg in ipairs(strings_of(assert(assert(carry.strategy).matrix)["leg"], "carry's legs")) do
    carried[#carried + 1] = leg
  end
  table.sort(carried)
  assert(table.concat(legs, ",") == table.concat(carried, ","), "carry takes the legs " .. table.concat(carried, ","))
  -- The paths and names of both caches, as the legs restore them.
  local upload, upload_at = step_named(platform.steps, "upload the verdicts and compiles main takes from this train")
  local _, torn_down_at = step_named(platform.steps, "tear down the leg")
  assert(torn_down_at < upload_at and upload["if"] == "steps.carry.outcome == 'success'" and upload["continue-on-error"] == true,
    "the train uploads otherwise")
  local laid = step_named(carry.steps, "lay the train's caches out where the legs restore them")
  assert(String.starts_with(laid.run or "", 'mv "$JOINED/verdicts" "$JOINED/build-cache" "$RUNNER_TEMP/" && ') and
      map_of(laid.env)["JOINED"] == "${{ steps.keys.outputs.dir }}",
    "carry lays out more than the caches")
  local _, laid_at = step_named(carry.steps, "lay the train's caches out where the legs restore them")
  assert(step_with_id(carry.steps, "keys").run ==
      'cosmic-ci carry-join "${{ matrix.leg }}" "${{ github.sha }}" "$RUNNER_TEMP/carry"', "carry reads other names")
  local restored = param(step_with_id(local_action(LEG_VERDICTS).runs.steps, "verdicts-restore"), "path")
  local compiles = param(step_with_id(platform.steps, "compiles-restore"), "path")
  assert(param(upload, "name") == "carry-${{ matrix.name }}" and
      param(upload, "path") == "${{ runner.temp }}/carry-keys\n" .. restored .. "\n" .. compiles .. "\n",
    "the train uploads other paths than the legs restore")
  for kind, path in pairs({ verdicts = restored, compiles = compiles }) do
    local save, saved_at = step_named(carry.steps, "save the train's " .. kind .. " as main's")
    assert(laid_at < saved_at and param(save, "path") == path and param(save, "key") == "${{ steps.keys.outputs." .. kind .. " }}",
      "carry saves the " .. kind .. " otherwise")
    -- Under the name main's own suite would save it, its save's `key`, and the commit, by which that suite knows it.
    local own = step_named(platform.steps, if kind == "verdicts" then "save test verdicts" else "save compiles and parses" end)
    local named = map_of(step_with_id(platform.steps, "carry").env)
    local matched = if kind == "verdicts" then "steps.verdicts.outputs.matched-key" else "steps.compiles-restore.outputs.cache-matched-key" end
    assert((own["if"] or ""):find(" && !(github.event_name == 'push' && endsWith(" .. matched .. ", github.sha)) && ", 1, true) ~= nil,
      "main's push saves the " .. kind .. " its train left again, or a scheduled run saves none")
    assert(named[kind:upper()] == param(own, "key") .. "-${{ github.sha }}", "the train names its " .. kind .. " otherwise than main")
  end
  -- The trims run where the upload does: on a train's suites, and on what saves.
  local carries = assert(map_of(platform.env)["COSMIC_CI_CARRIES"])
  for name, leg in pairs(platform_legs("train")) do
    assert(evaluate(carries, leg, "push", "refs/heads/train/run-1-1") == (leg["part"] == "suite"), name .. " on a train")
    assert(evaluate(carries, leg, "push", "refs/heads/main") == false and evaluate(carries, leg, "pull_request", "refs/pull/1/merge") == false,
      name .. " uploads off a train")
  end
  for _, id in ipairs({ "compiles-trim", "verdicts-trim" }) do
    local trim = step_with_id(platform.steps, id)
    local held = false
    for _, term in ipairs(conjuncts(trim["if"] or "")) do
      held = held or term == "(" .. SAVES .. " || env.COSMIC_CI_CARRIES == 'true')"
    end
    assert(held, id .. " runs otherwise: " .. tostring(trim["if"]))
  end
end

--- The zig outputs a train built of a vendor part main had none of: its `product` alone uploads them, once its assemble
--- passed. `carry-core`, on main's push, takes that run's artifact and no other's, unpacks one directory of it, and saves
--- it under a name of main's own hashes that only a run off main restores, to the path the legs restore.
local function test_mains_push_saves_the_core_its_train_built_apart()
  local jobs = ci_workflow().jobs
  local carry, platform = job_of(jobs, "carry-core"), job_of(jobs, "platform")
  assert(carry["if"] == job_of(jobs, "carry")["if"], "carry-core runs otherwise: " .. tostring(carry["if"]))
  assert(table.concat(needs_of(carry), ",") == "jobs")
  local pack, pack_at = step_with_id(platform.steps, "core-pack")
  local upload, upload_at = step_named(platform.steps, "upload the zig build outputs main takes from this train")
  local _, assembled_at = step_with_id(platform.steps, "assemble")
  assert(assembled_at < pack_at and pack_at < upload_at, "the train packs before its build ends")
  assert(pack["if"] == ON_TRAIN .. " && matrix.part == 'product' && steps.assemble.outcome == 'success' && " ..
      "steps.setup.outputs.build-matched-key == '' && !startsWith(steps.setup.outputs.other-matched-key, " ..
      "format('train-{0}{1}-', steps.setup.outputs.vendor, steps.setup.outputs.core))",
    "the train packs otherwise: " .. tostring(pack["if"]))
  assert(pack["continue-on-error"] == true and upload["continue-on-error"] == true and
      upload["if"] == "steps.core-pack.outcome == 'success'", "the train's upload fails it, or runs otherwise")
  assert(param(upload, "name") == "core-${{ matrix.leg }}" and param(upload, "path") == "${{ runner.temp }}/zig-build.tar.zst")
  local names = step_with_id(carry.steps, "names")
  assert(names.uses == CACHE_NAMES and param(names, "leg") == "linux-x86_64")
  local download = step_named(carry.steps, "download the train's zig build outputs")
  assert(is_download(download) and param(download, "pattern") == "core-linux-x86_64" and
      param(download, "path") == "${{ runner.temp }}/carry-core" and param(download, "run-id") == "${{ needs.jobs.outputs.train }}",
    "carry-core takes other artifacts")
  local lay = step_with_id(carry.steps, "lay")
  assert((lay.run or ""):find('-xf "$RUNNER_TEMP/carry-core/zig-build.tar.zst" zig-build && ', 1, true) ~= nil,
    "carry-core lays out more than the outputs")
  local setup = local_action(LEG_SETUP).runs.steps
  local own, other = step_with_id(setup, "zig-cache-restore"), step_with_id(setup, "zig-other-restore")
  local save, saves: Step?, integer = nil, 0
  for _, step in ipairs(carry.steps) do
    if (step.uses or ""):find("actions/cache/save@", 1, true) ~= nil then
      save, saves = step, saves + 1
    end
  end
  local saved = assert(save, "carry-core saves nothing")
  -- Nothing where main has an entry of its own by now, which it looks for and does not restore.
  local found = step_with_id(carry.steps, "own")
  local NONE <const> = "steps.own.outputs.cache-matched-key == ''"
  assert(param(found, "path") == param(own, "path") and param(found, "key") == param(own, "key") and
      param(found, "restore-keys") == "${{ steps.names.outputs.vendor }}\n" and with_of(found)["lookup-only"] == true and
      download["if"] == NONE and lay["if"] == NONE, "carry-core saves beside main's own outputs")
  assert(saves == 1 and saved["if"] == SAVES .. " && steps.lay.outputs.laid == 'true'" and
      param(saved, "path") == param(other, "path") and
      param(saved, "key") == "train-${{ steps.names.outputs.vendor }}${{ steps.names.outputs.core }}-${{ github.sha }}",
    "carry-core saves otherwise: " .. tostring(param(saved, "key")))
  -- Off main alone, where main has none of the vendor part: this core's first.
  assert(other["if"] == "github.ref != 'refs/heads/main' && steps.zig-cache-restore.outputs.cache-matched-key == ''" and
      param(other, "restore-keys") == "train-${{ steps.names.outputs.vendor }}${{ steps.names.outputs.core }}-\n" ..
      "train-${{ steps.names.outputs.vendor }}\nzig-build-${{ inputs.leg }}-\n", "a train's outputs are restored otherwise")
  assert((param(own, "key") .. param(own, "restore-keys")):find("train-", 1, true) == nil, "main restores a train's zig outputs")
end

--- A train whose own ref holds a cache runs no job that
--- restores one: each waits on `jobs`, which restores none and fails
--- on such a cache, and runs only where it did not fail.
--- Whether a step that uses `uses` restores a cache: actions/cache, or
--- a local action that does (the driver's, and the leg actions').
local function restores_cache(uses: string): boolean
  return uses:find("actions/cache", 1, true) ~= nil or uses:find("cosmic-driver", 1, true) ~= nil or
    uses == LEG_SETUP or uses == LEG_VERDICTS
end

local function test_a_train_refuses_its_own_refs_caches()
  local jobs = ci_workflow().jobs
  local gate = job_of(jobs, "jobs")
  assert(gate["if"] == PR_SKIPS, "the train's ref's check runs otherwise")
  local checked_at = 0
  for at, step in ipairs(gate.steps) do
    assert(not restores_cache(step.uses or ""),
      "the train's ref's check restores a cache: " .. tostring(step.name))
    if (step.run or ""):find("cosmic-ci ref-caches", 1, true) ~= nil then
      checked_at = at
      assert(step["if"] == ON_TRAIN and step["continue-on-error"] == nil and map_of(step.env)["GH_TOKEN"] == "${{ github.token }}",
        "the train's ref's check passes a job otherwise")
    end
  end
  assert(checked_at > 0, "the train's ref's caches are never checked")
  for name, job in pairs(jobs) do
    local restores = false
    for _, step in ipairs(job.steps) do
      local uses = step.uses or ""
      restores = restores or restores_cache(uses)
    end
    -- The gate restores on no train (below).
    if restores and name ~= "ci" then
      local needs = needs_of(job)
      local waits = false
      for _, each in ipairs(needs) do
        waits = waits or each == "jobs"
      end
      local condition = job["if"] or ""
      local rest = condition:sub(#REF_CHECKED + 1)
      assert(waits and condition:sub(1, #REF_CHECKED) == REF_CHECKED and (rest == "" or rest:sub(1, 4) == " && ") and
          -- An `||` only inside parentheses cannot run the job past the train's ref's check; a
          -- string literal is emptied first, so a parenthesis in one pairs with none outside it.
          ((rest:gsub("'[^']*'", "''")):gsub("%b()", "")):find("||", 1, true) == nil,
        name .. " restores a cache without waiting on the train's ref's check")
    end
  end
  -- The gate, which restores none, lists the ref's caches again once every job has restored its own.
  -- It does so before it reads the jobs' results, so a run that failed is checked too, on a driver no restore wrote.
  local ci = job_of(jobs, "ci")
  local recheck, recheck_at = step_named(ci.steps, "refuse a cache the train's ref saved, after every job")
  local fetch, fetch_at = step_with_id(ci.steps, "driver-fetch")
  local _, passed_at = step_named(ci.steps, "every job passed")
  local action, action_at = step_with_id(ci.steps, "driver")
  assert(recheck["if"] == ON_TRAIN and recheck["continue-on-error"] == nil and
      map_of(recheck.env)["GH_TOKEN"] == "${{ github.token }}" and
      (recheck.run or ""):find("cosmic-ci ref-caches", 1, true) ~= nil and fetch["if"] == "github.event_name == 'pull_request' || " .. ON_TRAIN and
      fetch.run == "sh ../.github/scripts/cosmic-driver.sh gate" and fetch_at < recheck_at and recheck_at < passed_at and
      passed_at < action_at and action["if"] == FULL_RUNS,
    "the gate checks the train's ref's caches otherwise")
  -- That driver is ci/gate.tl, which knows two commands: a step that runs another waits for the whole driver.
  for _, step in ipairs(ci.steps) do
    for word in (step.run or ""):gmatch("cosmic%-ci ([%w-]+)") do
      assert(word == "ref-caches" or word == "unentered-join" or
          (step["if"] or ""):find("github.event_name == 'schedule' || github.event_name == 'workflow_dispatch'", 1, true) ~= nil,
        "the gate runs " .. word .. " on a driver that has no such command: " .. tostring(step["if"]))
    end
  end
  -- On a train the gate restores nothing: each restore it has runs on other events alone.
  for _, step in ipairs(ci.steps) do
    local uses = step.uses or ""
    if restores_cache(uses) then
      assert(step["if"] == FULL_RUNS, "the gate restores on a train: " .. tostring(step.name))
    end
  end
  -- Both list the ref's caches, which takes actions: read.
  assert(map_of(gate.permissions)["actions"] == "read" and map_of(ci.permissions)["actions"] == "read",
    "the train's ref's caches cannot be listed")
end

--- The format check stands on the memo of the tree checks main keeps, apart from the compiles: restored before the check,
--- and, on a run that saves, sealed and saved once the check passed.
local function test_the_format_check_stands_on_mains_memo()
  local steps = job_of(ci_workflow().jobs, "platform").steps
  local _, compiles_at = step_with_id(steps, "compiles-restore")
  local restore, restore_at = step_named(steps, "restore the tree checks' memo")
  local _, format_at = step_with_id(steps, "format")
  local seal, seal_at = step_with_id(steps, "checks-seal")
  local save, save_at = step_named(steps, "save the tree checks' memo")
  assert(compiles_at < restore_at and restore_at < format_at and format_at < seal_at and seal_at < save_at,
    "the memo is made and saved out of order")
  local file = "${{ runner.temp }}/cache/cosmic/build/checks.db"
  -- The memo is apart from the compiles, whose save takes their whole directory.
  assert(param(step_named(steps, "save compiles and parses"), "path") == "${{ runner.temp }}/build-cache")
  assert(seal["if"] == SAVES .. " && steps.format.outcome == 'success'" and
      seal["continue-on-error"] == true and (seal.run or ""):find("cosmic-ci checks-seal \"" .. file .. "\" \"${{ steps.setup.outputs.since }}\"", 1, true) ~= nil,
    "the memo is sealed otherwise: " .. tostring(seal["if"]))
  assert(restore["if"] == FORMAT_RUNS and param(restore, "path") == file and
      param(restore, "key") == "checks-${{ matrix.leg }}-", "the memo's restore: " .. tostring(restore["if"]))
  assert(save["if"] == SAVES .. " && steps.checks-seal.outcome == 'success'" and param(save, "path") == file and
      param(save, "key") == "checks-${{ matrix.leg }}-${{ github.sha }}", "the memo's save: " .. tostring(save["if"]))
end

--- `check` shares linux-x86_64's caches with its suite job, which alone saves them: `check` runs no suite, so what it
--- used of the verdicts and compiles would be saved as the newest, and holds none. A suite job on main's push also
--- assembles, so a train's `product` and checked jobs and the daily run find their cores built.
local function test_check_leaves_the_legs_saves_to_the_suite()
  local steps = job_of(ci_workflow().jobs, "platform").steps
  for _, name in ipairs({ "keep only this run's compiles and parses", "keep only this run's test verdicts",
      "save the pinned zig" }) do
    local condition = step_named(steps, name)["if"] or ""
    assert(condition:find("always() && matrix.part != 'check' && ", 1, true) == 1, name .. " runs in `check`: " .. condition)
  end
  -- A boot alone is never saved as the leg's whole entry, nor as its core's: a later run would match it and save no
  -- whole one. A job whose suite failed skips assemble, so it saves neither.
  for _, name in ipairs({ "save zig build outputs", "collect the zig build outputs of this core" }) do
    local condition = step_named(steps, name)["if"] or ""
    assert(condition:find("steps.assemble.outcome == 'success'", 1, true) ~= nil and
        condition:find("steps.assemble.outcome !=", 1, true) == nil, name .. " saves a boot alone: " .. condition)
  end
  for name, leg in pairs(platform_legs("push")) do
    local assembles = evaluate("${{ " .. assert(step_with_id(steps, "assemble")["if"]) .. " }}", leg, "push", "refs/heads/main")
    assert((assembles ~= false and assembles ~= "") == (name ~= "check"), name .. " assembles otherwise on main's push")
  end
end

--- A manual run of a branch runs the checked suite in six shares at once and the narrowing suite in four, each a job named
--- for its share, which saves no verdicts, and a train the shares ci/train_suites.tl names; every other run runs each whole, as one job: `linux-x86_64-checked`, whose
--- run checks the C functions, which a share cannot (internal/build/test.tl), and `linux-x86_64-checked-narrowing`.
--- Whole, the checked suite took 1738-1749 s of its 1860 s deadline and missed it on slower runners (45557741219);
--- the narrowing suite took 1276 and 1289 s of its 1260 s deadline (#4241, #4245). Each phase keys its
--- verdicts under a worker of its own, and each job's uploads are named for it, so the shares' do not collide.
local function test_a_run_of_a_change_runs_the_checked_phases_in_shares()
  local checked = job_of(ci_workflow().jobs, "checked")
  assert(checked.name == "${{ matrix.name }}", "the checked job is not named for its share")
  local function shares(kind: string, phase: string): string
    local out: mut {string} = {}
    for _, entry in ipairs(legs_of(checked, kind)) do
      if entry["phase"] == phase then
        out[#out + 1] = assert(entry["name"]) .. "=" .. assert(entry["shard"]) .. "=" .. assert(entry["worker"])
      end
    end
    table.sort(out)
    return table.concat(out, " ")
  end
  local dealt: {string: string} = {
    checked = "linux-x86_64-checked-1=1/6=linux-x86_64-checked linux-x86_64-checked-2=2/6=linux-x86_64-checked " ..
      "linux-x86_64-checked-3=3/6=linux-x86_64-checked linux-x86_64-checked-4=4/6=linux-x86_64-checked " ..
      "linux-x86_64-checked-5=5/6=linux-x86_64-checked linux-x86_64-checked-6=6/6=linux-x86_64-checked",
    narrowing = "linux-x86_64-checked-narrowing-1=1/4=linux-x86_64-checked-narrowing " ..
      "linux-x86_64-checked-narrowing-2=2/4=linux-x86_64-checked-narrowing " ..
      "linux-x86_64-checked-narrowing-3=3/4=linux-x86_64-checked-narrowing " ..
      "linux-x86_64-checked-narrowing-4=4/4=linux-x86_64-checked-narrowing",
  }
  local whole: {string: string} = {
    checked = "linux-x86_64-checked==linux-x86_64-checked",
    narrowing = "linux-x86_64-checked-narrowing==linux-x86_64-checked-narrowing",
  }
  for _, phase in ipairs({ "checked", "narrowing" }) do
    -- A manual run of a branch runs a train's shares; the scheduled run and a manual run of main run it whole.
    assert(shares("dispatch", phase) == dealt[phase], "a branch's manual run's shares: " .. shares("dispatch", phase))
    assert(shares("full", phase) == whole[phase], "a full run runs the " .. phase .. " suite in shares: " .. shares("full", phase))
  end
  for _, kind in ipairs({ "train", "full", "dispatch" }) do
    for _, entry in ipairs(legs_of(checked, kind)) do
      assert((entry["phase"] == "checked" and entry["worker"] == "linux-x86_64-checked") or
          (entry["phase"] == "narrowing" and entry["worker"] == "linux-x86_64-checked-narrowing"),
        "a checked job's phase and worker do not match: " .. tostring(entry["phase"]) .. " " .. tostring(entry["worker"]))
    end
  end
  -- A train's jobs come from its commits; one that changes the core has a manual run's jobs of the checked suite.
  local plan = job_of(ci_workflow().jobs, "jobs")
  for _, name in ipairs({ "platform", "checked", "join", "alone", "products" }) do
    assert(map_of(plan.outputs)[name] == "${{ steps.choose.outputs." .. name .. " }}", "the choice of " .. name .. " is lost")
  end
  local choose, choose_at = step_with_id(plan.steps, "choose")
  local base, base_at = step_with_id(plan.steps, "base")
  assert(choose.run == "cosmic-ci jobs" and choose["if"] == nil and choose["continue-on-error"] == nil and
      base.run == "cosmic-ci merge-base" and base["if"] == ON_TRAIN and base_at < choose_at and
      map_of(choose.env)["BASE"] == "${{ steps.base.outputs.sha }}" and map_of(choose.env)["MACOS"] == "${{ inputs.macos }}",
    "a run chooses its jobs otherwise")
  local manual: mut {string: {string: string}} = {}
  for _, entry in ipairs(legs_of(checked, "dispatch")) do
    manual[assert(entry["name"])] = entry
  end
  for _, whole_suite in ipairs({ true, false }) do
    local chosen, trouble = Json.decode(TrainSuites.matrix(2, whole_suite))
    assert(chosen ~= nil, trouble)
    local entries = entries_of(chosen)
    assert(#entries == (if whole_suite then 7 else 2 end), "a train's checked jobs: " .. tostring(#entries))
    for _, entry in ipairs(entries) do
      local phase = assert(entry["phase"])
      local like = manual[assert(entry["name"])] or assert(manual["linux-x86_64-checked-" .. (if phase == "narrowing" then "narrowing-" else "" end) .. "1"])
      for key, value in pairs(like) do
        assert(entry[key] == value or (like["name"] ~= entry["name"] and (key == "name" or key == "shard")),
          "a train runs " .. tostring(entry["name"]) .. " otherwise: " .. key)
      end
      assert(entry["shard"] == "2/4" or (whole_suite and phase == "checked"), "a train runs another share: " .. tostring(entry["shard"]))
    end
  end
  local env = map_of(checked.env)
  assert(env["COSMIC_CI_SHARD"] == "${{ matrix.shard }}" and env["COSMIC_WORKER"] == "${{ matrix.worker }}",
    "the share does not reach the suite, or a share keys its verdicts apart")
  assert(param(step_with_id(checked.steps, "verdicts"), "host") == "${{ matrix.worker }}",
    "a phase restores another phase's verdicts")
  for _, id in ipairs({ "checked-suite", "checked-narrowing" }) do
    local phase = if id == "checked-suite" then "checked" else "narrowing" end
    assert(step_with_id(checked.steps, id)["if"] == "matrix.phase == '" .. phase .. "'", id .. " runs in the other phase")
  end
  assert(step_named(checked.steps, "build the format decoder")["if"] == "matrix.phase == 'checked'",
    "the narrowing phase builds the format decoder")
  -- Else the second build stages the tree again: no failure, 30 s lost.
  assert(step_with_id(checked.steps, "boot").run == "cosmic-ci platform boot ${{ matrix.phase == 'checked' && 'checked' || '' }}" and
      step_with_id(job_of(ci_workflow().jobs, "platform").steps, "boot").run ==
      "cosmic-ci platform boot ${{ matrix.part == 'product' && 'checked' || '' }}",
    "`product` or a checked suite's job boots without the checked core it needs")
  assert(param(step_named(checked.steps, "tear down the leg"), "diagnostics") ==
      "${{ runner.temp }}/cosmic-ci/platform/${{ matrix.phase == 'checked' && 'checked' || 'local' }}-diagnostics",
    "a phase keeps another phase's diagnostics")
  for _, step in ipairs(checked.steps) do
    if step.uses ~= nil and step.uses:find("upload-artifact", 1, true) ~= nil then
      local name = tostring(with_of(step)["name"])
      assert(name:find("${{ matrix.name }}", 1, true) ~= nil, "two shares upload " .. name)
    end
  end
  local trim = step_with_id(checked.steps, "verdicts-trim")
  assert((trim["if"] or ""):find("env.COSMIC_CI_SAVES == 'true'", 1, true) ~= nil, "a share saves verdicts")
end

--- Main's ruleset takes a commit that carries a passing check named `ci`,
--- so only a push reports one: a train's, which runs the full tests on
--- caches its ref cannot have saved, or main's. A pull request's gate and a
--- manual or scheduled run's are named otherwise, and no other job of any
--- workflow is named `ci`.
local function test_only_a_push_reports_the_check_main_requires()
  local ci = ci_workflow()
  local filters = assert(BRANCHES:into(ci["on"]["push"]))
  assert(table.concat(filters.branches or {}, " ") == "main train/**" and filters.tags == nil,
    "a push of another branch, or a tag, runs CI")
  local gate = assert(job_of(ci.jobs, "ci").name, "the gate has no name")
  assert(gate:find("'gate' }}$") ~= nil, "Report.is_join (ci/report.tl) does not know the gate by " .. gate)
  for event, name in pairs({ push = "ci", pull_request = "gate", workflow_dispatch = "gate", schedule = "gate" }) do
    assert(evaluate(gate, {}, event, "refs/heads/train/1") == name, event .. "'s gate is named otherwise")
  end
  for path, workflow in pairs(decoded_workflows()) do
    for name, job in pairs(workflow.jobs) do
      assert(job == job_of(ci.jobs, "ci") or (path == DIR .. "/ci.yml" and name == "ci") or (job.name or name) ~= "ci",
        path .. ": " .. name .. " reports a check named ci")
    end
  end
end

--- Main's runs end, each in turn, so their saves land in commit order; a
--- newer push of any other ref ends the run before it. A manual and a
--- scheduled run have groups of their own.
local function test_no_run_ends_one_of_mains()
  local concurrency = assert(ci_workflow().concurrency)
  assert(concurrency["cancel-in-progress"] == "${{ github.ref != 'refs/heads/main' }}" and
      concurrency["group"] == "${{ github.workflow }}-${{ (github.event_name == 'schedule' || " ..
      "github.event_name == 'workflow_dispatch') && github.event_name || 'run' }}-${{ github.ref }}",
    "the runs share a concurrency group otherwise: " .. tostring(concurrency["group"]))
end

--- The gate (`ci`) needs every job and
--- fails on any that failed or was cancelled, but for a pull request's
--- cancelled run, which skips it. The checked job's suites read as
--- passed on a pull request and a push to main, which skip them. On every
--- run of whole legs it compares their products: a branch's manual run's
--- three, the scheduled and a manual run of main's four (prerelease.yml publishes from the
--- last two).
local function test_the_gate_needs_every_job_and_compares_the_legs_products()
  local jobs = ci_workflow().jobs
  local gate = job_of(jobs, "ci")
  assert(table.concat(needs_of(gate), ",") == "jobs,platform,checked" and
      gate["if"] == "always() && !(cancelled() && github.event_name == 'pull_request')",
    "the gate needs " .. table.concat(needs_of(gate), ","))
  local passed = step_named(gate.steps, "every job passed")
  local env = map_of(passed.env)
  assert(env["RESULT"] == "${{ needs.platform.result }}" and
      env["CHECKED"] == "${{ (github.event_name == 'pull_request' || github.event_name == 'push' && github.ref == 'refs/heads/main') && 'success' || needs.checked.result }}" and
      env["NARROWING"] == nil and
      env["JOBS"] == "${{ github.event_name == 'pull_request' && 'success' || needs.jobs.result }}" and
      env["DRIVER"] == nil and (passed.run or ""):find("DRIVER", 1, true) == nil and
      (passed.run or ""):match("; (%[.*)$") == "[ \"$REF_TYPE\" != tag ] && [ \"$JOBS\" = success ] && " ..
      "[ \"$RESULT\" = success ] && [ \"$CHECKED\" = success ]" and passed["if"] == nil and passed["continue-on-error"] == nil,
    "the gate reads other results, or passes one that failed")
  -- A run on a tag fails, so none on a tag named main reads as main's.
  assert(env["REF_TYPE"] == "${{ github.ref_type }}" and
      (passed.run or ""):find("[ \"$REF_TYPE\" != tag ] && ", 1, true) ~= nil,
    "the gate passes a run on a tag")
  local compare = step_named(gate.steps, "compare the Cosmic bytes executed on every native host")
  -- A train, a pull request and a push run no whole leg, so they have no products to compare.
  assert(compare["if"] == FULL_RUNS and
      map_of(compare.env)["COSMIC_CI_PRODUCTS"] == "${{ needs.jobs.outputs.products }}",
    "the join compares other than whole legs' products: " .. tostring(map_of(compare.env)["COSMIC_CI_PRODUCTS"]))
  local function count(legs: {string: {string: string}}): integer
    local n = 0
    for _ in pairs(legs) do
      n = n + 1
    end
    return n
  end
  assert(count(platform_legs("dispatch")) == 3 and count(platform_legs("full")) == 4, "the runs' legs")
  -- prerelease.yml publishes four lanes, so only from a run of all four:
  -- the scheduled and a manual run of main, never a push. `next` chooses
  -- it from main's runs (ci/prerelease_next_test.tl), so nothing here reads
  -- the run whose end started the workflow.
  local prerelease = assert(decoded_workflows()[DIR .. "/prerelease.yml"])
  local text = assert(Fs.read(DIR .. "/prerelease.yml"))
  assert(text:find("github.event.", 1, true) == nil, "prerelease.yml reads the event that started it")
  -- `next` runs main's ci/ (no ref, so the event's checkout of main's
  -- tip), hourly and after each run of main, and holds no more than it
  -- needs to start and re-run runs.
  local next_job = job_of(prerelease.jobs, "next")
  assert(next_job["if"] == "github.repository == 'cosmic-lua/cosmic'" and #needs_of(next_job) == 0,
    "prerelease.yml's next runs otherwise: " .. tostring(next_job["if"]))
  local held = map_of(next_job.permissions)
  assert(held["contents"] == "read" and held["actions"] == "write", "prerelease.yml's next cannot do its work")
  for name in pairs(held) do
    assert(name == "contents" or name == "actions", "prerelease.yml's next holds " .. name)
  end
  for _, step in ipairs(next_job.steps) do
    assert((step.with or {})["ref"] == nil, "prerelease.yml's next checks out other than main's tip")
  end
  local next_step = step_named(next_job.steps, "start, retry or name a full run of main")
  assert(next_step.run == GATE and next_step.id == "next", "prerelease.yml's next runs " .. tostring(next_step.run))
  for _, name in ipairs({ "run_id", "head_sha", "release" }) do
    assert(map_of(next_job.outputs)[name] == "${{ steps.next.outputs." .. name .. " }}",
      "prerelease.yml's next does not hand on " .. name)
  end
  -- publish follows next alone, where it named a run.
  local publish_job = job_of(prerelease.jobs, "publish")
  assert(publish_job["if"] == "!cancelled() && needs.next.outputs.run_id != ''",
    "prerelease.yml's publish runs other than for a run next named: " .. tostring(publish_job["if"]))
  local needs = needs_of(publish_job)
  assert(#needs == 1 and needs[1] == "next", "prerelease.yml's publish does not follow next")
  local _, ids = text:gsub("needs%.next%.outputs%.run_id }}", "")
  local _, shas = text:gsub("needs%.next%.outputs%.head_sha }}", "")
  -- The publish job reads the run in its three downloads of the products,
  -- and the commit in its concurrency group, its checkout, its stage and
  -- its publish.
  assert(ids == 3 and shas == 4, "prerelease.yml's publish reads other than the run next names: " ..
      tostring(ids) .. " ids, " .. tostring(shas) .. " commits")
  -- The step that stages holds no token, so `next`, which does, names the release.
  local stage_step = step_named(publish_job.steps, "verify and stage the tested product")
  assert(map_of(stage_step.env)["RELEASE_NAME"] == "${{ needs.next.outputs.release }}" and
      map_of(stage_step.env)["GH_TOKEN"] == nil, "prerelease.yml's stage does not take the release's name from next")
  for name in pairs(jobs) do
    assert(name == "jobs" or name == "platform" or name == "checked" or name == "carry" or
        name == "carry-core" or name == "ci",
      "ci.yml has a job " .. name)
  end
end

--- A pull request runs, in four jobs at once, linux-x86_64's native suite, the format check and root tests, and
--- assemble and the regressions, as the train does, so a failure there shows before the change joins one. The format check covers the paths the
--- pull request changed since its merge base with main (`cosmic check --changed`, every check spanning files over the
--- whole tree). The suite stands on main's verdicts. No saved cache, and no other job.
local function test_a_pull_request_runs_the_suites_and_the_light_check()
  local ci = ci_workflow()
  assert(ci["on"]["pull_request"] ~= nil, "a pull request runs nothing")
  local steps = job_of(ci.jobs, "platform").steps
  local want <const>: {string: string} = {
    ["linux-x86_64-1of2"] = "boot local-suite darwin-suite",
    ["linux-x86_64-2of2"] = "boot local-suite darwin-suite",
    check = "boot format changed-types changed-unsandboxed",
    product = "boot assemble fixtures changed-core",
  }
  for name, leg in pairs(platform_legs("pr")) do
    local named <const>: {string: Value} = {
      ["runner.os"] = if leg["image"] == "" then "macOS" else "Linux" end, ["github.event.schedule"] = "",
      ["steps.merge-base.outputs.sha"] = "base", ["steps.changed.outputs.paths"] = "changed-paths",
      ["steps.boot.outcome"] = "success", ["steps.assemble.outcome"] = "success",
    }
    local ran: mut {string} = {}
    for _, step in ipairs(steps) do
      local phase = (step.run or ""):match("cosmic%-ci platform ([%w-]+)")
      if phase ~= nil then
        local runs: Value = true
        if step["if"] ~= nil then
          runs = evaluate("${{ " .. step["if"]! .. " }}", leg, "pull_request", "refs/pull/1/merge", named)
        end
        if runs ~= false and runs ~= "" then ran[#ran + 1] = phase end
      end
    end
    assert(table.concat(ran, " ") == want[name], name .. " runs " .. table.concat(ran, " ") .. " on a pull request")
  end
  assert(step_named(steps, "reach GitHub through the pinned driver")["if"] ==
      "github.event_name == 'pull_request' && matrix.part == 'product'", "GitHub is not reached through the driver once")
  local changed = step_named(steps, "name the paths the commit changed")
  assert(changed["if"] == "matrix.leg == 'linux-x86_64' && " .. PATHS_PART .. " && (github.event_name == 'pull_request' || " ..
      ON_TRAIN .. ") && steps.merge-base.outputs.sha != ''" and map_of(changed.env)["BASE"] == "${{ steps.merge-base.outputs.sha }}" and
      (changed.run or ""):find("cosmic-ci changed-paths", 1, true) ~= nil, "the paths changed are named otherwise")
  for _, name in ipairs({ "check the tree's format", "run the changed tests with type checks",
      "run the changed tests unsandboxed", "run the checked core's tests the change reaches" }) do
    assert(map_of(step_named(steps, name).env)["COSMIC_CI_FORMAT_CHANGED"] == "${{ steps.changed.outputs.paths }}",
      name .. " is not given the paths changed")
  end
  local base = step_named(steps, "find the base on main")
  assert(base["if"] == BASE_RUNS,
    "no base is found on a pull request")
  -- The step fails the job where it finds no base. A pull request for main reads its base from the checkout, so the step is told the branch.
  assert(base["continue-on-error"] == nil, "a run that finds no base goes on to the format check")
  assert(map_of(base.env)["PR_BASE_REF"] == "${{ github.base_ref }}", "the base step is not told the branch a pull request is for")
  -- Both fetch from origin with the checkout's credentials, which git finds only at the checkout's own path
  -- (actions/checkout's `includeIf.gitdir`), so they run before the tree moves.
  local _, moved = step_running(steps, "/place-tree.sh")
  local _, based = step_running(steps, "cosmic-ci merge-base")
  local _, listed = step_running(steps, "cosmic-ci changed-paths")
  local parsers, held = step_running(steps, "bin/wuffs-parsers --check \"$BASE\"")
  assert(based < moved and listed < moved and held < moved, "a step fetches from origin after the tree moved, without the checkout's credentials")
  -- Go, which compiles the Wuffs parsers, is on the host: the leg's container has none.
  assert(parsers["if"] == "matrix.leg == 'linux-x86_64' && (matrix.part == 'all' || matrix.part == 'check') && " ..
      "steps.merge-base.outputs.sha != ''" and parsers.shell == "sh" and parsers["continue-on-error"] == nil and
      map_of(parsers.env)["BASE"] == "${{ steps.merge-base.outputs.sha }}", "the Wuffs parsers are held to their compiler otherwise")
  -- A draft's check is a ready one's, so marking it ready runs nothing again.
  local types = table.concat(filters_of(ci["on"])["pull_request"]!.types or {}, " ")
  assert(types == "opened synchronize reopened", "a pull request's check runs on other events: " ..
      types)
  for _, name in ipairs({ "checked" }) do
    assert(job_of(ci.jobs, name)["if"] == REF_CHECKED .. " && " .. PR_SKIPS .. " && (github.event_name != 'push' || github.ref != 'refs/heads/main')", name .. " runs on a pull request")
  end
end

--- Each share of a suite uploads the C functions its tests did
--- not enter, and the gate joins the lists of a run that holds every
--- share (a pull request's and a train's halves of a native suite; of the checked suite, a train's that changes the core and a
--- manual run's), so a function no test enters fails that run, not the first that runs the suite whole. A red half
--- hides none: its list and the join run whatever failed.
local function test_the_gate_joins_the_shares_c_functions()
  local jobs = ci_workflow().jobs
  local half = step_named(job_of(jobs, "platform").steps, "upload the C functions this half's tests did not enter")
  assert(half["if"] == "!cancelled() && matrix.shard != '' && steps.release-suite.outcome != 'skipped'", tostring(half["if"]))
  assert(map_of(job_of(jobs, "platform").env)["COSMIC_CI_SHARD"] == "${{ matrix.shard }}", "a half runs the whole suite")
  local upload = step_named(job_of(jobs, "checked").steps, "upload the C functions this share's tests did not enter")
  assert(upload["if"] == "matrix.phase == 'checked' && matrix.shard != '' && needs.jobs.outputs.join == 'run'", tostring(upload["if"]))
  assert(with_of(upload)["name"] == "unentered-${{ matrix.name }}", tostring(with_of(upload)["name"]))
  assert(with_of(upload)["overwrite"] == true, "a share's job run again cannot upload its list again")
  for _, key in ipairs({ "name", "path", "overwrite", "retention-days" }) do
    assert(with_of(half)[key] == with_of(upload)[key], "a half uploads its list otherwise: " .. key)
  end
  assert(with_of(half)["if-no-files-found"] == "${{ steps.release-suite.outcome == 'success' && 'error' || 'warn' }}",
    "a half that passed may leave no list")
  local gate = job_of(jobs, "ci").steps
  local download = step_with_id(gate, "unentered-download")
  assert(download["if"] == "!cancelled() && (github.event_name == 'pull_request' || needs.platform.result == 'success' && " ..
      "needs.checked.result == 'success' && (" .. ON_TRAIN .. " || needs.jobs.outputs.join == 'run'))", tostring(download["if"]))
  assert(with_of(download)["pattern"] == "unentered-*", tostring(with_of(download)["pattern"]))
  local join = step_named(gate, "fail for a C function no share entered")
  assert((join["if"] or ""):find("^!cancelled%(%) && ") ~= nil, "a red half hides the C functions no half entered")
  assert(tostring(join.run):find("cosmic-ci unentered-join", 1, true) ~= nil, tostring(join.run))
end

--- prerelease.yml's `attest` job alone holds the OIDC and attestation permissions, and holds nothing else: it follows a
--- publish that succeeded, checks out nothing, and runs only the download of the SHA256SUMS `publish` handed it (tried
--- twice, the wait between the one script) and the attestation over it, each action pinned by commit. No other job of the workflow holds either
--- permission, so the candidate bytes `publish` smokes never run where an OIDC token can be minted.
local function test_prerelease_attests_in_a_job_of_its_own()
  local prerelease = assert(decoded_workflows()[DIR .. "/prerelease.yml"])
  local attest = job_of(prerelease.jobs, "attest")
  local held = map_of(attest.permissions)
  local count = 0
  for _ in pairs(held) do
    count = count + 1
  end
  assert(count == 2 and held["id-token"] == "write" and held["attestations"] == "write", "attest's permissions")
  local needs = needs_of(attest)
  assert(#needs == 1 and needs[1] == "publish", "attest does not follow publish")
  assert(attest["if"] == "!cancelled() && needs.publish.outputs.sums == 'success'", "attest runs where publish handed it no sums")
  assert(#attest.steps == 4, "attest runs other steps than its download, tried twice, and attestation")
  for _, step in ipairs(attest.steps) do
    -- The one script is the wait between the download's two tries (test_a_gating_download_is_tried_twice).
    local run = step.run
    if run ~= nil then
      assert(run == 'rm -rf "${{ runner.temp }}/sums"; sleep 30', "attest runs a script: " .. tostring(step.name))
      continue
    end
    local uses = step.uses or ""
    assert(uses:find("^actions/download%-artifact@" .. string.rep("%x", 40) .. "$") ~= nil or
        uses:find("^actions/attest%-build%-provenance@" .. string.rep("%x", 40) .. "$") ~= nil,
      "attest uses an action other than download-artifact and attest-build-provenance, or one not pinned: " .. uses)
  end
  local fetched = attest.steps[1]!.with or {}
  assert(fetched["name"] == "release-sums" and fetched["run-id"] == nil and fetched["github-token"] == nil,
    "attest downloads other than this run's release-sums")
  assert((attest.steps[4]!.with or {})["subject-checksums"] == tostring(fetched["path"]) .. "/SHA256SUMS",
    "attest signs other than the SHA256SUMS it downloaded")
  -- publish hands it the sums once the release is published or verified, and says so in its output.
  local publish = job_of(prerelease.jobs, "publish")
  local published, handed = 0, 0
  for i, step in ipairs(publish.steps) do
    if step.name == "publish or verify the immutable prerelease" then published = i end
    if (step.with or {})["name"] == "release-sums" then
      handed = i
      assert(step.id == "sums-upload" and (step.with or {})["path"] == "${{ runner.temp }}/release/SHA256SUMS",
        "publish hands attest other than SHA256SUMS")
    end
  end
  assert(published > 0 and handed > published, "publish hands attest the sums before the release is published")
  assert(map_of(publish.outputs)["sums"] == "${{ steps.sums-upload.outcome }}", "publish does not say it handed the sums")
  for name, job in pairs(prerelease.jobs) do
    if name ~= "attest" then
      local perms = map_of(job.permissions)
      assert(perms["id-token"] == nil and perms["attestations"] == nil, name .. " holds the attestation permissions")
    end
  end
  assert(map_of(prerelease.permissions)["id-token"] == nil, "prerelease.yml grants id-token to every job")
end

--- Whether `text` reads a secret other than the run's own token, in any
--- case and spacing GitHub takes.
local function names_a_secret(text: string): boolean
  local left = text:lower():gsub("secrets%s*%.%s*github_token%f[^%w_]", "")
  return left:find("%f[%w_]secrets%f[^%w_]") ~= nil
end

--- A secret is found in every spelling GitHub reads as one.
local function test_a_secret_is_found_however_it_is_written()
  for _, text in ipairs({ "${{ secrets.APP_KEY }}", "${{ SECRETS.app_key }}", "${{ toJson( secrets ) }}",
      "${{ secrets['APP_KEY'] }}", "${{ join(secrets.*) }}", "${{ secrets.github_token_2 }}" }) do
    assert(names_a_secret(text), text)
  end
  assert(not names_a_secret("${{ secrets.github_token }}"))
  assert(not names_a_secret("${{ github.token }}"))
end

--- Only train.yml's `train` job reads the App's key, and desktop.yml's
--- `deploy` and js.yml's `publish` read only Cloudflare's token. The one token the train
--- mints writes this repository's contents and nothing else, and goes to
--- the step that lands. Main moves to any commit whose `ci` check passed,
--- and the App's push to a train/ branch starts the run that reports it:
--- whoever holds that token can land a commit no person saw. A push by the
--- token GitHub gives a job starts no run, but a job that may write
--- checks or statuses could report `ci` itself, so none may.
local function test_only_the_train_holds_the_apps_key()
  local held: mut {string} = {}
  for path, workflow in pairs(decoded_workflows()) do
    assert(not names_a_secret(assert(Json.encode_any(workflow.env or {}))),
      path .. ": its env hands a secret to every job")
    for name, job in pairs(workflow.jobs) do
      local text = assert(Json.encode_any(job))
      if names_a_secret(text) or text:find("create-github-app-token", 1, true) ~= nil then
        held[#held + 1] = path .. " " .. name
      end
      local granted = map_of(job.permissions or workflow.permissions)
      assert(granted["checks"] ~= "write" and granted["statuses"] ~= "write",
        path .. ": job " .. name .. " could report the check main requires")
    end
  end
  table.sort(held)
  assert(table.concat(held, ", ") == DIR .. "/desktop.yml deploy, " .. DIR .. "/js.yml publish, " .. DIR .. "/train.yml train", "jobs that read a secret or mint an App token: " ..
      table.concat(held, ", "))
  local TOKEN <const> = "%${{ secrets%.CLOUDFLARE_API_TOKEN }}"
  for _, one in ipairs({ { "/desktop.yml", "deploy", "put it at Cloudflare" }, { "/js.yml", "publish", "put them at Cloudflare" } }) do
    local job = job_of(assert(decoded_workflows()[DIR .. one[1]!]).jobs, one[2]!)
    local rest, times = assert(Json.encode_any(job)):gsub(TOKEN, "")
    assert(times == 1 and not names_a_secret(rest), one[1]! .. "'s " .. one[2]! .. " reads more than Cloudflare's token, once")
    assert(assert(Json.encode_any((step_named(job.steps, one[3]!)))):find(TOKEN) ~= nil, one[1]! .. " gives the token to another step than the one that needs it")
  end
  local train = job_of(assert(decoded_workflows()[DIR .. "/train.yml"]).jobs, "train")
  local steps = train.steps
  assert(not names_a_secret(assert(Json.encode_any(train.env or {}))), "train.yml's job hands a secret to every step")
  local mint, minted_at = step_named(steps, "mint the whilpbot token")
  for i, step in ipairs(steps) do
    local text = assert(Json.encode_any(step))
    if i ~= minted_at then
      assert(not names_a_secret(text) and text:find("create-github-app-token", 1, true) == nil,
        "train.yml reads the App's key in a second step: " .. tostring(step.name))
    end
    local _, uses = text:lower():gsub("steps%s*[.%[]%s*'?app%f[^%w_]", "")
    assert(uses == (if i == #steps then 1 else 0 end), "train.yml hands the App's token to " .. tostring(step.name))
  end
  assert(map_of(assert(steps[#steps]).env)["PUSH_TOKEN"] == "${{ steps.app.outputs.token }}", "the train's PUSH_TOKEN")
  assert(train.outputs == nil, "train.yml's job hands outputs to others, and one may be the App's token")
  local with = with_of(mint)
  assert(with["repositories"] == "cosmic", "the App's token reaches past this repository")
  assert(with["permission-contents"] == "write", "the App's token cannot push")
  for name, level in pairs(with) do
    assert(name:find("^permission%-") == nil or name == "permission-contents",
      "the App's token holds " .. name .. ": " .. tostring(level))
  end
end
