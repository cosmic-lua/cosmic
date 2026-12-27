--- What the driver's commands read of a run of CI alike: GitHub's times, and what a job of the run is by its name.
local record Report
  is_join: function(name: string): boolean
  is_platform_job: function(name: string): boolean
  seconds_of: function(value: any): integer?
end

--- The jobs of ci.yml that test nothing, beside the join
--- ([`Report.is_join`]): the one that chooses the rest (internal/ci/jobs.tl;
--- `train ref` until December 2026). Every other job of a run
--- is a job of the platform matrix, named by its leg (or,
--- on a pull request and a train, `check` or `product`, a part of linux-x86_64's)
--- or a job of the checked suite (`linux-x86_64-checked`, its shares, its
--- narrowing run), which run beside them.
local other_jobs <const>: {string:boolean} = { jobs = true, ["train ref"] = true }

--- Seconds since 1970 of an ISO 8601 UTC time as GitHub writes one
--- ("2026-09-28T12:34:56Z"), or nil for anything else (JSON null).
function Report.seconds_of(value: any): integer?
  if not value is string then return nil end
  local y, mo, d, h, mi, s = value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)")
  if not y then return nil end
  local year, month = math.tointeger(tonumber(y)), math.tointeger(tonumber(mo))
  local day = math.tointeger(tonumber(d))
  -- Days from the civil date (Howard Hinnant's days_from_civil).
  if assert(month) <= 2 then year = assert(year) - 1 end
  local era = assert(year) // 400
  local yoe = assert(year) - era * 400
  local mp = (assert(month) + 9) % 12
  local doy = (153 * mp + 2) // 5 + assert(day) - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  local days = era * 146097 + doe - 719468
  return days * 86400 + assert(math.tointeger(tonumber(h))) * 3600 +
    assert(math.tointeger(tonumber(mi))) * 60 + assert(math.tointeger(tonumber(s)))
end

--- Whether `name` names the join, the job that fails where any other does
--- (ci.yml). Where a run is cancelled before the join starts, GitHub names
--- it by the expression ci.yml chooses its name with.
function Report.is_join(name: string): boolean
  return name == "ci" or name == "gate" or name:find("'gate'$") ~= nil
end

--- Whether `name` is a platform leg's job, or one of the checked jobs',
--- which run beside the legs and can be a run's slowest: not the join, nor the choice of jobs.
function Report.is_platform_job(name: string): boolean
  return other_jobs[name] ~= true and not Report.is_join(name)
end

return Report
