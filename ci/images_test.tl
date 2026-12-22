local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Descriptor = require("ci.descriptor")
local Images = require("ci.images")
local Maps = require("ci.maps")
local Seams = require("ci.seams")
local Test = require("cosmic.test")

Test.policy{
  profiles = { "system" },
}

local function words(list: {string}): string
  return table.concat(list, " ")
end

local function test_name_is_lowercase()
  assert(Images.name("Cosmic-Lua/Cosmic", "Ubuntu") ==
      "ghcr.io/cosmic-lua/cosmic-ci-ubuntu")
end

local function build_env(publish: string): {string:string}
  return {
    GITHUB_REPOSITORY = "Owner/Repo", GITHUB_SERVER_URL = "https://github.com",
    GITHUB_SHA = "abc123", IMAGE = "ubuntu", ARCH = "arm64",
    UBUNTU_SNAPSHOT = "20260924T120000Z", PUBLISH = publish,
  }
end

local build_words <const> = "buildx build --platform linux/arm64 " ..
  "--provenance=false " ..
  "--label org.opencontainers.image.source=https://github.com/Owner/Repo " ..
  "--label org.opencontainers.image.revision=abc123 " ..
  "--build-arg UBUNTU_SNAPSHOT=20260924T120000Z " ..
  "--secret id=ca,src=/etc/ssl/certs/ca-certificates.crt " ..
  "--tag ghcr.io/owner/repo-ci-ubuntu:abc123-arm64"

local function test_build_argv_pushes_only_when_publishing()
  local built = Images.build_argv(build_env("false"))
  assert(words(built) == build_words .. " ci/images/ubuntu", words(built))
  local pushed = Images.build_argv(build_env("true"))
  assert(words(pushed) == build_words .. " --push ci/images/ubuntu", words(pushed))
  -- One word each, as the shell quoted them.
  assert(#pushed == 17 and pushed[7] ==
      "org.opencontainers.image.source=https://github.com/Owner/Repo")
end

local function test_build_argv_refuses_missing_context()
  local env = Maps.without(build_env("false"), { "UBUNTU_SNAPSHOT" })
  Test.raises(function() Images.build_argv(env) end, "UBUNTU_SNAPSHOT")
end

local function test_publish_argvs_join_each_arch()
  local argvs = Images.publish_argvs("ghcr.io/o/r-ci-ubuntu",
    "actor", "abc", " amd64  arm64 ")
  local login, create, inspect = argvs.login, argvs.create, argvs.inspect
  assert(words(login) == "login ghcr.io -u actor --password-stdin")
  assert(words(create) == "buildx imagetools create --tag ghcr.io/o/r-ci-ubuntu:abc " ..
      "ghcr.io/o/r-ci-ubuntu:abc-amd64 ghcr.io/o/r-ci-ubuntu:abc-arm64", words(create))
  assert(words(inspect) == "buildx imagetools inspect ghcr.io/o/r-ci-ubuntu:abc")
end

local inspect_output <const> = [[
Name:      ghcr.io/o/r-ci-ubuntu:abc
MediaType: application/vnd.oci.image.index.v1+json
Digest:    sha256:0123abcd

Manifests:
  Name:      ghcr.io/o/r-ci-ubuntu:abc@sha256:feed
  Digest:    sha256:ignored
]]

local function test_digest_is_the_first_digest_line()
  assert(Images.digest(inspect_output) == "sha256:0123abcd")
  assert(Images.digest("  Digest: sha256:indented extra\n") == "sha256:indented")
  assert(Images.digest("Digest: md5:nope\nDigest: sha256:late\n") == nil)
  assert(Images.digest("Digest:\n") == nil)
  assert(Images.digest("XDigest: sha256:x\n") == nil)
  assert(Images.digest("") == nil)
end

--- A count a stand-in keeps.
local record Count
  mut value: integer
end

--- A `docker` that records each call's cwd, argv (one bracketed word
--- each) and, for a login, stdin, prints FAKE_INSPECT for inspect, and
--- exits FAKE_STATUS from the subcommand named FAKE_FAIL, or, where that is
--- "stay", never ends by itself.
local fake_docker <const> = [[#!/bin/sh
{
  printf 'cwd %s\n' "$(pwd)"
  printf 'argv'
  for word in "$@"; do printf ' [%s]' "$word"; done
  printf '\n'
  printf 'token %s\n' "${TOKEN-unset}"
} >> "$FAKE_LOG"
case "$1" in login) printf 'stdin %s\n' "$(cat)" >> "$FAKE_LOG" ;; esac
case "$1 $2 $3" in "$FAKE_FAIL"*)
  if [ "$FAKE_STATUS" = stay ]; then exec sleep 60; fi
  exit "$FAKE_STATUS" ;;
esac
case "$2 $3" in "imagetools inspect") printf '%s' "$FAKE_INSPECT" ;; esac
exit 0
]]

local function fake(tmp: string): {string:string}
  local bin, workspace = tmp .. "/bin", tmp .. "/workspace"
  assert(Fs.mkdirs(bin))
  assert(Fs.mkdirs(workspace))
  assert(Fs.write(bin .. "/docker", fake_docker, 0x1ed))
  return {
    PATH = bin .. ":/usr/bin:/bin", FAKE_LOG = tmp .. "/log",
    FAKE_INSPECT = inspect_output, FAKE_FAIL = "none", FAKE_STATUS = "0",
    GITHUB_WORKSPACE = workspace, GITHUB_REPOSITORY = "Owner/Repo",
    GITHUB_SERVER_URL = "https://github.com", GITHUB_SHA = "abc123",
    GITHUB_ACTOR = "actor", GITHUB_STEP_SUMMARY = tmp .. "/summary",
  }
end

local function read(path: string): string
  return (assert(Fs.read(path)))
end

--- `Images.publish(env, out)` with a raise caught: its outcome, or code -1
--- and what was raised as the trouble.
local function joined(env: {string:string}, out: integer): Images.Outcome
  local held: Images.Outcome = { code = -1, trouble = "" }
  local ok, raised = pcall(function()
    local outcome = Images.publish(env, out)
    held.code, held.trouble = outcome.code, outcome.trouble
  end)
  if not ok then held.trouble = tostring(raised) end
  return held
end

local function test_build_runs_docker_from_the_checkout(tmp: string)
  local env = Maps.with(fake(tmp), build_env("true"))
  local outcome = Images.build(env)
  local code, trouble = outcome.code, outcome.trouble
  assert(code == 0, trouble)
  local bracketed = build_words:gsub("[^ ]+", "[%0]")
  local cwd = "cwd " .. assert(Fs.absolute(assert(env["GITHUB_WORKSPACE"]))) .. "\n"
  assert(read(assert(env["FAKE_LOG"])) == cwd ..
      "argv " .. bracketed .. " [--push] [ci/images/ubuntu]\ntoken unset\n",
    read(assert(env["FAKE_LOG"])))
end

--- A build's clock that moves only as `sleep` is called, by the wait and `extra_ns` more, and calls `slept` then.
local function paced(waited: mut {integer}, extra_ns: integer, slept?: function()): Images.Pace
  local at: Count = { value = 0 }
  return {
    now_ns = function(): integer return at.value end,
    sleep = function(ns: integer)
      waited[#waited + 1] = ns
      at.value = at.value + ns + extra_ns
      if slept ~= nil then slept() end
    end,
  }
end

--- How often the fake docker of `env` ran a build.
local function builds(env: {string:string}): integer
  local _, ran = read(assert(env["FAKE_LOG"])):gsub("argv %[buildx%] %[build%]", "")
  return ran
end

local function test_a_build_that_keeps_failing_fails_with_docker(tmp: string)
  local env = Maps.with(Maps.with(fake(tmp), build_env("false")),
    { FAKE_FAIL = "buildx build", FAKE_STATUS = "3" })
  local waited: mut {integer} = {}
  local outcome = Images.build(env, paced(waited, 0))
  local code, trouble = outcome.code, outcome.trouble
  assert(code == 3 and trouble == "docker buildx build: exit 3", trouble)
  assert(builds(env) == 3, tostring(builds(env)))
  assert(table.concat(waited, " ") == tostring(Clock.seconds(30)) .. " " .. tostring(Clock.seconds(120)), table.concat(waited, " "))
end

--- A run is made again only where a build with nothing wrong would still end before the job's 20 minutes are up.
local function test_a_failed_run_is_made_again_only_while_the_job_has_time()
  local minute = Clock.seconds(60)
  assert(Images.wait_ns(1, 0) == Clock.seconds(30) and Images.wait_ns(2, 0) == Clock.seconds(120))
  assert(Images.wait_ns(3, 0) == nil)
  -- 10 minutes: what a build took to fail on a snapshot service that refused each package.
  assert(Images.wait_ns(1, 10 * minute) == Clock.seconds(30))
  assert(Images.wait_ns(2, 13 * minute) == Clock.seconds(120))
  assert(Images.wait_ns(2, 13 * minute + 1) == nil and Images.wait_ns(1, 15 * minute) == nil)
end

--- Once 15 minutes have gone, a build that failed is not made again, and one that still runs at 18 is ended.
local function test_a_build_keeps_to_its_time(tmp: string)
  local env: mut {string:string} = {}
  for name, value in pairs(Maps.with(Maps.with(fake(tmp), build_env("false")),
      { FAKE_FAIL = "buildx build", FAKE_STATUS = "3" })) do
    env[name] = value
  end
  local waited: mut {integer} = {}
  local outcome = Images.build(env, paced(waited, Clock.seconds(14 * 60)))
  assert(outcome.code == 3 and #waited == 1 and builds(env) == 2, outcome.trouble)
  waited = {}
  -- The second run begins with 200 ms left, and does not end by itself.
  outcome = Images.build(env, paced(waited, Clock.seconds(18 * 60 - 30) - Clock.ms(200),
    function() env["FAKE_STATUS"] = "stay" end))
  assert(outcome.code == 1 and outcome.trouble == "docker buildx build: out of time", outcome.trouble)
  assert(#waited == 1, tostring(#waited))
end

--- Each docker run of a fresh build, failing once: made again with the same words, and one summary line.
local function test_a_run_that_fails_once_is_made_again(tmp: string)
  for i, failing in ipairs({ "buildx build", "buildx imagetools" }) do
    local dir = tmp .. "/" .. tostring(i)
    local env: mut {string:string} = {}
    for name, value in pairs(Maps.with(Maps.with(fake(dir), build_env("true")), { FAKE_FAIL = failing,
        FAKE_STATUS = "1", FRESH_FROM = "ubuntu:24.04", VARIANT = "fresh-42" })) do
      env[name] = value
    end
    local waited: mut {integer} = {}
    local outcome = Images.build(env, paced(waited, 0, function() env["FAKE_FAIL"] = "none" end))
    assert(outcome.code == 0, outcome.trouble)
    local ran: mut {string} = {}
    for line in read(assert(env["FAKE_LOG"])):gmatch("argv [^\n]+") do
      ran[#ran + 1] = line
    end
    assert(#waited == 1 and #ran == 3, table.concat(ran, "\n"))
    assert(ran[2] == ran[if i == 1 then 3 else 1 end], table.concat(ran, "\n"))
    local _, lines = read(assert(env["GITHUB_STEP_SUMMARY"])):gsub("\n", "")
    assert(lines == 1, read(assert(env["GITHUB_STEP_SUMMARY"])))
  end
end

--- What ci-images-publish.yml's step sees: a workflow_run in main's
--- context, whose GITHUB_SHA is main's head, which may be past the
--- commit whose images it joins (SOURCE_COMMIT).
local function publish_env(tmp: string): {string:string}
  return Maps.with(fake(tmp), { IMAGE = "Ubuntu", ARCHES = "amd64 arm64", TOKEN = "s3cret-token",
    SOURCE_COMMIT = "abc123", GITHUB_SHA = "main-head" })
end

local function test_publish_joins_and_reports_the_digest(tmp: string)
  local env = publish_env(tmp)
  assert(Fs.write(assert(env["GITHUB_STEP_SUMMARY"]), "earlier\n"))
  local out = assert(Descriptor.open_write(tmp .. "/out"))
  local outcome = Images.publish(env, out)
  local code, trouble = outcome.code, outcome.trouble
  assert(Fs.close(out))
  assert(code == 0, trouble)
  local name = "ghcr.io/owner/repo-ci-ubuntu"
  local cwd = "cwd " .. assert(Fs.absolute(assert(env["GITHUB_WORKSPACE"]))) .. "\n"
  assert(read(assert(env["FAKE_LOG"])) ==
      cwd .. "argv [login] [ghcr.io] [-u] [actor] [--password-stdin]\n" ..
      "token unset\nstdin s3cret-token\n" ..
      cwd .. "argv [buildx] [imagetools] [create] [--tag] [" .. name .. ":abc123] [" ..
      name .. ":abc123-amd64] [" .. name .. ":abc123-arm64]\ntoken unset\n" ..
      cwd .. "argv [buildx] [imagetools] [inspect] [" .. name .. ":abc123]\n" ..
      "token unset\n", read(assert(env["FAKE_LOG"])))
  assert(read(tmp .. "/out") == name .. "@sha256:0123abcd\n")
  assert(read(assert(env["GITHUB_STEP_SUMMARY"])) ==
      "earlier\nUbuntu: `" .. name .. "@sha256:0123abcd`\n")
end

local function test_publish_refuses_an_index_without_a_digest(tmp: string)
  local env = Maps.with(publish_env(tmp), { FAKE_INSPECT = "Name: x\nDigest: md5:0\n" })
  local out = assert(Descriptor.open_write(tmp .. "/out"))
  local outcome = Images.publish(env, out)
  local code, trouble = outcome.code, outcome.trouble
  assert(Fs.close(out))
  assert(code == 1 and trouble == "no digest for ghcr.io/owner/repo-ci-ubuntu:abc123",
    trouble)
  assert(read(tmp .. "/out") == "")
  assert(assert(Fs.status(assert(env["GITHUB_STEP_SUMMARY"]))).exists == false)
end

local function test_publish_stops_at_a_docker_failure(tmp: string)
  local commands <const> = { "login", "buildx imagetools create",
    "buildx imagetools inspect" }
  for calls, command in ipairs(commands) do
    local dir = tmp .. "/" .. tostring(calls)
    local env = Maps.with(publish_env(dir), { FAKE_FAIL = command, FAKE_STATUS = "5" })
    local out = assert(Descriptor.open_write(dir .. "/out"))
    local outcome = Images.publish(env, out)
    local code, trouble = outcome.code, outcome.trouble
    assert(Fs.close(out))
    local label = if command == "login" then "login ghcr.io" else command end
    assert(code == 5 and trouble == "docker " .. label .. ": exit 5", trouble)
    local _, ran = read(assert(env["FAKE_LOG"])):gsub("argv ", "")
    assert(ran == calls, "ran on past the failure")
    assert(not trouble:find("s3cret", 1, true))
    assert(read(dir .. "/out") == "")
  end
end

local function test_missing_docker_fails(tmp: string)
  local env = Maps.with(Maps.with(fake(tmp), build_env("false")), { PATH = tmp .. "/nowhere" })
  local waited: mut {integer} = {}
  local outcome = Images.build(env, paced(waited, 0))
  assert(#waited == 0, "waited for a docker that is not there")
  local code, trouble = outcome.code, outcome.trouble
  assert(code == 127 and trouble:find("^docker: ") ~= nil, trouble)
end

--- What driver.tl's `image-build` and `image-publish` see and say, run in
--- this process: the environment and the two output streams are seams.
local record Ran
  code: integer
  stdout: string
  stderr: string
end

local function ran(command: function({string}): integer, env: {string:string},
                   argv?: {string}): Ran
  local seams = Seams.calls()
  local all, put = seams.env_all, seams.fs_put
  local streams: mut {integer:string} = { [Fs.stdout] = "", [Fs.stderr] = "" }
  seams.env_all = function(): {string:string} return env end
  seams.fs_put = function(fd: integer, text: string): boolean, string
    streams[fd] = (streams[fd] or "") .. text
    return true, ""
  end
  local ok, code = pcall(command, argv or {})
  seams.env_all, seams.fs_put = all, put
  assert(ok and math.type(code) == "integer", code)
  return { code = code, stdout = streams[Fs.stdout] or "",
    stderr = streams[Fs.stderr] or "" }
end

local function test_commands_run_from_the_environment(tmp: string)
  local build = Maps.without(build_env("false"), { "IMAGE" })
  local env = Maps.with(publish_env(tmp), build)
  local built = ran(Images.build_command, env)
  assert(built.code == 0, built.stderr)
  local published = ran(Images.publish_command, env)
  assert(published.code == 0, published.stderr)
  assert(published.stdout == "ghcr.io/owner/repo-ci-ubuntu@sha256:0123abcd\n",
    published.stdout)
  local _, calls = read(assert(env["FAKE_LOG"])):gsub("argv ", "")
  assert(calls == 4)
  local refused = ran(Images.publish_command,
    Maps.with(env, { FAKE_FAIL = "login", FAKE_STATUS = "4" }))
  assert(not (refused.stdout .. refused.stderr):find("s3cret", 1, true))
  assert(refused.code == 4 and refused.stderr ==
      "image-publish: docker login ghcr.io: exit 4\n", refused.stderr)
  local _, before = read(assert(env["FAKE_LOG"])):gsub("argv ", "")
  local extra = ran(Images.build_command, env, { "extra" })
  assert(extra.code == 2 and extra.stderr ==
      "driver.tl image-build: takes no arguments\n", extra.stderr)
  local _, after = read(assert(env["FAKE_LOG"])):gsub("argv ", "")
  assert(after == before, "docker ran for a refused command")
end

local function test_publish_appends_to_the_summary_link_in_place(tmp: string)
  local env = publish_env(tmp)
  local target = tmp .. "/target"
  assert(Fs.write(target, "earlier\n", 0x180))
  assert(Fs.symlink(target, assert(env["GITHUB_STEP_SUMMARY"])))
  local before = assert(Fs.stat(target))
  local out = assert(Descriptor.open_write(tmp .. "/out"))
  local outcome = Images.publish(env, out)
  local code, trouble = outcome.code, outcome.trouble
  assert(Fs.close(out))
  assert(code == 0, trouble)
  local after = assert(Fs.stat(target))
  assert(before.ino == after.ino and before.mode == after.mode)
  assert(assert(Fs.readlink(assert(env["GITHUB_STEP_SUMMARY"]))) == target)
  assert(read(target) == "earlier\nUbuntu: `ghcr.io/owner/repo-ci-ubuntu@sha256:0123abcd`\n")
end

local function test_publish_reports_output_before_one_failed_summary_append(tmp: string)
  local env = publish_env(tmp)
  local path = env["GITHUB_STEP_SUMMARY"]
  assert(Fs.write(assert(path), "earlier\n"))
  local output = tmp .. "/out"
  local out = assert(Descriptor.open_write(output))
  local seams = Seams.calls()
  local append = seams.fs_append
  local calls: Count = { value = 0 }
  seams.fs_append = function(name: string, text: string, mode?: integer): boolean, string
    calls.value = calls.value + 1
    assert(read(output) == "ghcr.io/owner/repo-ci-ubuntu@sha256:0123abcd\n")
    assert(append(name, text:sub(1, 2), mode))
    return false, name .. ": injected append failure"
  end
  local outcome = joined(env, out)
  seams.fs_append = append
  assert(Fs.close(out))
  assert(outcome.code == 1 and calls.value == 1, outcome.trouble)
  assert(outcome.trouble == assert(path) .. ": injected append failure", outcome.trouble)
  assert(read(assert(path)) == "earlier\nUb")
end

local function test_failed_image_output_does_not_append_the_summary(tmp: string)
  local env = publish_env(tmp)
  local output = assert(Descriptor.open_write(tmp .. "/out"))
  local seams = Seams.calls()
  local put, append = seams.fs_put, seams.fs_append
  local calls: Count = { value = 0 }
  seams.fs_put = function(fd: integer, text: string): boolean, string
    if fd == output then return false, "injected output failure" end
    return put(fd, text)
  end
  seams.fs_append = function(_name: string, _text: string, _mode?: integer): boolean, string
    calls.value = calls.value + 1
    return true, ""
  end
  local outcome = joined(env, output)
  seams.fs_put, seams.fs_append = put, append
  assert(Fs.close(output))
  assert(outcome.code == 1 and outcome.trouble == "injected output failure", outcome.trouble)
  assert(calls.value == 0 and assert(Fs.status(assert(env["GITHUB_STEP_SUMMARY"]))).exists == false)
end

local function test_a_variant_tags_apart_from_the_commit()
  assert(Images.tag({}, "abc") == "abc")
  assert(Images.tag({ VARIANT = "" }, "abc") == "abc")
  assert(Images.tag({ VARIANT = "fresh-42" }, "abc") == "abc-fresh-42")
end

local function test_a_fresh_snapshot_is_the_start_of_its_utc_day()
  -- 2026-12-07 23:59:59 UTC, then a second later.
  assert(Images.snapshot_of(1796687999) == "20261207T000000Z", Images.snapshot_of(1796687999))
  assert(Images.snapshot_of(1796688000) == "20261208T000000Z")
end

--- A fresh build takes the base by the digest its tag names now and today's snapshot in place of the pins, pulls,
--- tags apart from the pinned build of its commit, and names what it built from on the summary.
local function test_a_fresh_build_builds_from_the_tag_by_its_digest(tmp: string)
  local env = Maps.with(Maps.with(fake(tmp), build_env("true")),
    { FRESH_FROM = "ubuntu:24.04", VARIANT = "fresh-42" })
  local outcome = Images.build(env)
  assert(outcome.code == 0, outcome.trouble)
  local log = read(assert(env["FAKE_LOG"]))
  assert(log:find("argv [buildx] [imagetools] [inspect] [ubuntu:24.04]\n", 1, true), log)
  local today = Images.snapshot_of(Clock.now_ns() // 1000000000)
  assert(log:find("[--build-arg] [UBUNTU_SNAPSHOT=" .. today .. "]", 1, true), log)
  assert(log:find("[--tag] [ghcr.io/owner/repo-ci-ubuntu:abc123-fresh-42-arm64]", 1, true), log)
  assert(log:find("[--build-arg] [BASE=ubuntu:24.04@sha256:0123abcd] [--pull]", 1, true), log)
  assert(not log:find("20260924T120000Z", 1, true), log)
  assert(read(assert(env["GITHUB_STEP_SUMMARY"])) == "ubuntu arm64: built fresh from `ubuntu:24.04@sha256:0123abcd`, " ..
      "Ubuntu snapshot `" .. today .. "`\n")
end

local function test_a_fresh_alpine_build_names_no_snapshot(tmp: string)
  local env = Maps.with(Maps.with(fake(tmp), build_env("true")),
    { IMAGE = "alpine", ARCH = "amd64", FRESH_FROM = "alpine:3.24", VARIANT = "fresh-42" })
  local outcome = Images.build(env)
  assert(outcome.code == 0, outcome.trouble)
  assert(read(assert(env["GITHUB_STEP_SUMMARY"])) == "alpine amd64: built fresh from `alpine:3.24@sha256:0123abcd`\n")
end

local function test_a_fresh_build_needs_a_variant_and_a_base_digest(tmp: string)
  local env = Maps.with(Maps.with(fake(tmp), build_env("true")), { FRESH_FROM = "alpine:3.24" })
  Test.raises(function() Images.build(env) end, "VARIANT")
  local outcome = Images.build(Maps.with(env, { VARIANT = "fresh-1", FAKE_INSPECT = "Name: x\n" }))
  assert(outcome.code == 1 and outcome.trouble == "no digest for alpine:3.24", outcome.trouble)
end

local function test_a_variant_publish_joins_its_own_tags(tmp: string)
  local env = Maps.with(publish_env(tmp), { VARIANT = "fresh-42" })
  local out = assert(Descriptor.open_write(tmp .. "/out"))
  local outcome = Images.publish(env, out)
  assert(Fs.close(out))
  assert(outcome.code == 0, outcome.trouble)
  local name = "ghcr.io/owner/repo-ci-ubuntu"
  assert(read(assert(env["FAKE_LOG"])):find("[--tag] [" .. name .. ":abc123-fresh-42] [" .. name ..
      ":abc123-fresh-42-amd64] [" .. name .. ":abc123-fresh-42-arm64]", 1, true), read(assert(env["FAKE_LOG"])))
end
