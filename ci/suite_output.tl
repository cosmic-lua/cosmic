-- What a suite's `cosmic test` said of itself, read from its output: the
-- summary line internal/build/test.tl ends a run with,
--
--     test: 1994 tests passed in 193 modules; 0 ran, 1994 stood, 2385 ms; sandboxed
--     test: 2 of 1994 tests failed, 0 infrastructure errors, 2385 ms; sandboxed
--
-- and the tests it skipped. A run that said no summary -- one timed out, or
-- failed before its tests ran -- yields no figures, never an error.
local record SuiteOutput
  --- A reason tests were skipped for, and how many were.
  record Skip
    reason: string
    count: integer
  end

  record Figures
    --- "pass" or "fail", from the summary line; nil without one.
    verdict?: string
    ran?: integer
    stood?: integer
    --- What the line of a run that passed says after its time: "sandboxed", or why not.
    sandbox?: string
  end
  --- A suite's figures and how it ended ([`SuiteOutput.status`]).
  record Read
    figures: Figures
    status: string
  end
end

local function number(text: string?): integer?
  if text == nil then return nil end
  return math.tointeger(tonumber(text))
end

--- The figures `text`, a suite's stdout, holds: its last summary line's.
function SuiteOutput.parse(text: string): SuiteOutput.Figures
  local figures: SuiteOutput.Figures = {}
  for raw in text:gmatch("[^\n]+") do
    local line = raw:gsub("\r$", "")
    -- A line cut before its elapsed time is no summary.
    local passed = line:match("^test: %d+ tests? passed in (.*, %d+ ms.*)$")
    if passed then
      figures = { verdict = "pass", ran = number(passed:match("; (%d+) ran, ")),
        stood = number(passed:match(" (%d+) stood, ")), sandbox = passed:match(", %d+ ms; (.*)$") or "" }
    elseif line:find("^test: %d+ of %d+ tests? failed, %d+ infrastructure errors?, %d+ ms") then
      figures = { verdict = "fail" }
    end
  end
  return figures
end

--- How a suite ended, given `figures`, what its output
--- said, and `code`, its exit status: "timeout" where the driver ended
--- it (status 124); "fail" where it exited otherwise than 0, whatever
--- its summary said, since the exit status decides; else its
--- summary line's verdict, or
--- "unreported" where it said none because it stopped before its tests'
--- end.
function SuiteOutput.status(figures: SuiteOutput.Figures, code: integer): string
  if code == 124 then return "timeout" end
  if code ~= 0 then return "fail" end
  return figures.verdict or "unreported"
end

--- What `text`, a suite's stdout, and `code`, its exit status, say of it:
--- its figures (`parse`) and its status (`status`). A suite the driver
--- ended (status 124) has no figures: a summary line in its output is some
--- test's own nested run's, never the suite's, which it did not reach.
function SuiteOutput.read(text: string, code: integer): SuiteOutput.Read
  local figures = SuiteOutput.parse(text)
  local status = SuiteOutput.status(figures, code)
  if status == "timeout" then figures = {} end
  return { figures = figures, status = status }
end

--- The reason of a skipped test with what differs from test to test taken
--- out: a scratch path under /tmp/cosmic-test-, which names the test's own
--- directory, becomes `<dir>`.
local function generic_reason(reason: string): string
  return (reason:gsub("/tmp/cosmic%-test%-[^%s:)]*", "<dir>"))
end

--- Each reason a skipped test gave in `text`, a suite's stdout (its
--- `test: SKIP  <module> <test>: <reason>` lines, and the
--- `test: SKIP  <module>: N tests, <reason>` lines that count a module's
--- tests that gave one reason, and `test: SKIP  N tests in M modules, <reason>`
--- lines that count a reason several modules gave), with how many gave it, the most first,
--- ties by reason.
function SuiteOutput.skips(text: string): {SuiteOutput.Skip}
  local counts: mut {string:integer} = {}
  for raw in text:gmatch("[^\n]+") do
    local line = raw:gsub("\r$", "")
    local n, counted = line:match("^test: SKIP  %S+: (%d+) tests, (.*)$")
    if n == nil then
      -- A reason more than one module gave: `test: SKIP  N tests in M modules, <reason>`.
      n, counted = line:match("^test: SKIP  (%d+) tests in %d+ modules, (.*)$")
    end
    local reason = counted or line:match("^test: SKIP  %S+ %S+: (.*)$")
    if reason ~= nil then
      local key = generic_reason(reason)
      counts[key] = (counts[key] or 0) + (math.tointeger(tonumber(n)) or 1)
    end
  end
  local out: mut {SuiteOutput.Skip} = {}
  for reason, count in pairs(counts) do
    out[#out + 1] = { reason = reason, count = count }
  end
  table.sort(out, function(a: SuiteOutput.Skip, b: SuiteOutput.Skip): boolean
    if a.count ~= b.count then return a.count > b.count end
    return a.reason < b.reason
  end)
  return out
end

--- The skips of suite `name`, from its stdout `text`, as a page of the
--- run's summary: a heading with the total and a table of each reason with
--- its count; "" where nothing was skipped. A report only: nothing fails
--- for a skip.
function SuiteOutput.skip_report(name: string, text: string): string
  local reasons = SuiteOutput.skips(text)
  if #reasons == 0 then return "" end
  local total = 0
  for _, row in ipairs(reasons) do
    total = total + row.count
  end
  local lines: mut {string} = { "### Skipped tests: " .. name .. " (" .. tostring(total) .. ")\n\n",
    "| tests | reason |\n| ---: | --- |\n" }
  for _, row in ipairs(reasons) do
    local escaped = (row.reason:gsub("[|`*<>]", "\\%0"))
    lines[#lines + 1] = "| " .. tostring(row.count) .. " | " .. escaped .. " |\n"
  end
  lines[#lines + 1] = "\n"
  return table.concat(lines)
end

return SuiteOutput
