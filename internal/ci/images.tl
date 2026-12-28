-- Builds and publishes the images in internal/ci/images/ for ci-images.yml. `image-build` builds one image for one
-- architecture and pushes it when PUBLISH is true. `image-publish` joins an image's architectures under one tag and
-- reports the index digest on the run summary.
--
-- A fresh build (when FRESH_FROM is set, in ci-images.yml's weekly run) replaces the Dockerfile's pins with the
-- newest image named by that tag and, for ubuntu, the day's archive snapshot, using its own tag.
--
-- Each command reads its context from the job environment and runs `docker` (found on PATH) from the checkout root
-- (GITHUB_WORKSPACE). Login passes TOKEN on stdin, never in an argument, message or docker environment.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Descriptor = require("internal.ci.descriptor")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Seams = require("internal.ci.seams")
local StepEnv = require("internal.ci.step_env")
local Time = require("cosmic.time")

local record Images
  --- Command result: 0 and "", or docker's failing exit status and an error message.
  record Outcome
    mut code: integer
    mut trouble: string
  end

  --- Inputs for a fresh build that replace the Dockerfile's pins: the base image by digest (`tag@sha256:...`) and the
  --- archive snapshot.
  record Fresh
    base: string
    snapshot: string
  end

  --- The clock a build reads and waits on.
  record Pace
    now_ns: function(): integer
    sleep: function(integer)
  end

  --- Arguments passed to `docker` for each of publish's three commands.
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

--- Returns the image name on GHCR (`ghcr.io/<repository>-ci-<image>`) in lowercase, because GHCR names are lowercase
--- and the repository name may not be.
function Images.name(repository: string, image: string): string
  return (("ghcr.io/" .. repository .. "-ci-" .. image):lower())
end

--- Returns the tag for a build's images: the commit `sha`, followed by `-VARIANT` if `env` sets VARIANT (such as a
--- fresh build's `fresh-<run id>`, so it never takes the pinned build's tag for the same commit).
function Images.tag(env: {string:string}, sha: string): string
  local variant = env["VARIANT"] or ""
  if variant == "" then return sha end
  return sha .. "-" .. variant
end

--- Returns the `docker` arguments to build IMAGE for ARCH from `env`, run from the checkout root. --provenance=false
--- keeps the output a plain image so the index that publish joins holds only the platforms. A `fresh` build passes
--- its base (the Dockerfile's BASE) and snapshot in place of the pins.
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

--- Returns the arguments after `docker` for publish's three commands: logging in (the token goes on stdin, never in
--- the arguments), joining each architecture in the blank-separated `arches` under `name:sha`, and inspecting the
--- resulting index.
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

--- Returns the digest reported by `imagetools inspect`: the second field of the first line whose first field is
--- `Digest:`, as `awk '$1 == "Digest:"'` reads it. Returns nil if no such line is present or if the digest is not a
--- sha256 digest.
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

--- Returns the environment for docker: a copy of `env` without the token, which only login's stdin carries.
local function docker_environment(env: {string:string}): {string:string}
  local out: mut {string:string} = {}
  for name, value in pairs(env) do
    if name ~= "TOKEN" then out[name] = value end
  end
  return out
end

--- Runs `docker words...` from the checkout's root, passing `input` to stdin. Returns 0 on success, or a failing
--- status and an error message on failure. If `capture` is true, returns stdout as well. Stops the command after
--- `limit_ns` if given.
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
  -- Build the label from the words before the first option, which hold no secret.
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

--- Wait durations before each retry of a failed build.
local RETRY_NS <const>: {integer} = { Clock.seconds(30), Clock.seconds(120) }

--- Maximum elapsed time from a build's start for retrying a docker run. The jobs in ci-images.yml end at 20 minutes,
--- and a build with nothing wrong takes under one minute.
local RETRY_UNTIL_NS <const> = Clock.seconds(15 * 60)

--- Elapsed time from a build's start at which a docker run is stopped, so the job reports why it failed before the
--- job's own limit ends it.
local END_NS <const> = Clock.seconds(18 * 60)

local REAL_TIME <const>: Images.Pace = {
  now_ns = Clock.monotonic_ns,
  sleep = function(ns: integer) assert(Clock.sleep(ns)) end,
}

--- Returns how long to wait before retrying a failed run after `made` attempts have failed and `spent_ns` has elapsed
--- since the first attempt began. Returns nil if the run is not retried.
function Images.wait_ns(made: integer, spent_ns: integer): integer?
  local wait = RETRY_NS[made]
  if wait == nil or spent_ns + wait > RETRY_UNTIL_NS then return nil end
  return wait
end

--- Returns the Ubuntu archive snapshot a fresh build installs from: the start of the UTC day containing `now` (in
--- seconds), which the archive holds.
function Images.snapshot_of(now: integer): string
  return (Time.format_date(now * 1000000000):gsub("-", "")) .. "T000000Z"
end

--- Builds one image for one architecture, pushing it when PUBLISH is true. Returns 0 on success, or docker's failing
--- status and an error message on failure.
---
--- If FRESH_FROM names a tag (`alpine:3.24`), the build runs fresh from the digest that tag currently resolves to and
--- today's snapshot. A fresh build requires VARIANT, tags the image with VARIANT's tag, and writes what it built from
--- to the step summary for the edit that moves the pins. Each architecture's job resolves the tag itself, so a tag
--- that moves between jobs gives the joined index two bases; each job's summary line names its own base so the edit
--- can see it.
---
--- Failed docker runs, including resolving FRESH_FROM's tag, are retried at most twice according to
--- [`Images.wait_ns`], using `pace` (which defaults to the real clock). The archive's snapshot service and the
--- registries sometimes fail for minutes at a time. Docker's exit status does not distinguish those failures from a
--- mistake in a Dockerfile, so a broken Dockerfile is built up to three times before it fails.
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

--- Joins one image's architectures, pushed by the run's `publish` jobs, under their shared tag ([`Images.tag`] of
--- GITHUB_SHA). Writes its `name@digest` to `out` and appends it to the step summary. Returns 0 on success, or a
--- failing status and an error message on failure.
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
