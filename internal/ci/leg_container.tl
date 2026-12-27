--- Runs ci.yml's Linux legs in their image on a container of their own, started by a step rather than by the job's
--- `container:`, which the runner creates before any step can set up its host (see the platform job's comment on the
--- sandbox): the host's actions (checkout, caches, uploads) run on the host, and every `run` step runs in the container,
--- through the shell this installs.
---
---     cosmic-ci leg-container start IMAGE
---     leg-shell [--root] SCRIPT
---
--- `start`, on the host once the CI driver is there (internal/ci/stage.tl), pulls IMAGE (logged in to
--- ghcr.io as $ACTOR with $TOKEN, and out again) and starts it as the container `cosmic-leg` with the options this file
--- names -- none from its caller, so this file's hash names every one -- then puts `leg-shell` on the job's PATH
--- ($GITHUB_PATH). The container holds $GITHUB_WORKSPACE's parent and $RUNNER_TEMP at their host paths, so the checkout,
--- the caches the host restored, the runner's script and file-command files (GITHUB_ENV, GITHUB_OUTPUT,
--- GITHUB_STEP_SUMMARY, ...) are where a step and an action alike find them; --init puts a reaper at PID 1, as the job's
--- container had. It runs on Docker's default bridge network, as a job container's network of its own would, with
--- nothing else on it. A later step removes it, before the tree moves back.
---
--- `leg-shell SCRIPT`, a step's shell (`leg-shell {0}`), runs `sh -e SCRIPT` in the container as `runner`, the
--- unprivileged builder a step creates first; `--root` runs it as root, for that step. Root has a cache of its own
--- there, since cosmic refuses one that another user owns, and takes the pinned release from the runner's
--- (bin/cosmic-bootstrap's COSMIC_CACHE_SEED). It runs where the step does (its working-directory), and passes the
--- step's variables whose names the runner, the job or the driver use (`passes`), as a job container's steps took them;
--- a step's variable named otherwise does not reach the container, so add its name below. PATH is the image's, after
--- the driver's directory and what steps from `start` on added to the job's ($GITHUB_PATH), as a job container's was: a
--- step's PATH is those additions, then the PATH `start` ran with, which `start` records. So a directory of the host's
--- a step added before `start` is part of that record and never reaches the container, which is right; one under
--- $RUNNER_TEMP does, as the container has it too.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Proc = require("cosmic.proc")
local String = require("cosmic.string")

local record LegContainer
  LEG_SHELL: string
end

local CONTAINER <const> = "cosmic-leg"

--- The seccomp profile the container runs under: Docker's own default, with just the calls spawn's sandbox
--- (core/process.h's `Sandbox`) makes allowed outright -- unshare, mount, umount2, mount_setattr, open_tree, move_mount (a
--- root's binds, from a checked descriptor) and pivot_root. The default allows all but the last only to a container
--- holding CAP_SYS_ADMIN and pivot_root to none, so a confined child's new user namespace is refused with EPERM; every
--- other rule of the default stays as it is.
---
--- The default is .github/seccomp/default.json: moby/profiles' seccomp/default.json (where Docker's default lives since
--- moby moved it out of its own tree) at the commit below, kept in the tree so a leg fetches nothing, and checked by its
--- sha256 before it is narrowed. To take a newer default, move both below and commit the file of that commit:
---
---     curl -fo .github/seccomp/default.json https://raw.githubusercontent.com/moby/profiles/COMMIT/seccomp/default.json
local SECCOMP_DEFAULT <const> = ".github/seccomp/default.json"
local SECCOMP_COMMIT <const> = "85e237f1fe229a0c61c9c7d8e743fa780d3b97ca"
local SECCOMP_SHA256 <const> = "785b2429264afba4d594320337cb17f144f3c7d51585f9805eef72e28f4f9334"
local SECCOMP_CALLS <const> = [["unshare", "mount", "umount2", "mount_setattr", "open_tree", "move_mount", "pivot_root"]]

--- The container's AppArmor profile: Docker's own (docker-default, as moby's profiles/apparmor/template.go writes it)
--- with mount, umount, pivot_root and userns allowed, which a confined child needs to place its own root and /proc
--- (core/sandbox_root.c); the rest of docker-default's denials (writes under /proc and /sys, /proc/kcore, /sys/firmware,
--- /sys/kernel/security) hold, where apparmor=unconfined dropped them all.
local APPARMOR <const> = [[
#include <tunables/global>
profile cosmic-leg flags=(attach_disconnected,mediate_deleted) {
  #include <abstractions/base>
  network,
  capability,
  file,
  umount,
  mount,
  pivot_root,
  userns,
  signal (receive) peer=unconfined,
  signal (send,receive) peer=cosmic-leg,
  deny @{PROC}/* w,
  deny @{PROC}/{[^1-9],[^1-9][^0-9],[^1-9s][^0-9y][^0-9s],[^1-9][^0-9][^0-9][^0-9/]*}/** w,
  deny @{PROC}/sys/[^k]** w,
  deny @{PROC}/sys/kernel/{?,??,[^s][^h][^m]**} w,
  deny @{PROC}/sysrq-trigger rwklx,
  deny @{PROC}/kcore rwklx,
  deny /sys/[^f]*/** wklx,
  deny /sys/f[^s]*/** wklx,
  deny /sys/fs/[^c]*/** wklx,
  deny /sys/fs/c[^g]*/** wklx,
  deny /sys/fs/cg[^r]*/** wklx,
  deny /sys/firmware/** rwklx,
  deny /sys/devices/virtual/powercap/** rwklx,
  deny /sys/kernel/security/** rwklx,
  ptrace (trace,read,tracedby,readby) peer=cosmic-leg,
}
]]

--- The program `leg-shell`: the driver's own, and not `cosmic-ci`, which would leave the step's directory.
LegContainer.LEG_SHELL = [[#!/bin/sh
exec "$RUNNER_TEMP/ci-stage/cmd/ci/ci" leg-container -- shell "$@"
]]

--- The host's restriction of user namespaces, where its kernel has one.
local USERNS_SWITCH <const> = "/proc/sys/kernel/apparmor_restrict_unprivileged_userns"

--- The longest one command of `start` may take: an image is pulled.
local COMMAND_NS <const> = Clock.minutes(15)

local function required(name: string): string
  local value = Env.get(name) or ""
  assert(value ~= "", name .. " is not set")
  return value
end

--- `argv`, its program found on PATH.
local function found(argv: {string}): {string}
  return { (assert(Proc.find(argv[1]!))), table.unpack(argv, 2) }
end

--- What `argv` writes to standard output, given `input`. Raises where it fails.
local function run(argv: {string}, input?: string): string
  local ran = assert(Child.run(found(argv), { input = input, stdin = if input == nil then "null" else nil end,
    stdout = "capture", timeout_ns = COMMAND_NS }))
  assert(ran.ok, argv[1]! .. " " .. (argv[2] or "") .. " exited " .. tostring(Child.shell_status(ran)))
  return ran.stdout or ""
end

--- Refuses `text`, of `path`, unless it is the pinned default, byte for byte.
local function check_default(text: string, path: string)
  local got = Hash.hex_sha256(text)
  assert(got == SECCOMP_SHA256, path .. " has sha256 " .. got .. ", not moby/profiles@" .. SECCOMP_COMMIT .. "'s " .. SECCOMP_SHA256)
end

--- `default`, Docker's profile, with SECCOMP_CALLS allowed: a rule more in its list of rules, which nothing else in it
--- is named as.
function LegContainer.narrowed(default: string): string
  local out, count = default:gsub('("syscalls":%s*%[)', function(head: string): string
    return head .. '{"names": [' .. SECCOMP_CALLS .. '], "action": "SCMP_ACT_ALLOW"},'
  end)
  assert(count == 1, "Docker's profile has " .. tostring(count) .. " lists of rules")
  return out
end

--- Writes the profile to `out`, from the checkout's default.
local function write_seccomp(out: string)
  local default = assert(Fs.read(required("GITHUB_WORKSPACE") .. "/" .. SECCOMP_DEFAULT))
  check_default(default, SECCOMP_DEFAULT)
  assert(Fs.write(out, LegContainer.narrowed(default)))
  print("seccomp profile: moby/profiles@" .. SECCOMP_COMMIT .. "'s default (sha256 " .. SECCOMP_SHA256 .. "), with " ..
      (SECCOMP_CALLS:gsub('"', "")) .. " allowed, at " .. out)
end

--- Pulls `image`. A pull that fails (ghcr.io's token endpoint has dropped the connection: todo
--- ci-leg-setup-ghcr-pull-eof) is tried again after 10 s and then 30 s; the third failure raises.
local function pull(image: string)
  local _ = run({ "docker", "login", "ghcr.io", "-u", required("ACTOR"), "--password-stdin" }, required("TOKEN"))
  local pulled, why = false, ""
  for _, wait in ipairs({ 10, 30, 0 }) do
    local ran, trouble = Child.run(found({ "docker", "pull", "-q", image }), { stdin = "null", timeout_ns = COMMAND_NS })
    pulled = ran ~= nil and ran.ok
    why = if ran == nil then tostring(trouble) else "docker pull exited " .. tostring(Child.shell_status(ran)) end
    if pulled or wait == 0 then break end
    print("leg-container: " .. why .. "; trying again in " .. tostring(wait) .. " s")
    local _, _ = Clock.sleep(Clock.seconds(wait))
  end
  local _ = run({ "docker", "logout", "ghcr.io" })
  assert(pulled, why)
end

--- `path`, a PATH, less the directories under `temp` it starts with, which the container has too.
function LegContainer.host_path(path: string, temp: string): string
  local rest = path
  while true do
    local first, after = rest:match("^([^:]*):(.*)$")
    if first == nil or after == nil or not Fs.within(first, temp) then return rest end
    rest = after
  end
end

local function start(image: string)
  local temp = required("RUNNER_TEMP")
  local state = temp .. "/leg"
  pull(image)
  assert(Fs.mkdirs(state .. "/bin"))
  -- What spawn's sandbox needs of the host and the container, each said in ci.yml's comment on the platform job's
  -- sandbox: the host's restriction of unprivileged user namespaces off, a seccomp profile that lets a user namespace be
  -- made, and an AppArmor profile that lets it mount. Every option the container starts with is here, so the hash of
  -- this file names it (leg-verdicts' "name the leg's host").
  if assert(Fs.status(USERNS_SWITCH)).exists then
    print((run({ "sudo", "sysctl", "-w", "kernel.apparmor_restrict_unprivileged_userns=0" }):gsub("\n$", "")))
  end
  write_seccomp(temp .. "/seccomp.json")
  local _ = run({ "sudo", "apparmor_parser", "-r", "/dev/stdin" }, APPARMOR)
  -- systempaths=unconfined: Docker masks parts of a container's /proc (binding /dev/null over /proc/kcore, /proc/keys
  -- and the like, and /proc/sys read-only), and the kernel lets a user namespace mount a procfs of its own only where
  -- the one it has is wholly visible (mount_too_revealing; subset=pid does not escape it). Without it, a confined child
  -- falls back to the container's /proc, read-only (core/sandbox_root.c's `place_proc`), so it sees the container's
  -- processes and cannot confine one of its own. The container's own user is unprivileged for every step but one
  -- that asks for root, and its /proc/sys is root's to write, as on the host.
  local parent = Fs.dirname(required("GITHUB_WORKSPACE"))
  local _ = run({ "docker", "run", "-d", "--name", CONTAINER, "--init", "--security-opt", "systempaths=unconfined",
    "--security-opt", "seccomp=" .. temp .. "/seccomp.json", "--security-opt", "apparmor=cosmic-leg",
    "-v", parent .. ":" .. parent, "-v", temp .. ":" .. temp, "--entrypoint", "tail",
    image, "-f", "/dev/null" })
  -- What a later step's PATH adds to this one's is what the steps between added to the job's; the image's own follows it
  -- in the container (see above).
  assert(Fs.write(state .. "/host-path", LegContainer.host_path(required("PATH"), temp)))
  assert(Fs.write(state .. "/container-path", run({ "docker", "exec", CONTAINER, "sh", "-c", 'printf %s "$PATH"' })))
  assert(Fs.write(state .. "/bin/leg-shell", LegContainer.LEG_SHELL, 0x1ed))
  assert(Fs.append(required("GITHUB_PATH"), state .. "/bin\n"))
end

--- Whether a step's variable `name` reaches the container.
function LegContainer.passes(name: string): boolean
  for _, prefix in ipairs({ "GITHUB_", "RUNNER_", "COSMIC_" }) do
    if String.starts_with(name, prefix) then return true end
  end
  return name == "CI" or name == "TARGET" or name == "XDG_CACHE_HOME"
end

--- The directory this step runs in, by the name its shell has for it: the tree's link where it goes through that.
local function here(): string
  local named = Env.get("PWD") or ""
  local physical = assert(Fs.absolute("."))
  local there, present = Fs.stat(named), assert(Fs.stat("."))
  return if named:sub(1, 1) == "/" and there ~= nil and there.dev == present.dev and there.ino == present.ino then named else physical end
end

--- The `docker exec` of `script` as `user` in the leg's container, in the directory `at`, for a step whose variables are
--- `env`. `host_path` and `container_path` are what `start` recorded.
function LegContainer.exec(user: string, script: string, at: string, env: {string:string},
                           host_path: string, container_path: string): {string}
  local path = env["PATH"] or ""
  assert(String.ends_with(path, host_path), "leg-shell: this step's PATH does not end with the job's first: " .. path)
  local given: mut {string:string} = {}
  for name, value in pairs(env) do
    if LegContainer.passes(name) then given[name] = value end
  end
  given["PATH"] = path:sub(1, #path - #host_path) .. container_path
  local cache = given["XDG_CACHE_HOME"]
  if user == "root" and cache ~= nil then
    given["COSMIC_CACHE_SEED"] = cache .. "/cosmic"
    given["XDG_CACHE_HOME"] = "/root/.cache"
  end
  local names: mut {string} = {}
  for name in pairs(given) do
    names[#names + 1] = name
  end
  table.sort(names)
  local argv: mut {string} = { "docker", "exec", "-u", user, "-w", at }
  for _, name in ipairs(names) do
    argv[#argv + 1] = "-e"
    -- By its name alone where docker has the value: a token is on no command line.
    argv[#argv + 1] = if given[name] == env[name] then name else name .. "=" .. given[name]! end
  end
  local rest = { CONTAINER, "sh", "-e", script }
  return table.move(rest, 1, #rest, #argv + 1, argv)
end

--- Becomes the step's script in the container. Returns only where it cannot.
local function shell(words: {string}): integer
  local root = words[1] == "--root"
  local script = if root then words[2] else words[1] end
  if script == nil or #words ~= (if root then 2 else 1 end) then
    error("usage: leg-shell [--root] SCRIPT", 0)
  end
  local state = required("RUNNER_TEMP") .. "/leg"
  local argv = LegContainer.exec(if root then "root" else "runner" end, script, here(), Env.all(),
    (assert(Fs.read(state .. "/host-path"))), (assert(Fs.read(state .. "/container-path"))))
  error(tostring(Proc.exec(found(argv))), 0)
end

--- The driver's command `leg-container`.
function LegContainer.command(argv: {string}): integer
  local command, word = argv[1], argv[2]
  if command == "shell" then return shell(table.move(argv, 2, #argv, 1, {})) end
  if command == "start" and word ~= nil and argv[3] == nil then
    start(word)
  else
    error("usage: leg-container start IMAGE | shell [--root] SCRIPT", 0)
  end
  return 0
end

return LegContainer
