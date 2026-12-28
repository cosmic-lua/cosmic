--- Repeats the lines of a failed command that report what failed where a reader of the job can find them: as
--- `::error::` annotations on the run's page, on the job's summary page, and saved in
--- `$RUNNER_TEMP/cosmic-ci/failures.txt` for a step near the job's end (`cosmic-ci failures`) to print. Cleanup steps
--- follow a failed step, so the failed step's last lines are far from the end of the log. A command that writes its
--- output to files and prints it only after it finishes is registered while it runs ([`Failures.begin`]), so
--- `cosmic-ci failures` prints the end of that output if the job ends while the command is running (a time limit or a
--- cancel).
local Context = require("internal.ci.context")
local Descriptor = require("internal.ci.descriptor")
local Fs = require("cosmic.fs")
local Seams = require("internal.ci.seams")

local record Failures
  --- Ends the title of each annotation of a command that ended because
  --- the tree holds a file the compiler refuses ([`Failures.keep`]).
  UNBUILT: string
end

Failures.UNBUILT = ": the tree does not build"

--- Maximum number of lines kept from one command, taking the first lines.
local limit <const> = 40

--- Maximum number of kept lines turned into annotations: GitHub shows 10 errors per step.
local annotated <const> = 10

--- A line longer than this is cut, so that one long line cannot fill the
--- summary page.
local width <const> = 400

--- Patterns matching lines that report a failure: a test or tree-check verdict (internal/build/test_report.tl,
--- internal/build/fix/init.tl), a checker or C compiler finding (`file:line:column: ...`), a linker or git error, or
--- a refusal from the tool itself.
local patterns <const>: {string} = {
  "^test: FAIL  ",
  "^test: ERROR  ",
  "^fix: FAIL  ",
  "^check: FAIL  ",
  "^error: ",
  "^[^%s:]+:%d+:%d+: error: ",
  "^[^%s:]+:%d+:%d+: fatal error: ",
  "^ld%.lld: error: ",
  "^fatal: ",
  "^[^%s:]+%.tl:%d+:%d+: .-%(%l[%l%d_]*%)",
  "a C function no test enters",
  "^cosmic: .*refused",
  "^cosmic: .*did not compile",
  "^cosmic: boot: ",
}

local function failing(line: string): boolean
  for _, pattern in ipairs(patterns) do
    if line:find(pattern) then return true end
  end
  return false
end

--- Returns the unique lines of `text` that report a failure, in order, up to `limit` lines, each cut at `width`.
function Failures.pick(text: string): {string}
  local picked: mut {string} = {}
  local seen: mut {string:boolean} = {}
  for line in text:gmatch("[^\n]+") do
    local plain = line:gsub("\r$", "")
    if failing(plain) and seen[plain] == nil then
      seen[plain] = true
      if #plain > width then
        -- Cut before a continuation byte, so no UTF-8 character is cut in half.
        local cut = width
        while cut > 0 and ((plain:byte(cut + 1) or 0) & 0xC0) == 0x80 do cut = cut - 1 end
        plain = plain:sub(1, cut) .. "..."
      end
      picked[#picked + 1] = plain
      if #picked == limit then break end
    end
  end
  return picked
end

--- Returns the path where the job stores the kept failure lines, inside the driver's directory.
function Failures.path(): string
  return Context.directory() .. "/failures.txt"
end

--- Escapes `text` for an annotation body: GitHub ends an annotation at a newline and reads `%` as the start of an
--- escape.
local function escaped(text: string): string
  return (text:gsub("%%", "%%25"):gsub("\r", "%%0D"):gsub("\n", "%%0A"))
end

--- Escapes `text` for an annotation property, including `:` and `,`, which end a property.
local function property(text: string): string
  return (escaped(text):gsub(":", "%%3A"):gsub(",", "%%2C"))
end

--- Repeats the lines of `text` that report why `phase` failed: as annotations on stdout and on the job summary page
--- in GitHub Actions, and in [`Failures.path`]. Does nothing if no line matches. Output failures are ignored: the
--- command's own status decides the step.
---
--- Set `unbuilt` to true if the command ended because the compiler refuses a file in the tree: the title then says so
--- (which no line printed by a test can), and a leading error line is always included.
function Failures.keep(phase: string, text: string, unbuilt?: boolean)
  if unbuilt == true then
    phase = phase .. Failures.UNBUILT
    text = "error: the compiler refuses the tree, so this job ends before its tests\n" .. text
  end
  local lines = Failures.pick(text)
  if #lines == 0 then return end
  local seams = Seams.calls()
  local actions = seams.env_get("GITHUB_ACTIONS") == "true"
  local said = "\n" .. phase .. " failed; what it reported:\n"
  for index, line in ipairs(lines) do
    said = said .. line .. "\n"
    if actions and index <= annotated then
      local _, _ = seams.fs_put(Descriptor.stdout, "::error title=" .. property(phase) .. "::" .. escaped(line) .. "\n")
    end
  end
  if actions then
    -- A fence longer than any run of backticks a kept line holds.
    local fence = "```"
    for _, line in ipairs(lines) do
      for run in line:gmatch("`+") do
        if #run >= #fence then fence = string.rep("`", #run + 1) end
      end
    end
    local _, _ = pcall(Context.summarize, "\n**" .. phase .. " failed:**\n\n" .. fence .. "\n" ..
        table.concat(lines, "\n") .. "\n" .. fence .. "\n")
  end
  local _, _ = pcall(function()
    assert(seams.fs_append(Failures.path(), said))
  end)
end

--- Returns the directory inside the driver's directory where running commands that write their output to files are
--- recorded, one file per command.
local function running_directory(): string
  return Context.directory() .. "/running"
end

--- Count of commands this process has registered as running, used to name the next command's file.
local record Named
  mut count: integer
end
local named: Named = { count = 0 }

--- Records `phase` as running with its output going to `out` and `err`, until the returned path is passed to
--- [`Failures.done`]. Several commands can run at once. If the file cannot be written, no error is raised and `done`
--- ignores the returned path.
function Failures.begin(phase: string, out: string, err: string): string
  named.count = named.count + 1
  local directory = running_directory()
  local name = directory .. "/" .. tostring(named.count)
  local _, _ = pcall(function()
    assert(Fs.mkdirs(directory))
    assert(Fs.write(name, phase .. "\n" .. out .. "\n" .. err .. "\n"))
  end)
  return name
end

--- Marks the command registered under `name` by [`Failures.begin`] as finished.
function Failures.done(name: string)
  local _, _ = Fs.remove(name)
end

--- Runs `run` with `phase` recorded as running ([`Failures.begin`]), and marks it finished when `run` returns or
--- raises.
function Failures.during(phase: string, out: string, err: string, run: function())
  local name = Failures.begin(phase, out, err)
  local ran, why = pcall(run)
  Failures.done(name)
  if not ran then error(why, 0) end
end

--- Maximum number of trailing lines and bytes that [`Failures.command`] prints from a running command's output files.
local tail_lines <const> = 100
local tail_bytes <const> = 16384

--- Returns the last `tail_lines` lines of `text`, at most `tail_bytes` bytes.
local function tail(text: string): string
  local cut = text:sub(-tail_bytes)
  local starts: mut {integer} = {}
  local at = 1
  while at <= #cut do
    starts[#starts + 1] = at
    local newline = cut:find("\n", at, true)
    if newline == nil then break end
    at = newline + 1
  end
  local from = math.max(1, #starts - tail_lines + 1)
  -- A window cut from a longer text starts mid-line: start at its second line if it has one.
  if from == 1 and #cut < #text and #starts > 1 then from = 2 end
  return cut:sub(starts[from] or 1)
end

--- Runs `cosmic-ci failures`: prints what [`Failures.keep`] saved, in a step near the job's end, so a reader at the
--- end of the log finds why the job failed. Also prints the end of a command's output if the job ended while that
--- command was running.
function Failures.command(_words: {string}): integer
  local seams = Seams.calls()
  local text, _ = seams.fs_read(Failures.path())
  local said: string
  if text == nil or text == "" then
    said = "failures: no step kept a line that says what failed; read the failed step's log\n"
  else
    said = "failures: summary of what the failed steps reported:\n" .. text
  end
  local names, _ = Fs.list(running_directory())
  local numbered: mut {integer} = {}
  for _, name in ipairs(names or {}) do
    local n = math.tointeger(tonumber(name))
    if n ~= nil then numbered[#numbered + 1] = n end
  end
  table.sort(numbered)
  for _, n in ipairs(numbered) do
    local running, _ = seams.fs_read(running_directory() .. "/" .. tostring(n))
    local phase, out, err = (running or ""):match("^([^\n]+)\n([^\n]+)\n([^\n]+)\n$")
    if phase ~= nil and out ~= nil and err ~= nil then
      said = said .. "failures: the job was ended while " .. phase .. " was running; end of its output:\n"
      for _, path in ipairs({ out, err }) do
        local kept, _ = seams.fs_read(path)
        if kept ~= nil and kept ~= "" then
          said = said .. tail(kept) .. (if kept:sub(-1) == "\n" then "" else "\n" end)
        end
      end
    end
  end
  local _, _ = seams.fs_put(Descriptor.stdout, said)
  return 0
end

return Failures
