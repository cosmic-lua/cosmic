--- Which jobs each kind of run has, against a git that answers from a
--- table and an output kept in a list; no test runs the host's git.
local ChangedPaths = require("internal.ci.changed_paths")
local StepFake = require("internal.ci.step_fake")
local Jobs = require("internal.ci.jobs")

--- What `jobs` says to $GITHUB_OUTPUT in `env`, by name, and its status. A
--- train's HEAD names the share 2/4 and changed nothing.
local function chosen(env: {string:string}): {string:string}, integer
  local fake = StepFake.new()
  local code = Jobs.choose(env, fake.step, function(argv: {string}, _seconds: integer): ChangedPaths.Ran
    return { ok = true, output = if argv[1] == "log" then "Fix\n\nChecked-share: 2/4\nLanded-from: #1 at aa1\n" else "" end }
  end)
  local out: mut {string:string} = {}
  for _, line in ipairs(fake.outputs) do
    local name, value = line:match("^(%w+)=(.*)$")
    assert(name ~= nil and value ~= nil and out[name] == nil, line)
    out[name] = value
  end
  return out, code
end

--- The names in the matrix `json`, in its order.
local function names_of(json: string?): string
  local out: mut {string} = {}
  for name in (json or ""):gmatch('{"name": "([^"]+)"') do
    out[#out + 1] = name
  end
  return table.concat(out, " ")
end

local function test_each_kind_of_run_has_its_jobs()
  local suites = "linux-x86_64-checked linux-x86_64-checked-narrowing"
  local shares = "linux-x86_64-checked-1 linux-x86_64-checked-2 linux-x86_64-checked-3 linux-x86_64-checked-4 linux-x86_64-checked-5 linux-x86_64-checked-6 " ..
    "linux-x86_64-checked-narrowing-1 linux-x86_64-checked-narrowing-2 linux-x86_64-checked-narrowing-3 linux-x86_64-checked-narrowing-4"
  local linux = "linux-x86_64 linux-aarch64 alpine-x86_64"
  local record Case
    event: string
    ref: string
    macos?: string
    platform: string
    checked: string
    products?: string
    join?: string
  end
  local cases <const>: {Case} = {
    { event = "push", ref = "refs/heads/main", platform = "linux-x86_64 check linux-aarch64 alpine-x86_64", checked = "" },
    { event = "push", ref = "refs/heads/train/run-5-1", platform = "linux-x86_64-1of2 linux-x86_64-2of2 check product linux-aarch64 alpine-x86_64-1of2 alpine-x86_64-2of2",
      checked = "linux-x86_64-checked-2of4 linux-x86_64-checked-narrowing-2of4" },
    { event = "schedule", ref = "refs/heads/main", platform = linux .. " macos-aarch64 macos-aarch64-product", checked = suites, products = "4" },
    { event = "workflow_dispatch", ref = "refs/heads/main", macos = "false", platform = linux .. " macos-aarch64 macos-aarch64-product", checked = suites, products = "4" },
    { event = "workflow_dispatch", ref = "refs/heads/a", macos = "false", platform = linux, checked = shares, products = "3", join = "run" },
    { event = "workflow_dispatch", ref = "refs/heads/a", macos = "true", platform = linux .. " macos-aarch64 macos-aarch64-product", checked = shares, products = "4", join = "run" },
    -- Main is the branch, no tag named for it.
    { event = "workflow_dispatch", ref = "refs/tags/main", macos = "false", platform = linux, checked = shares, products = "3", join = "run" },
  }
  for _, case in ipairs(cases) do
    local out, code = chosen({ GITHUB_EVENT_NAME = case.event, GITHUB_REF = case.ref, MACOS = case.macos or "", BASE = ("a1"):rep(20) })
    local where = case.event .. " " .. case.ref .. " " .. (case.macos or "") .. ": "
    assert(code == 0, where .. tostring(code))
    assert(names_of(out["platform"]) == case.platform, where .. names_of(out["platform"]))
    assert(names_of(out["checked"]) == case.checked, where .. names_of(out["checked"]))
    assert(out["products"] == case.products and out["join"] == case.join, where .. tostring(out["products"]) .. " " .. tostring(out["join"]))
  end
end

--- A run on an event ci.yml's `jobs` does not run on fails, rather than guess its jobs.
local function test_another_event_has_no_jobs()
  for _, event in ipairs({ "pull_request", "merge_group", "" }) do
    local out, code = chosen({ GITHUB_EVENT_NAME = event, GITHUB_REF = "refs/heads/main" })
    assert(code == 1 and next(out) == nil, event)
  end
end
