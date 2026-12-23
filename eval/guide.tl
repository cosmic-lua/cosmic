--- Records the transcripts of doc/guides/agent.md: each step of the guide run with `cosmic agent ask --model haiku` in a
--- fresh home, on the `tidy` folder of eval/guide/testdata/tidy, each answer and its stderr kept in files of their own.
---
---     bin/cosmic eval/guide.tl <cosmic-binary> <out-dir>
---
--- `<out-dir>` must not exist yet: the home is `<out-dir>/home`, `tidy` is laid at `<out-dir>/home/src/tidy` as one git
--- commit, and step N writes `<out-dir>/rN.out` and `rN.err`, with a line in `<out-dir>/log` of its exit status and
--- time. Before the steps it records the guide's `cosmic agent policy` (`policy.out`) and an ask with no key
--- (`nokey.out`, `nokey.err`), and after them `cosmic agent sessions` (`sessions.out`), the guide's list of the
--- sessions the steps made. It spends about eight Haiku runs and needs `ANTHROPIC_API_KEY`, or the
--- token file eval/credential.tl reads. It exits 1 where a command failed, but for the ask with no
--- key and a budgeted step.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Credential = require("eval.credential")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")

local record Guide
  --- The words after `cosmic agent ask` of each step, in the order the guide's session runs them.
  steps: {{string}}

  --- One command [`Guide.main`] records.
  record Run
    --- What its files in the out-dir are named by.
    name: string
    --- The words after the binary.
    words: {string}
    --- Whether it calls the API, so is given the credential.
    signed: boolean
  end
end

Guide.steps = {
  { "what does this repository do? keep it short" },
  { "--continue", "fix the broken links. for the #undo link, add a short Undo section to usage.md that says what the FAQ already says." },
  { "--continue", "now check every relative link in every .md file, including #anchors, and list any that are still broken" },
  { "--budget", "turns=2",
    "document the [ignore] table in docs/configuration.md: it lists file names tidy never moves. keep it short." },
  { "--continue", "--budget", "turns=6", "go on" },
  { "do the external (http) links in the docs still work?" },
  { "--continue", "--network", "ok, try again" },
}

--- The suffix each Markdown file of the fixture is kept under, so that the tree's link checks pass over its links,
--- which are broken on purpose: the guide's steps fix them.
local KEPT <const> = ".fixture"

--- What of this process's environment a step keeps: the path, the terminal and locale, and the proxies and CA file a
--- request reaches the API through. A provider's settings (`COSMIC_AGENT_PROVIDER`, `OPENROUTER_API_KEY`) stay out, so
--- `--model haiku` is the Claude API's.
local PASSED <const>: {string} = {
  "PATH", "TERM", "LC_ALL", "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy",
  "NO_PROXY", "no_proxy", "SSL_CERT_FILE",
}

--- The environment a step runs in: a home of its own under `home`, what [`PASSED`] names of this process's, and the
--- variables that sign the ask ([`Credential.signed`]) where it is `signed`.
local function environment(home: string, signed?: {string: string}): {string: string}
  local host = sys.environ()
  local env: mut {string: string} = {
    HOME = home, XDG_DATA_HOME = home .. "/.local/share", XDG_CACHE_HOME = home .. "/.cache",
    XDG_CONFIG_HOME = home .. "/.config", LANG = "C.UTF-8",
  }
  for _, name in ipairs(PASSED) do
    local value = host[name]
    if value ~= nil then env[name] = value end
  end
  for name, value in pairs(signed or {}) do
    env[name] = value
  end
  return env
end

--- Lays `tidy` from `fixture` at `home`/src/tidy, each file under its own name, as one git commit; nil and why where it
--- cannot. `home` is absolute.
function Guide.lay(fixture: string, home: string): string?, string
  local tidy = home .. "/src/tidy"
  local made, trouble = Fs.mkdirs(home .. "/src")
  if made == nil then return nil, tostring(trouble) end
  local copied, copy_trouble = Fs.copy_tree(fixture, tidy)
  if copied == nil then return nil, tostring(copy_trouble) end
  local files, walk_trouble = Fs.walk(tidy)
  if files == nil then return nil, tostring(walk_trouble) end
  for _, file in ipairs(files) do
    if file:sub(-#KEPT) == KEPT then
      local renamed, rename_trouble = Fs.rename(tidy .. "/" .. file, tidy .. "/" .. file:sub(1, -#KEPT - 1))
      if renamed == nil then return nil, tostring(rename_trouble) end
    end
  end
  local git, git_trouble = Proc.find("git")
  if git == nil then return nil, tostring(git_trouble) end
  local commands: {{string}} = {
    { git, "init", "-q" }, { git, "add", "-A" },
    { git, "-c", "user.name=tidy", "-c", "user.email=tidy@example.com", "commit", "-q", "-m", "tidy docs" },
  }
  for _, argv in ipairs(commands) do
    local ran, run_trouble = Child.run(argv, { cwd = tidy, stdout = "capture", stderr = "stdout", stdin = "null",
      env = environment(home), timeout_ns = Clock.minutes(1) })
    if ran == nil then return nil, tostring(run_trouble) end
    if not ran.ok then return nil, table.concat(argv, " ") .. ": " .. (ran.stdout or "") end
  end
  return tidy, ""
end

-- TODO: show `sessions.out` in doc/guides/agent.md, and drop its note that the list is from an earlier recording, once
-- the guide is recorded again (a paid run).
--- The commands to record, in order: the policy, an ask with no key, each of [`Guide.steps`] with `--model haiku`, and
--- last the list of the sessions those steps made.
function Guide.runs(): {Guide.Run}
  local runs: mut {Guide.Run} = {
    { name = "policy", words = { "agent", "policy" }, signed = false },
    { name = "nokey", words = { "agent", "ask", "hi" }, signed = false },
  }
  for n, step in ipairs(Guide.steps) do
    local words: mut {string} = { "agent", "ask", "--model", "haiku" }
    for _, word in ipairs(step) do
      words[#words + 1] = word
    end
    runs[#runs + 1] = { name = "r" .. tostring(n), words = words, signed = true }
  end
  runs[#runs + 1] = { name = "sessions", words = { "agent", "sessions" }, signed = false }
  return runs
end

local function complain(message: string)
  local _, _ = Fs.put(Fs.stderr, "guide: " .. message .. "\n")
end

--- One run of `binary` with `words` in `tidy`, its stdout and stderr written to `out`/`name`.out and .err; the line
--- the log keeps of it, or nil and why where it could not run.
local function record(binary: string, words: {string}, tidy: string, env: {string: string}, out: string,
                      name: string): string?, string
  local argv: mut {string} = { binary }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local started = Clock.monotonic_ns()
  local ran, trouble = Child.run(argv, { cwd = tidy, env = env, stdin = "null", stdout = "capture",
    stderr = "capture", timeout_ns = Clock.minutes(10) })
  if ran == nil then return nil, name .. ": " .. tostring(trouble) end
  local seconds = (Clock.monotonic_ns() - started) / 1e9
  local _, _ = Fs.write(out .. "/" .. name .. ".out", ran.stdout or "")
  local _, _ = Fs.write(out .. "/" .. name .. ".err", ran.stderr or "")
  return string.format("exit %d %.1f s: %s %s", Child.shell_status(ran), seconds, name, table.concat(words, " ")), ""
end

--- @param argv the words after the script's path
--- @param program this script's own path
local function run(argv: {string}, program: string): integer
  local given, out_given = argv[1], argv[2]
  if given == nil or out_given == nil or argv[3] ~= nil then
    local _, _ = Fs.put(Fs.stderr, "usage: bin/cosmic eval/guide.tl <cosmic-binary> <out-dir>\n")
    return 2
  end
  local host = sys.environ()
  local key = host["ANTHROPIC_API_KEY"] or ""
  local first, unsigned = Credential.signed(host, key)
  if first == nil then
    complain(unsigned .. ": each step calls the Claude API")
    return 2
  end
  -- Each step runs in `tidy`: a relative path would be read from there.
  local found, btrouble = Proc.find(given)
  if found == nil then
    complain(given .. ": " .. tostring(btrouble))
    return 2
  end
  local binary = assert(Fs.absolute(found))
  if Fs.stat(out_given) ~= nil then
    complain(out_given .. " exists: give a directory that does not yet")
    return 2
  end
  local made, mtrouble = Fs.mkdirs(out_given)
  if made == nil then
    complain(tostring(mtrouble))
    return 2
  end
  local out = assert(Fs.absolute(out_given))
  local script, strouble = Fs.absolute(program)
  if script == nil then
    complain(tostring(strouble))
    return 2
  end
  local eval = script:match("^(.*)/[^/]+%.tl$")
  if eval == nil then
    complain(program .. ": expected to run as .../eval/guide.tl")
    return 2
  end
  local home = out .. "/home"
  local tidy, trouble = Guide.lay(eval .. "/guide/testdata/tidy", home)
  if tidy == nil then
    complain(trouble)
    return 2
  end
  local log: mut {string} = {}
  local status = 0
  for _, each in ipairs(Guide.runs()) do
    local name, words = each.name, each.words
    local signed: {string: string}? = nil
    if each.signed then
      local now, refused = Credential.signed(host, key)
      if now == nil then
        complain(refused)
        status = 1
        break
      end
      signed = now
    end
    local env = environment(home, signed)
    local line, why = record(binary, words, tidy, env, out, name)
    if line == nil then
      complain(why)
      status = 1
      break
    end
    -- A step with a budget may end so by it.
    local budgeted = table.concat(words, " "):find(" --budget ", 1, true) ~= nil
    if name ~= "nokey" and not budgeted and line:sub(1, 7) ~= "exit 0 " then status = 1 end
    log[#log + 1] = line
    local _, _ = Fs.put(Fs.stdout, line .. "\n")
  end
  local _, _ = Fs.write(out .. "/log", table.concat(log, "\n") .. "\n")
  return status
end

--- The entry point: [`run`] with this script's path, Lua's `arg[0]`.
function Guide.main(argv: {string}): integer
  return run(argv, (assert(arg[0], "guide: no script path")))
end

return Guide
