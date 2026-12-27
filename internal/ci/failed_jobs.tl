--- What the failed jobs of a run of ci.yml say failed: the error
--- annotations `cosmic-ci failures` writes ([`internal.ci.failures`]), one per
--- failing test or finding, read through GitHub's API. The commands that
--- re-run, bisect or report a failed run share it.
local Failures = require("internal.ci.failures")
local GithubApi = require("internal.ci.github_api")
local Shape = require("cosmic.shape")
local String = require("cosmic.string")

local record FailedJobs
  --- A failed job, and what it said failed.
  record Job
    name: string
    said: {string}
    --- Whether it said that the compiler refuses a file of the tree ([`Failures.UNBUILT`]).
    unbuilt: boolean
  end
  --- What the failed jobs of a run said failed, as a set; `bare` where a
  --- job failed and said nothing.
  record Run
    messages: {string:boolean}
    bare: boolean
    --- Whether one said that the tree holds a file the compiler refuses, as
    --- each job that boots it does ([`Failures.UNBUILT`]).
    unbuilt: boolean
    --- The jobs that failed, or ended otherwise than passed.
    jobs: {FailedJobs.Job}
    --- The names of the jobs that passed.
    passed: {string:boolean}
  end
end

--- What is read of a job of a run, and of an annotation of a job.
local record JobItem
  id: integer
  name?: string
  conclusion?: string
end
local record JobsAnswer
  jobs: {JobItem}
end
local JOBS <const> = Shape.record_of("JobsAnswer")
local record AnnotationItem
  annotation_level?: string
  title?: string
  message?: string
end
local ANNOTATION <const> = Shape.record_of("AnnotationItem")

--- The error annotations (the lines `cosmic-ci failures` writes) of the
--- failed jobs of the last attempt of the run `run_id`; `bare` where a job failed with none (a runner lost, a time
--- limit, a cancel).
function FailedJobs.of(client: GithubApi.Client, repository: string,
                       run_id: integer): FailedJobs.Run
  local text = assert(GithubApi.get(client, "repos/" .. repository .. "/actions/runs/" ..
      tostring(run_id) .. "/jobs?filter=latest&per_page=100"))
  local messages: mut {string:boolean} = {}
  local bare, unbuilt = false, false
  local jobs: mut {FailedJobs.Job} = {}
  local passed: mut {string:boolean} = {}
  for _, job in ipairs(assert(JOBS:decode_into(text)).jobs) do
    local ended = job.conclusion or "none"
    local lines: mut {string} = {}
    local refused = false
    if ended == "failure" then
      local said = assert(GithubApi.get(client, "repos/" .. repository .. "/check-runs/" ..
          tostring(job.id) .. "/annotations?per_page=100"))
      local notes = assert(Shape.decode_into(said, Shape.list(ANNOTATION.spec)))
      for _, note in ipairs(notes) do
        -- The runner's own line for any failed step says nothing of why.
        local said_why = note.message ~= nil and note.message:find("^Process completed with exit code") == nil
        if note.annotation_level == "failure" and note.message ~= nil and said_why then
          messages[note.message] = true
          refused = refused or String.ends_with(note.title or "", Failures.UNBUILT)
          lines[#lines + 1] = note.message
        end
      end
      unbuilt = unbuilt or refused
      bare = bare or #lines == 0
    elseif ended ~= "success" and ended ~= "skipped" and ended ~= "neutral" then
      -- timed_out, cancelled, startup_failure: the runner's doing, so a re-run may help.
      bare = true
    end
    if ended == "success" then
      passed[job.name or ""] = true
    elseif ended ~= "skipped" and ended ~= "neutral" then
      jobs[#jobs + 1] = { name = job.name or "", said = lines, unbuilt = refused }
    end
  end
  return { messages = messages, bare = bare, unbuilt = unbuilt, jobs = jobs, passed = passed }
end

return FailedJobs
