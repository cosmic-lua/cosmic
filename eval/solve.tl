--- Runs the Claude Code solver for an arena [`arena`] laid, in a
--- sandbox that leaves it the arena and what the CLI needs to run, and
--- nothing else of the host's files: no checkout of this repository, no
--- ~/.claude, no cache, no other arena.
---
---     cosmic --standalone eval/solve.tl <arena> --model <id> [--max-turns N] [--timeout S]
---
--- It writes transcript.jsonl, stderr, started_at, finished_at and
--- exit_code beside the arena's PROMPT.md, as eval/README.md's manual
--- launch does. [`solve`] runs this on the bootstrap cosmic, as
--- [`arena`] runs eval/arena.tl: it requires `cosmic.*` modules
--- only.
local Child = require("cosmic.child")
local Flags = require("cosmic.flags")
local Log = require("cosmic.log")
local Signal = require("cosmic.signal")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Clock = require("cosmic.clock")
local Stream = require("cosmic.stream")
local Time = require("cosmic.time")
local Sandbox = require("cosmic.sandbox")
local Url = require("cosmic.url")
local sys = require("cosmic.sys")

local record Solve
  --- What a run was asked for on the command line.
  record Options
    arena: string
    model: string
    max_turns: integer
    --- The solver's deadline, in seconds.
    timeout: integer
  end

  --- The claude program as the sandbox gives it: what to unveil for
  --- it, read-only, and the directories its interpreter, if any, is
  --- found in.
  record Program
    reads: {string}
    path: {string}
  end
end

--- The arena's directories the solver changes: its project, its TMPDIR,
--- and the CLI's own config and home, fresh for each run and outside
--- project/ so nothing the CLI writes lands in what is graded.
local writable: {string} = { "project", "tmp", "config", "home" }

--- The host's paths every run is given read-only, where the host has
--- them. /usr and the links into it (/bin, /lib, /lib64) hold the shell
--- and the tools the solver's Bash calls start, and the dynamic loader
--- the CLI itself needs; /etc holds the loader's cache, passwd and
--- nsswitch, hosts and resolv.conf, and the system's CA store. The
--- devices are those a program takes for granted. Its /proc is its own
--- pid namespace's (the CLI reads /proc/self), or it does not start.
--- /sys, /opt, /home, /root, /mnt and /var are left out: the CLI runs
--- without them, and ~/.claude, a synced skills directory (/mnt/skills)
--- and every checkout of this repository live there.
-- TODO: keep /etc/claude-code (Claude Code's managed settings and
-- CLAUDE.md, which it reads whatever CLAUDE_CONFIG_DIR says) from the
-- solver once a policy can hide a path under one it grants;
-- until then eval/README.md asks for a host without it.
local system: {Sandbox.Path} = {
  { path = "/usr", letters = "rx" }, { path = "/bin", letters = "rx" }, { path = "/lib", letters = "rx" },
  { path = "/lib64", letters = "rx" }, { path = "/etc", letters = "r" }, { path = "/dev/null", letters = "rw" },
  { path = "/dev/zero", letters = "rw" }, { path = "/dev/full", letters = "rw" },
  { path = "/dev/random", letters = "r" }, { path = "/dev/urandom", letters = "r" },
}

--- The host's variables the solver is passed, each where it is set,
--- and nothing else of its environment: the CA bundle a proxy's
--- certificates chain to, and the credentials and endpoint a host may
--- give the CLI in its environment. The proxy is not among them: the
--- solver's start names the sandbox's relay there, which goes through
--- the host's proxy itself.
--- What a cloud session sets beside them is never passed: every token
--- for another service, and the variables that would bring this
--- checkout's instructions or a synced skill back in
--- (CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD,
--- CLAUDE_ADDITIONAL_DIRECTORIES, CLAUDE_CODE_SYNC_SKILLS).
local passed: {string} = { "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS",
  "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL",
  "CLAUDE_CODE_OAUTH_TOKEN" }

--- The variables of `passed` that name a file the CLI reads, which the
--- sandbox gives it read-only.
local files_named: {string} = { "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS" }

--- The file a Claude Code cloud session keeps the CLI's credential in,
--- which the CLI reads by this name whatever its environment, and
--- without which it is not logged in: given alone, read-only, so the
--- directory around it (skills/ beside remote/) stays out of reach. A
--- solver can read it, as it could read a credential passed in its
--- environment.
local credentials: {string} = { "/home/claude/.claude/remote/.oauth_token" }

--- The API the CLI talks to where the host names no other
--- (ANTHROPIC_BASE_URL).
local API <const> = "https://api.anthropic.com"

local USAGE <const> = "usage: eval/solve <arena> --model <id> [--max-turns N] [--timeout S]"

local SPEC <const>: {string: Flags.Option} = {
  ["--model"] = { value = "id", required = true },
  -- The defaults of eval/README.md's manual launch.
  ["--max-turns"] = { value = "N", integer = { min = 1 }, default = "150" },
  ["--timeout"] = { value = "S", integer = { min = 1 }, default = "600" },
}

--- Reads the command line: the arena, and the options of `SPEC`.
function Solve.parse(argv: {string}): Solve.Options?, string
  local got, why = Flags.parse(argv, 1, SPEC)
  if got == nil then return nil, tostring(why) end
  local arena = got.words[1]
  if arena == nil then return nil, "an arena is required" end
  if #got.words > 1 then return nil, "one arena only: " .. got.words[2]! end
  local model = got.values["--model"]!
  if model == "" then return nil, "--model is required" end
  return { arena = arena, model = model, max_turns = got.integers["--max-turns"]!,
    timeout = got.integers["--timeout"]! }, ""
end

--- The arguments the CLI is given after its own name: eval/README.md's
--- manual launch, flag for flag.
function Solve.arguments(prompt: string, options: Solve.Options): {string}
  local tools = "Bash,Read,Write,Edit,Glob,Grep"
  return {
    "-p", prompt, "--model", options.model, "--disable-slash-commands",
    "--tools", tools, "--allowedTools", tools,
    "--disallowedTools", "Skill,WebSearch,WebFetch,Agent,Task,ToolSearch,SearchSkills," ..
      "ListSkills,SearchPlugins,ListPlugins,SearchMcpRegistry,Workflow,SendMessage," ..
      "Artifact,NotebookEdit,SendUserFile",
    "--max-turns", tostring(options.max_turns), "--output-format", "stream-json", "--verbose",
  }
end

--- The solver's whole environment: `passed` from `host`, and its own
--- HOME, CLAUDE_CONFIG_DIR and PATH inside `arena`, PATH
--- putting the arena's bin/ first, then `extra` (an interpreter's
--- directories), then the system's, and COSMIC_TEST_SANDBOX=0.
function Solve.environment(host: {string:string}, arena: string, extra: {string}): {string:string}
  local env: mut {string:string} = {}
  for _, name in ipairs(passed) do
    local value = host[name]
    if value ~= nil then env[name] = value end
  end
  local path = { arena .. "/bin" }
  for _, dir in ipairs(extra) do
    path[#path + 1] = dir
  end
  for _, dir in ipairs({ "/usr/local/bin", "/usr/bin", "/bin" }) do
    path[#path + 1] = dir
  end
  env["PATH"] = table.concat(path, ":")
  env["HOME"] = arena .. "/home"
  env["CLAUDE_CONFIG_DIR"] = arena .. "/config"
  -- The solver is held by a Landlock ruleset, under which the kernel
  -- refuses the mounts of a root of its own: cosmic cannot sandbox a test
  -- worker there and would run it unsandboxed anyway. Pinning that states
  -- the regime, and eval/check/grade.tl grades under it.
  env["COSMIC_TEST_SANDBOX"] = "0"
  return env
end

--- What of the claude program at `resolved` (links resolved) the
--- sandbox gives, given its first bytes `head` and `find`, which
--- resolves an interpreter's name or path on the host: a native
--- executable alone; a script, its directory (an npm package's) and its
--- interpreter, whose directory goes on PATH for an `env` line.
function Solve.program(resolved: string, head: string,
                       find: function(string): string?): Solve.Program?, string
  if head:sub(1, 4) == "\127ELF" then
    return { reads = { resolved }, path = {} }, ""
  end
  local line = head:match("^#!%s*([^\n]*)")
  if line == nil then return nil, resolved .. " is neither an executable nor a script" end
  local words: mut {string} = {}
  for word in line:gmatch("%S+") do
    words[#words + 1] = word
  end
  local name = words[1]
  if name ~= nil and name:match("/env$") ~= nil then name = words[2] end
  if name == nil then return nil, resolved .. ": no interpreter on its #! line" end
  local interpreter = find(name)
  if interpreter == nil then return nil, resolved .. ": interpreter " .. name .. " not found" end
  return { reads = { Fs.dirname(resolved), interpreter }, path = { Fs.dirname(interpreter) } }, ""
end

--- The one host the solver reaches, as a policy's `connect` names it: the
--- API's, or the one of `env`'s ANTHROPIC_BASE_URL. Nil and why where
--- that is no http or https URL.
function Solve.api(env: {string:string}): string?, string
  local base = env["ANTHROPIC_BASE_URL"] or API
  local url, why = Url.parse(base)
  if url == nil then return nil, "ANTHROPIC_BASE_URL: " .. tostring(why) end
  local ports: {string:integer} = { http = 80, https = 443 }
  local port = url.port or ports[url.scheme]
  if port == nil then
    return nil, "ANTHROPIC_BASE_URL names no http or https host: " .. base
  end
  -- [`Url.parse`] takes an IPv6 host out of its brackets.
  local named = if url.host:find(":", 1, true) ~= nil then "[" .. url.host .. "]" else url.host end
  return named .. ":" .. tostring(port), ""
end

--- What the solver in `arena` is held to ([`cosmic.sandbox`]): a root of
--- its own with the arena's bin/, `program`'s `reads` and every path of
--- `host_reads` that `exists`, read-only; `writable` under the arena to
--- change; a /tmp of its own, which a stray write outside TMPDIR reaches
--- and the host never sees; `env`, its whole environment; and `api`, the
--- one host it reaches.
function Solve.policy(arena: string, program: Solve.Program, host_reads: {Sandbox.Path}, env: {string:string},
                      api: string, exists: function(string): boolean): Sandbox.Policy
  local grants: mut {Sandbox.Grant} = {
    { path = "/tmp", letters = "rwxc" }, { calls = "fork" }, { calls = "jit" }, { calls = "fattr" },
    { connect = api },
  }
  local seen: mut {string:boolean} = {}
  local function add(path: string, letters: string)
    if seen[path] == true or not exists(path) then return end
    seen[path] = true
    grants[#grants + 1] = { path = path, letters = letters }
  end
  for _, path in ipairs(program.reads) do
    add(path, "rx")
  end
  add(arena .. "/bin", "rx")
  for _, given in ipairs(host_reads) do
    add(given.path, given.letters)
  end
  for _, sub in ipairs(writable) do
    grants[#grants + 1] = { path = arena .. "/" .. sub, letters = "rwxc" }
  end
  return { grants = grants, isolate = { "file" }, setup = { set_env = env, tmp = true } }
end

--- The command the solver is started with: `claude` with `arguments`,
--- its TMPDIR the arena's tmp/. `env` sets that, since a start whose
--- policy has a /tmp of its own names it TMPDIR.
function Solve.command(arena: string, claude: string, arguments: {string}): {string}
  local out: mut {string} = { "/usr/bin/env", "TMPDIR=" .. arena .. "/tmp", claude }
  for _, word in ipairs(arguments) do
    out[#out + 1] = word
  end
  return out
end

--- The host paths to give beside the program: `system`, the files
--- `files_named` names in `env` where each is absolute, and where
--- `signed_in` the credential files.
function Solve.host_reads(env: {string:string}, signed_in: boolean): {Sandbox.Path}
  local reads: mut {Sandbox.Path} = {}
  for _, given in ipairs(system) do
    reads[#reads + 1] = given
  end
  for _, name in ipairs(files_named) do
    local path = env[name]
    if path ~= nil and path:sub(1, 1) == "/" then
      reads[#reads + 1] = { path = path, letters = "r" }
    end
  end
  if signed_in then
    for _, path in ipairs(credentials) do
      reads[#reads + 1] = { path = path, letters = "r" }
    end
  end
  return reads
end

--- The exit status the manual launch's `timeout` would have recorded:
--- the child's own, 124 past its deadline, or 128 and the signal that
--- ended it.
function Solve.status(result: Child.Result): integer
  if result.timed_out then return 124 end
  return Child.shell_status(result)
end

local function complain(message: string)
  Log.new("solve"):complain(message)
end

local function now(): string
  local ns = Clock.now_ns()
  return Time.format_rfc3339(ns - ns % 1000000000) .. "\n"
end

--- An arena eval/arena laid, never solved: its own pieces are there,
--- and nothing a run writes is yet.
local function check_arena(arena: string): boolean, string
  for _, sub in ipairs({ "bin", "project", "tmp" }) do
    local dir, trouble = Fs.status(arena .. "/" .. sub)
    if dir == nil then return false, tostring(trouble) end
    if not dir.is_dir then return false, arena .. " is no arena: no " .. sub .. "/" end
  end
  for _, name in ipairs({ "transcript.jsonl", "stderr", "started_at", "config", "home" }) do
    local there, trouble = Fs.status(arena .. "/" .. name)
    if there == nil then return false, tostring(trouble) end
    if there.exists then return false, arena .. " has run already: " .. name .. " is there" end
  end
  return true, ""
end

local function exists(path: string): boolean
  local there, _ = Fs.status(path)
  return there ~= nil and there.exists
end

--- The path of the program `name` ("claude"), links resolved, and what the
--- sandbox gives for it.
function Solve.installed(name: string): (string, Solve.Program) | (nil, string)
  local named, ntrouble = Proc.find(name)
  if named == nil then return nil, name .. ": " .. tostring(ntrouble) end
  local resolved, rtrouble = Fs.absolute(named)
  if resolved == nil then return nil, tostring(rtrouble) end
  -- TODO: open through Fs.open_read, and write to Fs.stderr, once
  -- internal/ci/cosmic-driver.pin names a release whose Fs.File has write:
  -- this file runs on the pinned release.
  local fd, otrouble = sys.open(resolved, sys.O_RDONLY)
  if fd == nil then return nil, resolved .. ": " .. otrouble end
  local head, htrouble = sys.read(fd, 256)
  local _, _ = sys.close(fd)
  if head == nil then return nil, htrouble end
  local program, gtrouble = Solve.program(resolved, head, function(interpreter: string): string?
    local found: string = interpreter
    if interpreter:sub(1, 1) ~= "/" then
      local on_path, _ = Proc.find(interpreter)
      if on_path == nil then return nil end
      found = on_path
    end
    local real, _ = Fs.absolute(found)
    return real
  end)
  if program == nil then return nil, gtrouble end
  return resolved, program
end

function Solve.main(argv: {string}): integer
  local options, usage_trouble = Solve.parse(argv)
  if options == nil then
    complain(usage_trouble)
    local _, _ = Stream.to_fd(2):write(USAGE .. "\n")
    return 2
  end
  local arena, atrouble = Fs.absolute(options.arena)
  if arena == nil then
    complain(tostring(atrouble))
    return 2
  end
  local fresh, ftrouble = check_arena(arena)
  if not fresh then
    complain(ftrouble)
    return 2
  end
  local prompt, ptrouble = Fs.read(arena .. "/PROMPT.md")
  if prompt == nil then
    complain(tostring(ptrouble))
    return 2
  end
  local resolved, program = Solve.installed("claude")
  if resolved == nil then
    complain(program)
    return 2
  end
  for _, sub in ipairs({ "config", "home" }) do
    local made, mtrouble = sys.mkdir(arena .. "/" .. sub)
    if not made then
      complain(arena .. "/" .. sub .. ": " .. mtrouble)
      return 2
    end
  end
  local host = sys.environ()
  local env = Solve.environment(host, arena, program.path)
  local api, api_trouble = Solve.api(env)
  if api == nil then
    complain(api_trouble)
    return 2
  end
  local policy = Solve.policy(arena, program, Solve.host_reads(env, true), env, api, exists)
  local outputs: mut {integer} = {}
  for _, name in ipairs({ "transcript.jsonl", "stderr" }) do
    local out, wtrouble = sys.open(arena .. "/" .. name, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0x1a4)
    if out == nil then
      complain(arena .. "/" .. name .. ": " .. wtrouble)
      return 2
    end
    outputs[#outputs + 1] = out
  end
  local command = Solve.command(arena, resolved, Solve.arguments(prompt, options))
  local wrote, wtrouble = Fs.write(arena .. "/started_at", now())
  if not wrote then
    complain(tostring(wtrouble))
    return 2
  end
  local started = Clock.monotonic_ns()
  -- The run's own guard holds a SIGHUP, SIGINT or SIGTERM until finished_at and
  -- exit_code are written, then delivers it as it closes.
  local guard <close> = assert(Signal.guard())
  local result, trouble = Child.run(command, {
    cwd = arena .. "/project",
    stdin = "null",
    stdout = outputs[1],
    stderr = outputs[2],
    timeout_ns = Clock.seconds(options.timeout),
    policy = policy,
  })
  for _, out in ipairs(outputs) do
    local _, _ = sys.close(out)
  end
  local status: integer
  if result ~= nil then
    status = Solve.status(result)
  elseif guard:cancelled() ~= 0 then
    status = 128 + guard:cancelled()
  else
    complain(tostring(trouble) .. " (where the sandbox is unavailable, eval/README.md has the manual launch)")
    status = 125
  end
  local _, _ = Fs.write(arena .. "/finished_at", now())
  local _, _ = Fs.write(arena .. "/exit_code", tostring(status) .. "\n")
  local seconds = (Clock.monotonic_ns() - started) // 1000000000
  complain(arena .. ": exit " .. tostring(status) .. " after " .. tostring(seconds) .. "s" ..
      (if result ~= nil and result.timed_out then " (past the " .. tostring(options.timeout) ..
          "s deadline)" else "" end))
  return status
end

return Solve
