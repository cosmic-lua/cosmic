local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Images = require("ci.images")
local Maps = require("ci.maps")
local Proc = require("cosmic.proc")
local Seams = require("ci.seams")
local Test = require("cosmic.test")

-- These tests start this program (the pinned driver's own cosmic, or a copy of it
-- as the bootstrap), which a worker on a sealed database does not have whole.
Test.policy{
  profiles = { "cosmic", "system" },
  grants = {
    { path = "ci/", letters = "r" },
    { path = "o/bin", letters = "rx" },
  },
  timeout = 400,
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
--- exits FAKE_STATUS from the subcommand named FAKE_FAIL.
local fake_docker <const> = [[#!/bin/sh
{
  printf 'cwd %s\n' "$(pwd)"
  printf 'argv'
  for word in "$@"; do printf ' [%s]' "$word"; done
  printf '\n'
  printf 'token %s\n' "${TOKEN-unset}"
} >> "$FAKE_LOG"
case "$1" in login) printf 'stdin %s\n' "$(cat)" >> "$FAKE_LOG" ;; esac
case "$1 $2 $3" in "$FAKE_FAIL"*) exit "$FAKE_STATUS" ;; esac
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

local function test_build_fails_with_docker(tmp: string)
  local env = Maps.with(Maps.with(fake(tmp), build_env("false")),
    { FAKE_FAIL = "buildx build", FAKE_STATUS = "3" })
  local outcome = Images.build(env)
  local code, trouble = outcome.code, outcome.trouble
  assert(code == 3 and trouble == "docker buildx build: exit 3", trouble)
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
  local out = assert(Fs.open_write(tmp .. "/out"))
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
  local out = assert(Fs.open_write(tmp .. "/out"))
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
    local out = assert(Fs.open_write(dir .. "/out"))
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
  local outcome = Images.build(env)
  local code, trouble = outcome.code, outcome.trouble
  assert(code == 127 and trouble:find("^docker: ") ~= nil, trouble)
end

--- driver.tl as a workflow step runs it, from a copy of this project:
--- the self-check holds `ci/`'s `build.db` while tests run (see
--- orchestration_test.tl), so the driver never runs with `ci/` as root.
local function driver(tmp: string, command: string,
                      env: {string:string}): Child.Result
  local project = tmp .. "/driver-project"
  assert(Fs.mkdirs(project))
  assert(assert(Child.run({ "/bin/cp", "-R", assert(Fs.absolute("ci")),
    project }, { timeout_ns = Child.FOREVER })).ok)
  return (assert(Child.run({ assert(Proc.executable()),
    project .. "/ci/driver.tl", command }, { cwd = project, env = env,
      stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(120) })))
end

--- Why a driver run failed, for an assertion message: a child ended by its
--- timeout or by a signal has no stderr to show.
local function why(run: Child.Result): string
  return string.format("code %s, signal %s, timed out %s, stderr: %s",
    tostring(run.code), tostring(run.signal), tostring(run.timed_out), run.stderr or "")
end

local function test_driver_runs_both_commands(tmp: string)
  local build = Maps.without(build_env("false"), { "IMAGE" })
  local env = Maps.with(Maps.with(publish_env(tmp), build), { HOME = tmp })
  local built = driver(tmp .. "/build", "image-build", env)
  assert(built.ok, why(built))
  local published = driver(tmp .. "/publish", "image-publish", env)
  assert(published.ok, why(published))
  assert(published.stdout == "ghcr.io/owner/repo-ci-ubuntu@sha256:0123abcd\n",
    published.stdout)
  local _, calls = read(assert(env["FAKE_LOG"])):gsub("argv ", "")
  assert(calls == 4)
  local refused = driver(tmp .. "/refused", "image-publish",
    Maps.with(env, { FAKE_FAIL = "login", FAKE_STATUS = "4" }))
  local stderr = refused.stderr
  -- Before the test of the whole text, which narrows `stderr` to that one string.
  assert(not ((refused.stdout or "") .. (stderr or "")):find("s3cret", 1, true))
  assert(refused.code == 4 and stderr ==
      "image-publish: docker login ghcr.io: exit 4\n", stderr)
end

local function test_publish_appends_to_the_summary_link_in_place(tmp: string)
  local env = publish_env(tmp)
  local target = tmp .. "/target"
  assert(Fs.write(target, "earlier\n", 0x180))
  assert(Fs.symlink(target, assert(env["GITHUB_STEP_SUMMARY"])))
  local before = assert(Fs.stat(target))
  local out = assert(Fs.open_write(tmp .. "/out"))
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
  local out = assert(Fs.open_write(output))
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
  local output = assert(Fs.open_write(tmp .. "/out"))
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
