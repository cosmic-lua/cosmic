--- Implements `check-islands`, which type-checks the files that `bin/cosmic-bootstrap` runs standalone. It checks
--- them in the checker's grammar using the release named in internal/ci/cosmic-driver.pin, which is the release
--- running this driver:
---
---     cosmic-ci check-islands [ROOT]
---
--- ROOT is the checkout directory (defaults to GITHUB_WORKSPACE). The driver runs from a copy of the checkout's
--- `internal/ci/`, staged at `internal/ci/` in the working directory (internal/ci/stage.tl).
---
--- The checked files are those listed in internal/ci/bootstrap-files.txt. The list is enforced at run time:
--- bin/cosmic-bootstrap refuses `--standalone` on an unlisted file in its checkout, and the entry point it hands out
--- (what `$(bin/cosmic-bootstrap)` prints) applies the same check. No unlisted file can run on the pinned release
--- through either path, and every listed file is checked here.
---
--- Each file is passed to the release to check alone ([`Islands.complaint`]), matching how the bootstrap's
--- `--standalone` reads a script. The release reads the file in cosmic's grammar and checks it with the standard
--- library it carries and no ceiling. Type-checking does not run the file, so no script needs its `--help` to be safe
--- or its tools (zig) installed. For a file with a finding, the check prints `file:line:column: message` on standard
--- error and exits 1. `compile --errors` is not used because it reads a project from a root, whereas this check reads
--- the lone file as the bootstrap runs it, with the globals a standalone run sees.
---
--- All of `internal/ci/` also runs on that release. Because the driver's own tests compile only the modules they
--- require, the release's check also runs over the staged `internal/ci/` ([`Islands.project`]), so files nothing
--- requires are checked too.
---
--- A process running on the release can always run its own binary, so bin/cosmic-bootstrap's check does not see
--- callers that use the pinned binary's own path. Reading [`Proc.executable`], [`Proc.relaunch`] and
--- [`Proc.relaunch_command`] in internal/ci/ finds these callers (also listed in internal/ci/README.md; a new caller
--- is the residual):
---
--- - this command ([`Islands.complaint`])
--- - internal/build/zig.tl (its `standalone(` calls, each counted here and named in the list)
--- - [`BuildPaths.directory`] in internal/ci/build_paths.tl, which runs internal/build/paths.tl that way (checked to
---   be listed)
--- - internal/ci/run_local.tl, which runs only internal/build/paths.tl that way and cannot use internal/ci/'s modules
---   because it runs standalone
---
--- The driver's program runs the cosmic named by internal/ci/launch.tl instead (never under a source run).
--- [`BuildPaths.driver`] refuses a `--standalone` of its own. Nothing automatically catches a new site in
--- internal/ci/ that relaunches the driver on a file; code review holds it.
local BuildPaths = require("internal.ci.build_paths")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Launch = require("internal.ci.launch")
local Proc = require("cosmic.proc")
local String = require("cosmic.string")

local record Islands
  --- What `check` found: the complaints, and how many files were checked.
  record Report
    complaints: {string}
    checked: integer
  end
  --- Returns a warning line if the binary at `path` may not be the release named by `pin` (the text of
  --- internal/ci/cosmic-driver.pin), for a run that found complaints. Returns "" if the binary's sha256 matches the
  --- pin's third line or if either cannot be read. Otherwise, returns a line noting that the findings may come from
  --- that binary and showing how to fetch the pinned release. A stale local copy of the driver can produce false
  --- findings.
  unpinned: function(path: string, pin: string): string
end

function Islands.unpinned(path: string, pin: string): string
  local lines = Islands.paths(pin)
  local want = lines[3]
  if want == nil or want:find("^%x+$") == nil then return "" end
  local bytes, _ = Fs.read(path)
  if bytes == nil then return "" end
  local got = Hash.hex_sha256(bytes)
  if got == want:lower() then return "" end
  return "the driver that ran (" .. path .. ", sha256 " .. got:sub(1, 12) .. ") is not the pinned release (sha256 " ..
    want:sub(1, 12) .. "), so these findings may be its own: fetch the pinned driver (COSMIC_BOOTSTRAP_VERIFY=1 sh " ..
    "bin/cosmic-bootstrap) and run the check again"
end

--- Returns true if `line` is a comment in a shell, YAML, Lua or Teal file.
local function is_comment(line: string): boolean
  return line:find("^%s*#") ~= nil or line:find("^%s*%-%-") ~= nil
end

--- Returns the file paths from `standalone(root, "<file>.tl", ...)` calls in internal/build/zig.tl, which run
--- `<file>` on the pinned release's binary. Returns nil and an error message if a call cannot be parsed because its
--- file argument is not a string literal on the call's own line, which would leave the file unchecked. Every call
--- site is counted, not only those that match.
local function zig_runs(zig: string): {string}?, string
  local runs: mut {string} = {}
  local number = 0
  for line in (zig .. "\n"):gmatch("([^\n]*)\n") do
    number = number + 1
    if not is_comment(line) and line:find("function standalone%(") == nil then
      local calls = select(2, (" " .. line):gsub("[^%w_]standalone%(", ""))
      local found = 0
      for file in line:gmatch('standalone%(root, "([%w_/%.%-]+%.tl)"') do
        runs[#runs + 1] = file
        found = found + 1
      end
      if calls ~= found then
        return nil, "internal/build/zig.tl:" .. tostring(number) .. ": calls standalone( with a file that is not a string literal " ..
          "on that line, which would leave it unchecked; write it as standalone(root, \"internal/build/<file>.tl\", ...)"
      end
    end
  end
  return runs, ""
end

--- Returns the paths listed in `text` (such as internal/ci/bootstrap-files.txt), one per line. Strips `#` comments,
--- skips blank lines, and trims whitespace (including CR) from both ends of each line. bin/cosmic-bootstrap reads the
--- list the same way in shell, and internal/build/ci_tree_test.tl copies this logic because it cannot require
--- internal/ci/.
function Islands.paths(text: string): {string}
  local paths: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    local path = String.trim((line:gsub("#.*$", "")))
    if path ~= "" then paths[#paths + 1] = path end
  end
  return paths
end

--- Returns the files listed in `root`'s internal/ci/bootstrap-files.txt, verifying that each exists and that every
--- file internal/build/zig.tl runs on the pinned release's binary is listed. internal/build/ci_tree_test.tl holds
--- these files to internal/ci/strict-files.txt because the pinned release runs them with no ceiling. Returns nil and
--- an error message if the lists cannot be read or disagree.
function Islands.files(root: string): {string}?, string
  local text, trouble = Fs.read(root .. "/internal/ci/bootstrap-files.txt")
  if text == nil then return nil, "internal/ci/bootstrap-files.txt: " .. tostring(trouble) end
  local listed = Islands.paths(text)
  local known: mut {string:boolean} = {}
  for _, path in ipairs(listed) do
    known[path] = true
    local status, _ = Fs.status(root .. "/" .. path)
    if status == nil or not status.exists then
      return nil, "internal/ci/bootstrap-files.txt lists " .. path .. ", which is not in the checkout: remove the stale entry"
    end
  end
  local zig, zig_trouble = Fs.read(root .. "/internal/build/zig.tl")
  if zig == nil then return nil, "internal/build/zig.tl: " .. tostring(zig_trouble) end
  local runs, runs_why = zig_runs(zig)
  if runs == nil then return nil, runs_why end
  -- internal/ci/build_paths.tl runs it by the driver's own path, as the resolver of the build directory.
  local run_paths: mut {string} = { "internal/build/paths.tl" }
  for _, path in ipairs(runs) do
    run_paths[#run_paths + 1] = path
  end
  for _, path in ipairs(run_paths) do
    if known[path] ~= true then
      return nil, path .. " is run on the pinned release's binary (by internal/build/zig.tl, or as the build directory's resolver " ..
        "by internal/ci/build_paths.tl) and internal/ci/bootstrap-files.txt does not list it: add it, so it is type-checked there"
    end
  end
  return listed, ""
end

--- Runs `cosmic <words>` in `cwd` using the running driver and returns the child result, or nil and a failure. The
--- driver is the pinned release in CI and the tree's own tool in checkout tests.
local function asked(words: {string}, cwd: string, env: {string:string}, timeout_ns: integer): (Child.Result) | (nil, Failure)
  -- BuildPaths.driver refuses a line that runs a file alone; this one only checks it.
  local driver = BuildPaths.driver({}, env)
  local argv: mut {string} = {}
  for _, word in ipairs(driver.argv) do
    argv[#argv + 1] = word
  end
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  return Child.run(argv, { env = driver.env, fds = driver.fds, cwd = cwd, stdin = "null",
    stdout = "capture", stderr = "capture", timeout_ns = timeout_ns })
end

--- Checks `path`, a script in checkout `root`, alone under the running driver in cosmic's grammar. Returns nil if the
--- check exits 0 with no `file:line:column:` finding or syntax error. Otherwise, returns the reported errors or the
--- reason the check did not run.
function Islands.complaint(root: string, path: string, env: {string:string}): string?
  local answer, why = asked({ "check", "--standalone", path }, root, env, Clock.seconds(60))
  if answer == nil then return "could not run the driver: " .. tostring(why) end
  if answer.timed_out then return "the driver's standalone check did not finish in 60 s" end
  local output = ((answer.stdout or "") .. (answer.stderr or "")):gsub("check: FAIL  ", "")
  local said: mut {string} = {}
  for line in output:gmatch("[^\n]+") do
    if line:find("^[^%s]+:%d+:%d+: ") ~= nil or line:find("^[^%s]+: %d+ errors? of ") ~= nil then
      said[#said + 1] = line
    end
  end
  if #said > 0 then
    return table.concat(said, "\n") .. "\nbin/cosmic-bootstrap runs this file on the pinned release, not on the tree: " ..
      "use only APIs of the pinned release, or move the pin (doc/contributing.md, \"moving the driver pin\")"
  end
  -- A check that stopped for another reason (such as an unreadable file) produces no finding lines.
  if answer.code ~= 0 then
    local first = String.trim(output:match("^[^\n]*") or "")
    return "its check exited " .. tostring(answer.code) .. ", not 0" .. (if first ~= "" then ": " .. first else "" end)
  end
  return nil
end

--- Checks each file in `paths` under `root` and returns the named complaints along with how many files were checked.
function Islands.check(root: string, paths: {string}, env: {string:string}): Islands.Report
  local complaints: mut {string} = {}
  local checked = 0
  for _, path in ipairs(paths) do
    checked = checked + 1
    local complaint = Islands.complaint(root, path, env)
    if complaint ~= nil then
      complaints[#complaints + 1] = path .. " (listed in internal/ci/bootstrap-files.txt): " .. complaint
    end
  end
  return { complaints = complaints, checked = checked }
end

--- Compiles the standard library files listed in `root`'s internal/build/seed.txt using the running release, and
--- returns nil if all compile or an error message if not. Editing a standard library file does not trigger a boot
--- (`is_library` in internal/build/identity.tl), so new syntax in one would otherwise be refused first in CI; editing
--- any other file in that list boots the tool. This check verifies only that the files compile: checking that the
--- release generates the same Lua as the tree's own generator (`lang/SEED_DIFFERS`) is done by a boot, and therefore
--- by CI.
function Islands.library(root: string, env: {string:string}): string?
  local text, trouble = Fs.read(root .. "/internal/build/seed.txt")
  if text == nil then return "internal/build/seed.txt: " .. tostring(trouble) end
  local made, made_why = Fs.mkdtemp("cosmic-islands-")
  if made == nil then return "could not create compile directory: " .. tostring(made_why) end
  local words: mut {string} = { "compile", "-o", made }
  for _, path in ipairs(Islands.paths(text)) do
    if String.starts_with(path, "cosmic/") or String.starts_with(path, "internal/cosmic/") then
      words[#words + 1] = path
    end
  end
  local answer, why: Child.Result?, Failure? = nil, nil
  if #words > 3 then answer, why = asked(words, root, env, Clock.seconds(60)) end
  local _, _ = Fs.remove_tree(made)
  if #words == 3 or (answer ~= nil and answer.ok) then return nil end
  if answer == nil then return "could not run the driver: " .. tostring(why) end
  if answer.timed_out then
    return "the driver's compile of the standard library's seed files did not finish in 60 s"
  end
  return "the pinned release does not compile the standard library's files of internal/build/seed.txt, which a boot " ..
    "starts from: write them in the syntax it has, or move the pin (doc/contributing.md, \"moving the driver pin\")\n" ..
    String.trim((answer.stdout or "") .. (answer.stderr or ""))
end

--- Runs the running release's check on `internal/ci/` in `project`, and returns nil if it finds no errors or an error
--- message otherwise. `project` is the staged directory the driver runs in: a copy of `cmd/ci/` and `internal/ci/`
--- with nothing from cosmic's own tree, which the release refuses. Because the driver's tests compile only what they
--- require, a file nothing requires is reached only here.
function Islands.project(project: string, env: {string:string}): string?
  local answer, why = asked({ "check" }, project, env, Clock.seconds(120))
  if answer == nil then return "could not run the driver: " .. tostring(why) end
  if answer.timed_out then return "the driver's check of internal/ci/ did not finish in 120 s" end
  if answer.code ~= 0 then
    return "the pinned release's check refuses internal/ci/ (internal/ci/cosmic-driver.pin, which these files run on):\n" ..
      String.trim((answer.stdout or "") .. (answer.stderr or ""))
  end
  return nil
end

--- Runs `cosmic-ci check-islands [ROOT]` (ROOT defaults to GITHUB_WORKSPACE). Checks the files
--- internal/ci/bootstrap-files.txt lists under ROOT, the standard library files a boot starts from
--- ([`Islands.library`]), and the staged internal/ci/ of the working directory as a whole.
function Islands.command(argv: {string}): integer
  local root = argv[1] or Env.all()["GITHUB_WORKSPACE"]
  if root == nil or root == "" then
    local _, _ = Descriptor.put(Descriptor.stderr, "check-islands: name the checkout: check-islands ROOT, or set GITHUB_WORKSPACE\n")
    return 2
  end
  local code = Islands.verdict(root)
  if code ~= 0 then return code end
  local refusal = Islands.library(root, Env.all()) or Islands.project(".", Env.all())
  if refusal ~= nil then
    local _, _ = Descriptor.put(Descriptor.stderr, "check-islands: " .. refusal .. "\n")
    return 1
  end
  return 0
end

--- Returns the status [`Islands.command`] uses for the listed files in the checkout `root`, before checking
--- `internal/ci/` as a whole.
function Islands.verdict(root: string): integer
  local files, why = Islands.files(root)
  if files == nil then
    local _, _ = Descriptor.put(Descriptor.stderr, "check-islands: " .. why .. "\n")
    return 1
  end
  local pin, pin_trouble = Fs.read(root .. "/internal/ci/cosmic-driver.pin")
  if pin == nil then
    local _, _ = Descriptor.put(Descriptor.stderr, "check-islands: " .. root .. "/internal/ci/cosmic-driver.pin: " .. tostring(pin_trouble) .. "\n")
    return 2
  end
  local report = Islands.check(root, files, Env.all())
  local complaints, checked = report.complaints, report.checked
  if #complaints > 0 then
    -- A complaint holds the compiler's lines: each is indented under its file.
    local indented = table.concat(complaints, "\n"):gsub("\n", "\n  ")
    -- The driver's program names no binary to compare: the text beside it names an entry point, or a test's cosmic.
    local self = if Launch.cosmic() == nil then (Proc.executable()) else nil end
    local stale = if self ~= nil then Islands.unpinned(self, pin) else "" end
    local _, _ = Descriptor.put(Descriptor.stderr, "check-islands: " .. String.counted(#complaints, "island") ..
        " not clean under the pinned cosmic-driver (internal/ci/cosmic-driver.pin, release " .. pin:sub(1, 12) ..
        "):\n  " .. indented .. "\n" .. (if stale ~= "" then "check-islands: " .. stale .. "\n" else "" end))
    return 1
  end
  local _, _ = Descriptor.put(Descriptor.stdout, "check-islands: " .. String.counted(checked, "file") ..
      " type-check under the pinned cosmic-driver\n")
  return 0
end

return Islands
