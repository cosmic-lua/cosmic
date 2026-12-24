--- `check-islands`, which type-checks the files `bin/cosmic-bootstrap` runs standalone on the release
--- ci/cosmic-driver.pin names, in the new checker's grammar, on that release, the one
--- running this driver:
---
---     cosmic-ci check-islands [ROOT]
---
--- ROOT is the checkout (default GITHUB_WORKSPACE); the driver runs from a copy of its `ci/`, staged at `ci/` of the
--- working directory (.github/scripts/cosmic-driver.sh). The files are those ci/bootstrap-files.txt
--- lists. The list is enforced where the run happens: bin/cosmic-bootstrap refuses `--standalone` on a file of its
--- checkout that is not listed, and the entry point it hands out (what `$(bin/cosmic-bootstrap)` prints) applies the
--- same check, so a file cannot run on the pinned release unlisted by either; every listed file is checked here. Each is
--- given to the release to check alone ([`Islands.complaint`]), the check of a script as the bootstrap's `--standalone` reads it: the
--- release reads it in the new grammar and holds it to its checker with the standard library it carries and no ceiling,
--- and it type-checks without running the file, so no script needs its `--help` to be safe or its tools (zig) installed.
--- A file that has a finding says so on standard error as `file:line:column: message` and exits 1. `compile
--- --errors` is not used: it reads a project from a root, where the check reads the lone file as the bootstrap runs
--- it, with the globals the standalone run meets.
---
--- All of `ci/` also runs on that release, and the driver's own tests compile only the modules they require, so the
--- release's check is run over the staged `ci/` as well ([`Islands.project`]): a file nothing requires is held
--- to its checker too.
---
--- The users of the pinned binary's own path, which bin/cosmic-bootstrap's check does not see (a process running on the
--- release can always run its own binary), as found by reading the [`Proc.executable`], [`Proc.relaunch`] and [`Proc.relaunch_command`] of ci/ (the
--- list is in ci/README.md; a new one is the residual): this command ([`Islands.complaint`]), internal/build/zig.tl (its
--- `standalone(` calls, each counted here and named in the list), [`BuildPaths.directory`] of ci/build_paths.tl,
--- which runs internal/build/paths.tl that way (checked to be listed), and ci/run_local.tl, which runs only internal/build/paths.tl that
--- way and cannot use ci/'s modules: it runs standalone. A host program of the driver, as a test runs it, runs the cosmic
--- ci/launch.tl names instead (never under a source run). [`BuildPaths.driver`] refuses a `--standalone` of its own. A new
--- site in ci/ that relaunches the driver on a file is not caught by anything; code review holds it.
local BuildPaths = require("ci.build_paths")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Descriptor = require("ci.descriptor")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Launch = require("ci.launch")
local Proc = require("cosmic.proc")
local String = require("cosmic.string")

local record Islands
  --- What `check` found: the complaints, and how many files were checked.
  record Report
    complaints: {string}
    checked: integer
  end
  --- Why the binary at `path` may not be the release `pin` (the text of ci/cosmic-driver.pin) names, for a run that
  --- found complaints: "" where its sha256 is the pin's third line, or where either cannot be read; else a line that
  --- says the findings may be that binary's own, and how to fetch the pinned one. A stale local copy of the driver
  --- once gave a false finding that cost a rerun.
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

--- Whether `line` is a comment of a shell, YAML, Lua or Teal file.
local function is_comment(line: string): boolean
  return line:find("^%s*#") ~= nil or line:find("^%s*%-%-") ~= nil
end

--- The `standalone(root, "<file>.tl", ...)` calls of internal/build/zig.tl, which run `<file>` on the pinned release's binary,
--- by path. Nil with why where a call is not one this reads: its file not a string literal on the call's own line,
--- which would leave the file unchecked. Every call site is counted, not only the ones that match.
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

--- The paths `text`, a list such as ci/bootstrap-files.txt, names: one a line, with what a `#` starts dropped, blank
--- lines left out and white space (a CR too) trimmed from both ends of each. bin/cosmic-bootstrap reads the list the
--- same way in shell, and internal/build/ci_tree_test.tl, which cannot require ci/, copies this.
function Islands.paths(text: string): {string}
  local paths: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    local path = String.trim((line:gsub("#.*$", "")))
    if path ~= "" then paths[#paths + 1] = path end
  end
  return paths
end

--- The files ci/bootstrap-files.txt of `root` lists, each checked to be there (internal/build/ci_tree_test.tl holds them to
--- ci/strict-files.txt, since the pinned release runs them with no ceiling), and the files internal/build/zig.tl runs on that release's binary,
--- each checked to be listed. Nil with why where the lists cannot be read or one disagrees.
function Islands.files(root: string): {string}?, string
  local text, trouble = Fs.read(root .. "/ci/bootstrap-files.txt")
  if text == nil then return nil, "ci/bootstrap-files.txt: " .. tostring(trouble) end
  local listed = Islands.paths(text)
  local known: mut {string:boolean} = {}
  for _, path in ipairs(listed) do
    known[path] = true
    local status, _ = Fs.status(root .. "/" .. path)
    if status == nil or not status.exists then
      return nil, "ci/bootstrap-files.txt lists " .. path .. ", which is not in the checkout: remove the stale entry"
    end
  end
  local zig, zig_trouble = Fs.read(root .. "/internal/build/zig.tl")
  if zig == nil then return nil, "internal/build/zig.tl: " .. tostring(zig_trouble) end
  local runs, runs_why = zig_runs(zig)
  if runs == nil then return nil, runs_why end
  -- ci/build_paths.tl runs it by the driver's own path, as the resolver of the build directory.
  local run_paths: mut {string} = { "internal/build/paths.tl" }
  for _, path in ipairs(runs) do
    run_paths[#run_paths + 1] = path
  end
  for _, path in ipairs(run_paths) do
    if known[path] ~= true then
      return nil, path .. " is run on the pinned release's binary (by internal/build/zig.tl, or as the build directory's resolver " ..
        "by ci/build_paths.tl) and ci/bootstrap-files.txt does not list it: add it, so it is type-checked there"
    end
  end
  return listed, ""
end

--- What the running driver answers to `cosmic <words>` in `cwd`. The driver is the pinned release in CI, and the
--- tree's own tool in the tests of a checkout.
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

--- What is wrong with `path`, a script of the checkout `root`, as the running driver reads it in the new grammar: nil
--- where its check of the file alone says no `file:line:column:` of a finding or a syntax error and exits 0, else what
--- it said or why it did not run.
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
  -- A check that stopped for another reason (a file it cannot read) said no finding.
  if answer.code ~= 0 then
    local first = String.trim(output:match("^[^\n]*") or "")
    return "its check exited " .. tostring(answer.code) .. ", not 0" .. (if first ~= "" then ": " .. first else "" end)
  end
  return nil
end

--- The complaints about the files of `paths` under `root`, each named, and how many were checked.
function Islands.check(root: string, paths: {string}, env: {string:string}): Islands.Report
  local complaints: mut {string} = {}
  local checked = 0
  for _, path in ipairs(paths) do
    checked = checked + 1
    local complaint = Islands.complaint(root, path, env)
    if complaint ~= nil then
      complaints[#complaints + 1] = path .. " (listed in ci/bootstrap-files.txt): " .. complaint
    end
  end
  return { complaints = complaints, checked = checked }
end

--- What the running release says of the standard library's files among those a boot has it compile
--- (internal/build/seed.txt of `root`), or nil where it compiles each: an edit to one starts no boot
--- (internal/build/identity.tl's `is_library`), so new syntax in one would else be refused first in CI. An edit to any
--- other file of that list boots the tool. This asks only that they compile: that the release writes the same Lua for one
--- as the tree's own generator does (`lang/SEED_DIFFERS`) is asked by a boot, so by CI's.
function Islands.library(root: string, env: {string:string}): string?
  local text, trouble = Fs.read(root .. "/internal/build/seed.txt")
  if text == nil then return "internal/build/seed.txt: " .. tostring(trouble) end
  local made, made_why = Fs.mkdtemp("cosmic-islands-")
  if made == nil then return "no directory to compile to: " .. tostring(made_why) end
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

--- What the running release's check says about `ci/` of `project` (the stage the driver runs in: a directory
--- that holds a copy of `ci/` and nothing of cosmic's own tree, which the release refuses), as that release lays out and
--- checks it, or nil where it finds nothing. The driver's tests compile what they require, so a file nothing requires
--- is reached only here.
function Islands.project(project: string, env: {string:string}): string?
  local answer, why = asked({ "check" }, project, env, Clock.seconds(120))
  if answer == nil then return "could not run the driver: " .. tostring(why) end
  if answer.timed_out then return "the driver's check of ci/ did not finish in 120 s" end
  if answer.code ~= 0 then
    return "the pinned release's check refuses ci/ (ci/cosmic-driver.pin, which these files run on):\n" ..
      String.trim((answer.stdout or "") .. (answer.stderr or ""))
  end
  return nil
end

--- `driver.tl check-islands [ROOT]`: the files ci/bootstrap-files.txt lists under ROOT (default GITHUB_WORKSPACE), the
--- standard library's files a boot starts from ([`Islands.library`]), the
--- staged ci/ of the working directory as a whole, and that ci/islands.txt lists none, since the pinned release would
--- read a file it lists as Teal.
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

--- What [`Islands.command`] returns for the listed files of the checkout `root`, before the check of `ci/` as a whole.
function Islands.verdict(root: string): integer
  local list = root .. "/ci/islands.txt"
  local text, trouble = Fs.read(list)
  if text == nil then
    local _, _ = Descriptor.put(Descriptor.stderr, "check-islands: " .. list .. ": " .. tostring(trouble) .. "\n")
    return 2
  end
  local listed = Islands.paths(text)
  if #listed > 0 then
    local _, _ = Descriptor.put(Descriptor.stderr, "check-islands: " .. list .. " lists " .. table.concat(listed, ", ") ..
        ", which the pinned release would read as Teal; the list is empty now\n")
    return 1
  end
  local files, why = Islands.files(root)
  if files == nil then
    local _, _ = Descriptor.put(Descriptor.stderr, "check-islands: " .. why .. "\n")
    return 1
  end
  local pin, pin_trouble = Fs.read(root .. "/ci/cosmic-driver.pin")
  if pin == nil then
    local _, _ = Descriptor.put(Descriptor.stderr, "check-islands: " .. root .. "/ci/cosmic-driver.pin: " .. tostring(pin_trouble) .. "\n")
    return 2
  end
  local report = Islands.check(root, files, Env.all())
  local complaints, checked = report.complaints, report.checked
  if #complaints > 0 then
    -- A complaint holds the compiler's lines: each is indented under its file.
    local indented = table.concat(complaints, "\n"):gsub("\n", "\n  ")
    -- A host program of the driver (a test) runs another cosmic, which is no copy of the release.
    local self = if Launch.cosmic() == nil then (Proc.executable()) else nil end
    local stale = if self ~= nil then Islands.unpinned(self, pin) else "" end
    local _, _ = Descriptor.put(Descriptor.stderr, "check-islands: " .. String.counted(#complaints, "island") ..
        " not clean under the pinned cosmic-driver (ci/cosmic-driver.pin, release " .. pin:sub(1, 12) ..
        "):\n  " .. indented .. "\n" .. (if stale ~= "" then "check-islands: " .. stale .. "\n" else "" end))
    return 1
  end
  local _, _ = Descriptor.put(Descriptor.stdout, "check-islands: " .. String.counted(checked, "file") ..
      " type-check under the pinned cosmic-driver\n")
  return 0
end

return Islands
