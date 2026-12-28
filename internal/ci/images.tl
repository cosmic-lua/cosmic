-- The images internal/ci/images/ holds, built and published for ci-images.yml:
-- `image-build` builds one image for one architecture and pushes it when
-- PUBLISH is true, and `image-publish` joins one image's architectures
-- under one tag and reports the index's digest on the run's summary.
-- A fresh build (FRESH_FROM set, ci-images.yml's weekly run) builds from
-- the newest image that tag names and, for ubuntu, the archive's snapshot
-- of the day, in place of the Dockerfile's pins, under a tag of its own.
-- Each reads its context from the environment the job sets, and runs
-- `docker`, found on PATH, from the checkout's root (GITHUB_WORKSPACE).
-- The login takes TOKEN on its stdin, and in no argument, message or docker
-- environment.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Descriptor = require("internal.ci.descriptor")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Seams = require("internal.ci.seams")
local StepEnv = require("internal.ci.step_env")
local Time = require("cosmic.time")

local record Images
  --- How a command came out: 0 and "", or docker's failing status and why.
  record Outcome
    mut code: integer
    mut trouble: string
  end

  --- What a fresh build builds from in place of the Dockerfile's pins:
  --- the base image by digest (`tag@sha256:...`) and the archive snapshot.
  record Fresh
    base: string
    snapshot: string
  end

  --- The clock a build reads and waits on.
  record Pace
    now_ns: function(): integer
    sleep: function(integer)
  end

  --- The words after `docker` for each of publish's three commands.
  record PublishArgvs
    login: {string}
    create: {string}
    inspect: {string}
  end
end

-- Unlike the rest of the module, whose functions return a failing
-- status, a missing variable raises: it is the workflow's mistake, not
-- docker's.
local required <const> = StepEnv.required

--- The image's name on GHCR: `ghcr.io/<repository>-ci-<image>`, lowercase,
--- since GHCR's names are and the repository's may not be.
function Images.name(repository: string, image: string): string
  return (("ghcr.io/" .. repository .. "-ci-" .. image):lower())
end

--- The tag a build's images go under: the commit `sha`, then `-VARIANT`
--- where `env` names one (a fresh build's `fresh-<run id>`, so it never
--- takes the pinned build's tag of the same commit).
function Images.tag(env: {string:string}, sha: string): string
  local variant = env["VARIANT"] or ""
  if variant == "" then return sha end
  return sha .. "-" .. variant
end

--- The words after `docker` that build the IMAGE for the ARCH `env` names,
--- from the checkout's root. --provenance=false keeps it a plain image, so the
--- index publish joins holds the platforms and nothing else. A `fresh` build
--- passes its base (the Dockerfile's BASE) and snapshot in place of the pins.
function Images.build_argv(env: {string:string}, fresh?: Images.Fresh): {string}
  local repository = required(env, "GITHUB_REPOSITORY")
  local image = required(env, "IMAGE")
  local arch = required(env, "ARCH")
  local sha = required(env, "GITHUB_SHA")
  local snapshot = if fresh ~= nil then fresh.snapshot else required(env, "UBUNTU_SNAPSHOT") end
  local argv: mut {string} = {
    "buildx", "build",
    "--platform", "linux/" .. arch, "--provenance=false",
    "--label", "org.opencontainers.image.source=" ..
      required(env, "GITHUB_SERVER_URL") .. "/" .. repository,
    "--label", "org.opencontainers.image.revision=" .. sha,
    "--build-arg", "UBUNTU_SNAPSHOT=" .. snapshot,
    "--secret", "id=ca,src=/etc/ssl/certs/ca-certificates.crt",
    "--tag", Images.name(repository, image) .. ":" .. Images.tag(env, sha) .. "-" .. arch,
  }
  if fresh ~= nil then
    argv[#argv + 1] = "--build-arg"
    argv[#argv + 1] = "BASE=" .. fresh.base
    argv[#argv + 1] = "--pull"
  end
  if required(env, "PUBLISH") == "true" then argv[#argv + 1] = "--push" end
  argv[#argv + 1] = "internal/ci/images/" .. image
  return argv
end

--- The words after `docker` for each of publish's three commands: the
--- login (the token goes on its stdin, never here), the join of each
--- architecture in the blank-separated `arches` under `name:sha`, and
--- the inspection of the index that join made.
function Images.publish_argvs(name: string, actor: string, sha: string,
                              arches: string): Images.PublishArgvs
  local login: {string} = { "login", "ghcr.io", "-u", actor, "--password-stdin" }
  local create: mut {string} = { "buildx", "imagetools", "create", "--tag",
    name .. ":" .. sha }
  for arch in arches:gmatch("[^ \t\n]+") do
    create[#create + 1] = name .. ":" .. sha .. "-" .. arch
  end
  local inspect: {string} = { "buildx", "imagetools", "inspect", name .. ":" .. sha }
  return { login = login, create = create, inspect = inspect }
end

--- The digest `imagetools inspect` reports: the second field of the first
--- line whose first is `Digest:`, as `awk '$1 == "Digest:"'` reads it,
--- and nil unless it is a sha256 one.
function Images.digest(output: string): string?
  for line in output:gmatch("[^\n]*") do
    local first, second = line:match("^[ \t]*([^ \t]+)[ \t]*([^ \t]*)")
    if first == "Digest:" and second ~= nil then
      if second:sub(1, 7) == "sha256:" then return second end
      return nil
    end
  end
  return nil
end

--- The environment docker runs in: the job's, less the token, which only
--- the login's stdin carries.
local function docker_environment(env: {string:string}): {string:string}
  local out: mut {string:string} = {}
  for name, value in pairs(env) do
    if name ~= "TOKEN" then out[name] = value end
  end
  return out
end

--- Runs `docker words...` from the checkout's root, and returns 0, or a
--- failing status and why; `input` goes to its stdin, and `capture`
--- makes it return its stdout as well. It is ended after `limit_ns`,
--- where given.
local function docker(env: {string:string}, words: {string},
                      input?: string, capture?: boolean, limit_ns?: integer): integer, string, string
  local found, missing = Proc.find("docker", env["PATH"])
  if found == nil then return 127, "docker: " .. tostring(missing), "" end
  -- A relative PATH entry names docker from the driver's cwd, not the
  -- checkout's root it runs in.
  found = assert(Fs.absolute(found))
  local argv: mut {string} = { found }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local cwd = required(env, "GITHUB_WORKSPACE")
  local options: Child.Options
  if capture == true then
    options = { timeout_ns = limit_ns or Child.FOREVER, cwd = cwd, env = docker_environment(env), input = input, stdout = "capture" }
  else
    options = { timeout_ns = limit_ns or Child.FOREVER, cwd = cwd, env = docker_environment(env), input = input }
  end
  -- Named by the words before its first option, which hold no secret.
  local label = "docker"
  for i = 1, 3 do
    local word = words[i]
    if word == nil or word:sub(1, 1) == "-" then break end
    label = label .. " " .. word
  end
  local result, trouble = Child.run(argv, options)
  if result == nil then return 1, label .. ": " .. tostring(trouble), "" end
  if result.ok then return 0, "", result.stdout or "" end
  if result.timed_out then return 1, label .. ": timed out", "" end
  if result.signal then
    return Child.shell_status(result), label .. ": signal " .. tostring(result.signal), ""
  end
  local code = Child.shell_status(result)
  return code, label .. ": exit " .. tostring(code), ""
end

--- How long a failed build waits before it is made again, each time it is.
local RETRY_NS <const>: {integer} = { Clock.seconds(30), Clock.seconds(120) }

--- The last moment of a build's work, from its start, that a docker run
--- may be made again: ci-images.yml's jobs end at 20 minutes, and a build
--- with nothing wrong takes under one.
local RETRY_UNTIL_NS <const> = Clock.seconds(15 * 60)

--- The moment of a build's work, from its start, that a docker run is
--- ended at, so that the job says why it failed before its own limit ends
--- it.
local END_NS <const> = Clock.seconds(18 * 60)

local REAL_TIME <const>: Images.Pace = {
  now_ns = Clock.monotonic_ns,
  sleep = function(ns: integer) assert(Clock.sleep(ns)) end,
}

--- How long to wait before a failed run is made again, where `made` runs
--- have failed and `spent_ns` has passed since the first began, or nil
--- where it is not made again.
function Images.wait_ns(made: integer, spent_ns: integer): integer?
  local wait = RETRY_NS[made]
  if wait == nil or spent_ns + wait > RETRY_UNTIL_NS then return nil end
  return wait
end

--- The snapshot of the Ubuntu archive a fresh build installs from: the
--- start of the UTC day `now` (seconds) falls in, which the archive holds.
function Images.snapshot_of(now: integer): string
  return (Time.format_date(now * 1000000000):gsub("-", "")) .. "T000000Z"
end

--- Builds one image for one architecture, pushing it when PUBLISH is
--- true: 0, or docker's failing status and why. Where FRESH_FROM names a
--- tag (`alpine:3.24`), it builds fresh: from the image that tag names now,
--- by its digest, and today's snapshot, under VARIANT's tag, which it
--- requires, and says on the step summary what it built from, for the edit
--- that moves the pins to it. Each architecture's job resolves the tag
--- itself, so a tag that moves between them gives the joined index two
--- bases; each job's summary line names its own, so the edit can see it.
---
--- A docker run that fails, the look at FRESH_FROM's tag too, is made
--- again, twice at most, as [`Images.wait_ns`] says, on the clock `pace`
--- (the real one where nil): the archive's snapshot service and the
--- registries fail for minutes at times. Docker's status does not tell
--- that from a mistake in a Dockerfile, which is so built up to three
--- times before it is refused.
function Images.build(env: {string:string}, pace?: Images.Pace): Images.Outcome
  local clock = pace or REAL_TIME
  local began = clock.now_ns()
  local function insisted(words: {string}, capture: boolean): integer, string, string
    local function run(): integer, string, string
      return docker(env, words, nil, capture, math.max(END_NS - (clock.now_ns() - began), 1))
    end
    local code, trouble, report = run()
    local made = 1
    -- 127: there is no docker, now or later.
    while code ~= 0 and code ~= 127 do
      local wait = Images.wait_ns(made, clock.now_ns() - began)
      if wait == nil then break end
      local _, _ = Seams.calls().fs_put(Descriptor.stderr, "images: " .. trouble .. "; trying again in " ..
          tostring(wait // Clock.seconds(1)) .. " s\n")
      clock.sleep(wait)
      made = made + 1
      code, trouble, report = run()
    end
    return code, trouble, report
  end
  local from = env["FRESH_FROM"] or ""
  local fresh: Images.Fresh? = nil
  if from ~= "" then
    local _ = required(env, "VARIANT")
    local code, trouble, report = insisted({ "buildx", "imagetools", "inspect", from }, true)
    if code ~= 0 then return { code = code, trouble = trouble } end
    local digest = Images.digest(report)
    if digest == nil then return { code = 1, trouble = "no digest for " .. from } end
    fresh = { base = from .. "@" .. digest, snapshot = Images.snapshot_of(Clock.now_ns() // 1000000000) }
  end
  local code, trouble = insisted(Images.build_argv(env, fresh), false)
  if code ~= 0 or fresh == nil then return { code = code, trouble = trouble } end
  local image = required(env, "IMAGE")
  local said = image .. " " .. required(env, "ARCH") .. ": built fresh from `" .. fresh.base .. "`"
  if image == "ubuntu" then said = said .. ", Ubuntu snapshot `" .. fresh.snapshot .. "`" end
  local appended, append_trouble = StepEnv.summary(env, said .. "\n")
  if not appended then return { code = 1, trouble = append_trouble } end
  return { code = 0, trouble = "" }
end

--- Joins one image's architectures, which the run's `publish` jobs pushed,
--- under the tag they share ([`Images.tag`] of GITHUB_SHA), writes its
--- `name@digest` to `out`, and appends it to the step summary: 0, or a
--- failing status and why.
function Images.publish(env: {string:string}, out: integer): Images.Outcome
  local image = required(env, "IMAGE")
  local name = Images.name(required(env, "GITHUB_REPOSITORY"), image)
  local sha = Images.tag(env, required(env, "GITHUB_SHA"))
  -- Checked before the push starts, not when the summary is written.
  local _ = required(env, "GITHUB_STEP_SUMMARY")
  local token = required(env, "TOKEN")
  local argvs = Images.publish_argvs(name,
    required(env, "GITHUB_ACTOR"), sha, required(env, "ARCHES"))
  local code, trouble = docker(env, argvs.login, token .. "\n")
  if code ~= 0 then return { code = code, trouble = trouble } end
  code, trouble = docker(env, argvs.create)
  if code ~= 0 then return { code = code, trouble = trouble } end
  local report: string
  code, trouble, report = docker(env, argvs.inspect, nil, true)
  if code ~= 0 then return { code = code, trouble = trouble } end
  local digest = Images.digest(report)
  if digest == nil then return { code = 1, trouble = "no digest for " .. name .. ":" .. sha } end
  local reference = name .. "@" .. digest
  local seams = Seams.calls()
  local put, put_trouble = seams.fs_put(out, reference .. "\n")
  if not put then return { code = 1, trouble = put_trouble } end
  local appended, append_trouble = StepEnv.summary(env,
    image .. ": `" .. reference .. "`\n")
  if not appended then return { code = 1, trouble = append_trouble } end
  return { code = 0, trouble = "" }
end

local function command(name: string, argv: {string},
                       run: function({string:string}): Images.Outcome): integer
  local seams = Seams.calls()
  if #argv > 0 then
    local _, _ = seams.fs_put(Descriptor.stderr, "cosmic-ci " .. name .. ": takes no arguments\n")
    return 2
  end
  local outcome = run(seams.env_all())
  if outcome.code ~= 0 then
    local _, _ = seams.fs_put(Descriptor.stderr, name .. ": " .. outcome.trouble .. "\n")
  end
  return outcome.code
end

function Images.build_command(argv: {string}): integer
  return command("image-build", argv, function(env: {string:string}): Images.Outcome
    return Images.build(env)
  end)
end

function Images.publish_command(argv: {string}): integer
  return command("image-publish", argv, function(env: {string:string}): Images.Outcome
    return Images.publish(env, Descriptor.stdout)
  end)
end

return Images
