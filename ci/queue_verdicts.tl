--- The verdicts the merge queue reached for a commit, for the relay
--- (relay.yml), which saves them as main's a minute after the merge, and
--- for main's push of the same commit. Main moves only through the queue, and the commit the
--- queue tested is the commit main's push runs (ci.yml). The queue's run
--- saves no cache of its own (a merge_group's cache is scoped to its
--- ref), so without these main's push ran its whole native suite again
--- for the commit the queue had just passed, standing on no verdict.
---
--- Each of the queue's legs trims its verdicts to what its suite job used
--- (ci/verdicts.tl) and uploads them as `queue-verdicts-<leg>`.
--- Main's push of the same leg finds that run (`queue-run`), downloads
--- the artifact, and merges its rows into the verdicts it restored
--- (`verdicts-merge`), before its suites. Its suites then stand on what
--- the queue reached and run only the tests whose keys differ.
--- The queue's next entries, built on that commit once it is on main,
--- take them in the same way ([`QueueVerdicts.find_base`]).
---
--- A row is keyed by everything its test was given (internal/build/declared_key.tl):
--- the host, the runtime, the harness, the store and the test. A row
--- of the queue's stands for a test of the push only where the push's key
--- is the same. So taking them in decides how many tests stand, never
--- whether a verdict is right, as a restore of the cache does. Neither
--- step fails the leg: a run with no rows to take runs its tests.
local Fs = require("cosmic.fs")
local Env = require("cosmic.env")
local Github = require("ci.github")
local String = require("cosmic.string")
local Shape = require("cosmic.shape")
local Sqlite = require("cosmic.sqlite")

local record QueueVerdicts
  --- What a merge came to: standard output and the diagnostics.
  record Said
    code: integer
    out: string
    err: string
  end
  --- A merge-queue entry, named by its ref ([`QueueVerdicts.entry_of`]).
  record Entry
    pr: string
    on: string
  end
  REF_JOB: string
  GATE_JOB: string
  RECHECK_STEP: string
end

--- How long one lookup may take, in seconds.
local LOOKUP_SECONDS <const> = 30

--- What a run on the list of runs, its repository, and an artifact on a
--- run's list are read for.
local record RunRow
  id?: any
  head_sha?: any
  head_branch?: any
  head_repository?: any
  run_attempt?: any
end
local RUN_ROW <const> = Shape.record_of("RunRow")
local record RepositoryRow
  full_name?: any
end
local REPOSITORY_ROW <const> = Shape.record_of("RepositoryRow")
local record RunList
  workflow_runs?: {any}
end
local RUN_LIST <const> = Shape.record_of("RunList")
local record ArtifactRow
  id?: any
  name?: any
  expired?: any
end
local ARTIFACT_ROW <const> = Shape.record_of("ArtifactRow")
local record ArtifactList
  artifacts?: {any}
end
local ARTIFACT_LIST <const> = Shape.record_of("ArtifactList")

--- How many of the newest runs that tested a commit, or of a pull
--- request's failed tries, are asked for the artifact: a run the queue
--- started again (its entry put back) holds a newer id.
local TRIED <const> = 5

--- Whether `item`, a run on the list, is a merge-queue run of `sha` in
--- `repository` itself (its branch the queue's, `gh-readonly-queue/`),
--- and its id.
local function queue_run_of(item: any, repository: string, sha: string): integer?
  local run, _ = RUN_ROW:into(item)
  if run == nil or run.head_sha ~= sha then return nil end
  local branch = run.head_branch
  if not (branch is string) or branch:sub(1, #"gh-readonly-queue/") ~= "gh-readonly-queue/" then
    return nil
  end
  local from, _ = REPOSITORY_ROW:into(run.head_repository)
  if from == nil or from.full_name ~= repository then return nil end
  local id = run.id
  if id is integer then return id end
  return nil
end

--- The ids of the merge-queue runs of ci.yml that tested `sha` in
--- `repository`, newest first and at most TRIED, with the queue branch
--- of the newest; nil and why where the list cannot be read.
local record QueueRuns
  ids: {integer}
  --- Each run's queue branch, by id.
  branches: {integer:string}
  --- Each run's attempt, by id: 1 for a run never run again.
  attempts: {integer:integer}
  --- The newest run's queue branch, "" where there is none.
  newest_branch: string
end
local function queue_runs(host: Github.Host, repository: string, sha: string): QueueRuns?, string
  local path = "repos/" .. repository .. "/actions/workflows/ci.yml/runs?event=merge_group&head_sha=" ..
    sha .. "&per_page=20"
  local pages = Github.ask(host, path, false, LOOKUP_SECONDS)
  if pages == nil then return nil, "GitHub did not answer which merge-queue runs tested " .. sha end
  local listed, trouble = RUN_LIST:decode_into(pages[1] or "")
  if listed == nil then return nil, "the list of runs: " .. trouble end
  local ids: mut {integer} = {}
  local branches: mut {integer:string} = {}
  local attempts: mut {integer:integer} = {}
  for _, item in ipairs(listed.workflow_runs or {}) do
    local id = queue_run_of(item, repository, sha)
    if id ~= nil then
      ids[#ids + 1] = id
      local row = assert(RUN_ROW:into(item))
      branches[id] = tostring(row.head_branch)
      local attempt = row.run_attempt
      attempts[id] = if attempt is integer then attempt else 0 end
    end
  end
  table.sort(ids, function(a: integer, b: integer): boolean return a > b end)
  while #ids > TRIED do table.remove(ids) end
  return { ids = ids, branches = branches, attempts = attempts, newest_branch = if ids[1] ~= nil then branches[ids[1]] or "" else "" end }, ""
end

--- Whether run `id` holds an artifact `name` that has not expired, and why
--- not.
local function holds_artifact(host: Github.Host, repository: string, id: integer, name: string): boolean, string
  local path = "repos/" .. repository .. "/actions/runs/" .. tostring(id) .. "/artifacts?name=" .. name
  local pages = Github.ask(host, path, false, LOOKUP_SECONDS)
  if pages == nil then
    return false, "GitHub did not answer which artifacts run " .. tostring(id) .. " holds"
  end
  local listed, trouble = ARTIFACT_LIST:decode_into(pages[1] or "")
  if listed == nil then return false, "the list of artifacts: " .. trouble end
  for _, item in ipairs(listed.artifacts or {}) do
    local artifact, _ = ARTIFACT_ROW:into(item)
    if artifact ~= nil and artifact.name == name and artifact.expired == false then
      return true, ""
    end
  end
  return false, "run " .. tostring(id) .. " holds no " .. name .. " that has not expired"
end

--- The id of the one artifact `name` that run `id` holds and that has
--- not expired; nil and why where it holds none or more than one.
local function tried_artifact(host: Github.Host, repository: string, id: integer, name: string): integer?, string
  local path = "repos/" .. repository .. "/actions/runs/" .. tostring(id) .. "/artifacts?name=" .. name
  local pages = Github.ask(host, path, false, LOOKUP_SECONDS)
  if pages == nil then
    return nil, "GitHub did not answer which artifacts run " .. tostring(id) .. " holds"
  end
  local listed, trouble = ARTIFACT_LIST:decode_into(pages[1] or "")
  if listed == nil then return nil, "the list of artifacts: " .. trouble end
  local found: integer? = nil
  for _, item in ipairs(listed.artifacts or {}) do
    local artifact, _ = ARTIFACT_ROW:into(item)
    if artifact == nil then
      return nil, "the list of artifacts names one GitHub did not describe"
    end
    local artifact_id = artifact.id
    if artifact.name == name and artifact.expired == false then
      if found ~= nil or not (artifact_id is integer) then
        return nil, "run " .. tostring(id) .. " holds more than one " .. name .. ", or one of no id"
      end
      found = artifact_id
    end
  end
  if found == nil then
    return nil, "run " .. tostring(id) .. " holds no " .. name .. " that has not expired"
  end
  return found, ""
end

--- `driver.tl queue-run`: writes `run=<id>` to $GITHUB_OUTPUT, the newest
--- merge-queue run of ci.yml that tested SHA and uploaded ARTIFACT, in
--- GITHUB_REPOSITORY. Where it finds none it says why and writes nothing:
--- the push runs its tests. 2 where the step names no commit, artifact or
--- repository, else 0.
function QueueVerdicts.find(env: {string:string}, host: Github.Host): integer
  local sha, name, repository = env["SHA"] or "", env["ARTIFACT"] or "", env["GITHUB_REPOSITORY"] or ""
  if not Github.is_commit(sha) or not name:match("^[%w._-]+$") or not repository:match("^[%w._-]+/[%w._-]+$") then
    local _, _ = Fs.put(Fs.stderr, "queue-run: SHA, ARTIFACT and GITHUB_REPOSITORY must name a commit, " ..
        "an artifact and a repository\n")
    return 2
  end
  local runs, why = queue_runs(host, repository, sha)
  if runs ~= nil then
    why = "no merge-queue run of this repository tested " .. sha
    for _, id in ipairs(runs.ids) do
      local held, absent = holds_artifact(host, repository, id, name)
      if held then
        host.output("run=" .. tostring(id))
        host.print("merge-queue run " .. tostring(id) .. " tested " .. sha .. " and uploaded " .. name)
        return 0
      end
      why = absent
    end
  end
  Github.say(host, "no verdicts from the merge queue: " .. why .. "; the push runs what they would have answered")
  return 0
end

function QueueVerdicts.find_command(_argv: {string}): integer
  local env = Env.all()
  return QueueVerdicts.find(env, Github.live(env))
end

--- What a merge-queue run that failed left for its pull request's next
--- try. A queue run saves no cache, so what a try whose suite the
--- deadline stopped (COSMIC_TEST_DEADLINE) reached is kept only here,
--- and the next run of the same pull request takes it in before its
--- suites: a release leg that failed uploads the rows it used as
--- `queue-tried-verdicts-<job>`, and one whose suite passed left them as
--- `queue-verdicts-<leg>` for main's push; a checked shard and the
--- narrowing suite upload theirs as `queue-tried-verdicts-<job>` whether
--- they pass or fail, which the same share of the entries built on that
--- run reads too ([`QueueVerdicts.find_base`]).
---
--- Only a try built on main with this try's change. A merge-queue commit
--- holds the entries queued ahead of it too, and an entry dropped from the
--- queue never merges; a pull request's earlier head never merges either.
--- The code a run ran can write any row, so a try is taken only where
--- GitHub's own record shows it ran merged code and this try's change:
--- the commit its entry was put on is on main, and its commit changes the
--- same files, by name, name before, content and mode, as this try's
--- does over its own base ([`change_of`]). Its ref must hold no cache now, and
--- its jobs must have found none there before and after they ran
--- ([`refused_caches`]): a cache there may have been written by code
--- that never merges ([`QueueVerdicts.ref_caches`]). Only a run's
--- first attempt: an attempt again keeps the earlier one's artifacts and
--- the jobs it did not run again, so what GitHub says of its jobs need
--- not be of the attempt that uploaded the rows.
---
--- A product or portable job's next try takes its leg's suite rows,
--- so its portable suite reruns only the tests that run the portable
--- artifact itself (some 1.6k), and where a newer failed try holds only
--- those suite rows, it takes them over an older try's own.
---
--- TODO: upload the rows a release leg's product, portable and
--- regressions parts used where they pass too, so the next try and the
--- next entry rerun none of the tests that run the portable artifact,
--- once a day of the checked and narrowing jobs' uploads shows what one
--- costs (a leg's `queue-verdicts` is some 44 MB).

--- How many of the newest failed merge-queue runs are read for the pull
--- request's: some 14 hours of the queue's failures on 2026-11-24.
local FAILED_LISTED <const> = 50

--- The entry a merge-queue ref, `refs/heads/gh-readonly-queue/<base>/pr-<n>-<sha>`
--- or its branch alone, is of: `pr`, the pull request's number as text,
--- and `on`, `<sha>`, the commit the entry was put on (main's, or the
--- entry's ahead of it); nil for any other ref.
function QueueVerdicts.entry_of(ref: string): QueueVerdicts.Entry?
  local branch = ref:match("^refs/heads/(.*)$") or ref
  local pr, on = branch:match("^gh%-readonly%-queue/[%w._/-]-/pr%-(%d+)%-(%x+)$")
  if pr == nil or on == nil or not Github.is_commit(on) then return nil end
  return { pr = pr, on = on }
end

--- What a comparison of two commits is read for.
local record CompareRow
  status?: any
end
local COMPARE_ROW <const> = Shape.record_of("CompareRow")

--- Whether commit `sha` is `head` or one of its ancestors in
--- `repository`: `head` is it or is ahead of it. False where GitHub does
--- not say.
local function under(host: Github.Host, repository: string, sha: string, head: string): boolean
  local pages = Github.ask(host, "repos/" .. repository .. "/compare/" .. sha .. "..." .. head, false, LOOKUP_SECONDS)
  local compared, _ = COMPARE_ROW:decode_into((pages or {})[1] or "")
  if compared == nil then return false end
  return compared.status == "identical" or compared.status == "ahead"
end

--- Whether commit `sha` is on main in `repository`: main is it or is
--- ahead of it. False where GitHub does not say. The branch is named by
--- its full ref, which no tag named main can answer.
local function on_main(host: Github.Host, repository: string, sha: string): boolean
  return under(host, repository, sha, "refs/heads/main")
end

--- What a comparison's changed file is read for.
local record FileRow
  filename?: any
  previous_filename?: any
  status?: any
  sha?: any
end
local FILE_ROW <const> = Shape.record_of("FileRow")
local record ChangeRow
  status?: any
  files?: {any}
end
local CHANGE_ROW <const> = Shape.record_of("ChangeRow")

--- The most files a comparison lists; one that lists as many may hold more.
local LISTED_FILES <const> = 300

--- What a commit's tree, and an entry of it, is read for.
local record TreeEntry
  path?: any
  mode?: any
end
local TREE_ENTRY <const> = Shape.record_of("TreeEntry")
local record TreeRow
  truncated?: any
  tree?: {any}
end
local TREE_ROW <const> = Shape.record_of("TreeRow")

--- The mode of each of `paths` in commit `sha`'s tree in `repository`,
--- by path; nil where GitHub does not say, cuts the tree short, names
--- none for one of them, or names one twice.
local function modes_of(host: Github.Host, repository: string, sha: string, paths: {string}): {string:string}?
  local pages = Github.ask(host, "repos/" .. repository .. "/git/trees/" .. sha .. "?recursive=1", false, LOOKUP_SECONDS)
  local listed, _ = TREE_ROW:decode_into((pages or {})[1] or "")
  if listed == nil or listed.truncated ~= false or listed.tree == nil then return nil end
  local wanted: mut {string:boolean} = {}
  for _, path in ipairs(paths) do
    wanted[path] = true
  end
  local modes: mut {string:string} = {}
  for _, item in ipairs(listed.tree) do
    local entry, _ = TREE_ENTRY:into(item)
    if entry == nil then return nil end
    local path, mode = entry.path, entry.mode
    if path is string and wanted[path] == true then
      if not (mode is string) or modes[path] ~= nil then return nil end
      modes[path] = mode
    end
  end
  for _, path in ipairs(paths) do
    if modes[path] == nil then return nil end
  end
  return modes
end

--- A commit's change over a base, as [`change_of`] reads it: `text`,
--- each changed file's name, the name it had before, its status and its
--- content's blob, sorted, one a line; `head`, the commit; and
--- `staying`, the files it does not remove.
local record Change
  text: string
  head: string
  staying: {string}
end

--- What commit `head` changes over `base` in `repository`, as GitHub
--- says. Nil where GitHub does not say, `head` is not ahead of `base`,
--- the list may be cut, or a file that stays has no blob named. GitHub
--- names no file's mode here: [`moded`] adds them.
local function change_of(host: Github.Host, repository: string, base: string, head: string): Change?
  local pages = Github.ask(host, "repos/" .. repository .. "/compare/" .. base .. "..." .. head, false, LOOKUP_SECONDS)
  local compared, _ = CHANGE_ROW:decode_into((pages or {})[1] or "")
  if compared == nil or compared.status ~= "ahead" then return nil end
  local files = compared.files
  if files == nil or #files >= LISTED_FILES then return nil end
  local lines: mut {string} = {}
  local staying: mut {string} = {}
  for _, item in ipairs(files) do
    local file, _ = FILE_ROW:into(item)
    if file == nil then return nil end
    local name, before, status, blob = file.filename, file.previous_filename, file.status, file.sha
    if not (name is string) or not (status is string) then return nil end
    local content, was = "", ""
    if blob is string and blob ~= "" then
      content = blob
    elseif status ~= "removed" then
      return nil
    end
    if before is string then was = before end
    if status ~= "removed" then staying[#staying + 1] = name end
    lines[#lines + 1] = name .. "\0" .. was .. "\0" .. status .. "\0" .. content
  end
  table.sort(lines)
  return { text = table.concat(lines, "\n"), head = head, staying = staying }
end

--- `change`'s text and, after it, the mode in its commit's tree of each
--- file it keeps, sorted, one a line; nil where [`modes_of`] is.
local function moded(host: Github.Host, repository: string, change: Change): string?
  local modes = modes_of(host, repository, change.head, change.staying)
  if modes == nil then return nil end
  local lines: mut {string} = {}
  for _, name in ipairs(change.staying) do
    lines[#lines + 1] = name .. "\0" .. (modes[name] or "")
  end
  table.sort(lines)
  return change.text .. "\n\n" .. table.concat(lines, "\n")
end

--- What a listing of caches is read for.
local record CacheList
  total_count?: any
end
local CACHE_LIST <const> = Shape.record_of("CacheList")

--- How many caches `ref` holds in `repository`; nil where GitHub does
--- not say.
local function caches_of(host: Github.Host, repository: string, ref: string): integer?
  local pages = Github.ask(host, "repos/" .. repository .. "/actions/caches?ref=" .. ref .. "&per_page=1", false,
    LOOKUP_SECONDS)
  local listed, _ = CACHE_LIST:decode_into((pages or {})[1] or "")
  if listed == nil then return nil end
  local total = listed.total_count
  if total is integer then return total end
  return nil
end

--- What a run's job, and its step, is read for. A run lists at most 100
--- jobs a page; a run whose count of jobs is not those on the first
--- page is not taken.
local record StepRow
  name?: any
  conclusion?: any
end
local STEP_ROW <const> = Shape.record_of("StepRow")
local record JobRow
  name?: any
  conclusion?: any
  steps?: {any}
end
local JOB_ROW <const> = Shape.record_of("JobRow")
local record JobList
  total_count?: any
  jobs?: {any}
end
local JOB_LIST <const> = Shape.record_of("JobList")

--- The job of ci.yml that refuses a merge-queue run whose ref holds a
--- cache before any job restores one, and the gate's step that refuses
--- it again after every job.
QueueVerdicts.REF_JOB = "merge-queue ref"
QueueVerdicts.GATE_JOB = "ci"
QueueVerdicts.RECHECK_STEP = "refuse a cache the merge-queue ref saved, after every job"

--- Whether run `id` in `repository` refused its ref's caches and found
--- none, both before its jobs and after them, as GitHub says: its
--- [`QueueVerdicts.REF_JOB`] job and its gate's
--- [`QueueVerdicts.RECHECK_STEP`] step succeeded, each named once. A
--- cache may be deleted or evicted after the run, so a ref that holds
--- none now does not show the run restored none.
local function refused_caches(host: Github.Host, repository: string, id: integer): boolean
  local pages = Github.ask(host, "repos/" .. repository .. "/actions/runs/" .. tostring(id) .. "/jobs?per_page=100",
    false, LOOKUP_SECONDS)
  local listed, _ = JOB_LIST:decode_into((pages or {})[1] or "")
  if listed == nil or listed.jobs == nil or listed.total_count ~= #listed.jobs then return false end
  local before, after = 0, 0
  for _, item in ipairs(listed.jobs) do
    local job, _ = JOB_ROW:into(item)
    if job == nil then return false end
    if job.name == QueueVerdicts.REF_JOB then
      if job.conclusion ~= "success" then return false end
      before = before + 1
    elseif job.name == QueueVerdicts.GATE_JOB then
      for _, entry in ipairs(job.steps or {}) do
        local step, _ = STEP_ROW:into(entry)
        if step == nil then return false end
        if step.name == QueueVerdicts.RECHECK_STEP then
          if step.conclusion ~= "success" then return false end
          after = after + 1
        end
      end
    end
  end
  return before == 1 and after == 1
end

--- How many entries back, from the entry's base, `queue-base-run` looks
--- for a run that left its rows: of 85 queue runs built behind an entry
--- not yet merged (2026-12-11/12), 80 found an ended one within 5, 11 at the first.
local BASE_HOPS <const> = 5

--- How many of a commit's newest queue runs `queue-base-run` asks for
--- rows: a commit has one, or a few where its entry was queued again.
local BASE_TRIED <const> = 2

--- How long the walk may take in all, in seconds: past it, the suites run
--- their tests rather than hold a runner for lookups.
local BASE_SECONDS <const> = 120

--- `driver.tl queue-base-run`: as `queue-run` ([`QueueVerdicts.find`]),
--- for a merge-queue entry, HEAD, built on SHA: the newest merge-queue
--- run of SHA that uploaded ARTIFACT, or where none did yet, of the
--- commit SHA's own entry was built on, and so back, BASE_HOPS commits
--- at most. The entry's legs take those rows in before their suites, so
--- a test the entry's change does not reach stands. Main's restored
--- cache cannot give them: an entry starts as its base merges, before
--- the relay (relay.yml) saves that run's rows a minute or more later,
--- macOS has no relay at all, and most entries are built on one ahead of
--- them that has not merged yet.
--- The rows a run uploads are what its code wrote ([`find_tried`]'s
--- rule), so only a run of a commit HEAD holds is taken (GitHub's
--- comparison says HEAD is it or ahead of it): its code is in HEAD's tree,
--- which HEAD's own legs run, so taking its rows trusts no code HEAD's
--- run does not. A run may also have restored a cache that code which
--- never merges wrote ([`QueueVerdicts.ref_caches`]), so only a run that
--- refused its ref's caches before and after its jobs, whose ref holds
--- none now, is taken, as `queue-tried-run` takes one: the run's gate has
--- ended. (The queue merges an entry only once every entry ahead of it
--- passed: the ruleset's `ALLGREEN` grouping.) Where a comparison fails
--- or says HEAD does not hold the commit, it stops: a commit further back
--- is no better known. Where it finds none it says why and writes
--- nothing. It writes `run=<id>` and `artifact=<id>`, as
--- `queue-tried-run` does. 2 as `queue-run`, else 0.
function QueueVerdicts.find_base(env: {string:string}, host: Github.Host): integer
  local sha, head = env["SHA"] or "", env["HEAD"] or ""
  local name, repository = env["ARTIFACT"] or "", env["GITHUB_REPOSITORY"] or ""
  if not Github.is_commit(sha) or not Github.is_commit(head) or not name:match("^[%w._-]+$") or
      not repository:match("^[%w._-]+/[%w._-]+$") then
    local _, _ = Fs.put(Fs.stderr, "queue-base-run: SHA, HEAD, ARTIFACT and GITHUB_REPOSITORY must name two " ..
        "commits, an artifact and a repository\n")
    return 2
  end
  local why = ""
  local at = sha
  local deadline = host.now() + BASE_SECONDS
  for hop = 1, BASE_HOPS do
    if host.now() > deadline then
      why = "the lookups took over " .. String.counted(BASE_SECONDS, "second") .. ", " ..
        String.counted(hop - 1, "commit") .. " back"
      break
    end
    local runs, trouble = queue_runs(host, repository, at)
    if runs == nil then
      why = trouble
      break
    end
    why = "no merge-queue run of this repository tested " .. at
    for n, id in ipairs(runs.ids) do
      if n > BASE_TRIED or host.now() > deadline then break end
      -- By the id the lookup checked, as [`find_tried`]'s: a run attempted
      -- again holds a newer artifact of the same name. A first attempt
      -- only: the jobs [`refused_caches`] reads are the newest attempt's,
      -- and an older attempt's artifact may be the one left.
      local held: integer? = nil
      local absent = "run " .. tostring(id) .. " was run again, so its jobs may not be its artifact's"
      if runs.attempts[id] == 1 then held, absent = tried_artifact(host, repository, id, name) end
      why = absent
      if held ~= nil then
        if not under(host, repository, at, head) then
          why = at .. " is not " .. head .. " or behind it (or GitHub did not say), so run " .. tostring(id) ..
            "'s rows are not taken"
          Github.say(host, "no verdicts from the entry's base: " .. why .. "; the suites run what they would have answered")
          return 0
        end
        local branch = runs.branches[id]
        if branch == nil or QueueVerdicts.entry_of(branch) == nil then
          why = "run " .. tostring(id) .. " names no merge-queue branch"
          held = nil
        elseif caches_of(host, repository, "refs/heads/" .. branch) ~= 0 then
          why = "run " .. tostring(id) .. "'s ref holds a cache, or GitHub does not say"
          held = nil
        elseif not refused_caches(host, repository, id) then
          why = "run " .. tostring(id) .. " did not refuse its ref's caches before and after its jobs (or has not ended)"
          held = nil
        end
      end
      if held ~= nil then
        host.output("run=" .. tostring(id))
        host.output("artifact=" .. tostring(held))
        local whose = if hop == 1 then ", the entry's base," else ", " .. tostring(hop - 1) .. " back from the entry's base," end
        host.print("merge-queue run " .. tostring(id) .. " tested " .. at .. whose .. " and uploaded " .. name)
        return 0
      end
    end
    local entry = QueueVerdicts.entry_of(runs.newest_branch)
    if entry == nil then break end
    at = entry.on
  end
  Github.say(host, "no verdicts from the entry's base (" .. String.counted(BASE_HOPS, "commit") .. " back at most): " .. why ..
      "; the suites run what they would have answered")
  return 0
end

function QueueVerdicts.find_base_command(_argv: {string}): integer
  local env = Env.all()
  return QueueVerdicts.find_base(env, Github.live(env))
end

--- A failed run of the pull request: its id, the commit its entry was
--- put on, its own commit and its ref.
local record Tried
  id: integer
  on: string
  sha: string
  ref: string
end

--- `item`, a run on the list, where it is a merge-queue run in
--- `repository` itself of pull request `entry`, other than run `own`.
local function tried_run_of(item: any, repository: string, entry: string, own: integer?): Tried?
  local run, _ = RUN_ROW:into(item)
  if run == nil then return nil end
  local branch = run.head_branch
  if not (branch is string) then return nil end
  local of = QueueVerdicts.entry_of(branch)
  if of == nil or of.pr ~= entry then return nil end
  local from, _ = REPOSITORY_ROW:into(run.head_repository)
  if from == nil or from.full_name ~= repository then return nil end
  local id, sha = run.id, run.head_sha
  if run.run_attempt ~= 1 then return nil end
  if id is integer and id ~= own and sha is string and Github.is_commit(sha) then
    return { id = id, on = of.on, sha = sha, ref = "refs/heads/" .. branch }
  end
  return nil
end

--- The failed merge-queue runs of ci.yml for pull request
--- `entry` in `repository`, other than `own`, newest first and at most
--- TRIED; nil and why where the list cannot be read.
local function tried_runs(host: Github.Host, repository: string, entry: string, own: integer?): {Tried}?, string
  local path = "repos/" .. repository .. "/actions/workflows/ci.yml/runs?event=merge_group&status=failure&per_page=" ..
    tostring(FAILED_LISTED)
  local pages = Github.ask(host, path, false, LOOKUP_SECONDS)
  if pages == nil then return nil, "GitHub did not answer which merge-queue runs failed" end
  local listed, trouble = RUN_LIST:decode_into(pages[1] or "")
  if listed == nil then return nil, "the list of runs: " .. trouble end
  local runs: mut {Tried} = {}
  for _, item in ipairs(listed.workflow_runs or {}) do
    local tried = tried_run_of(item, repository, entry, own)
    if tried ~= nil then runs[#runs + 1] = tried end
  end
  table.sort(runs, function(a: Tried, b: Tried): boolean return a.id > b.id end)
  while #runs > TRIED do table.remove(runs) end
  return runs, ""
end

--- `driver.tl queue-tried-run`: writes `run=<id>` and `artifact=<id>`
--- to $GITHUB_OUTPUT: the newest merge-queue run of ci.yml in
--- GITHUB_REPOSITORY, other than RUN_ID (this run), that failed at its
--- first attempt for the pull request HEAD_REF is of, was built on a
--- commit of main with the change SHA makes over BASE_SHA (this run's),
--- and refused its ref's caches before and after its jobs; and the one
--- ARTIFACT it uploaded, or else the one PASSED_ARTIFACT, where it names
--- one: what its leg's suite job uploads where its suite passes. Where it finds
--- none it says why and writes nothing: the run's suites run their
--- tests. 2 where the step names no queue ref, artifact, repository, base
--- or commit, or a PASSED_ARTIFACT that is no artifact's name, else 0.
function QueueVerdicts.find_tried(env: {string:string}, host: Github.Host): integer
  local ref, name, repository = env["HEAD_REF"] or "", env["ARTIFACT"] or "", env["GITHUB_REPOSITORY"] or ""
  local passed = env["PASSED_ARTIFACT"] or ""
  local queued = QueueVerdicts.entry_of(ref)
  if queued == nil or not name:match("^[%w._-]+$") or not repository:match("^[%w._-]+/[%w._-]+$") or
      not passed:match("^[%w._-]*$") then
    local _, _ = Fs.put(Fs.stderr, "queue-tried-run: HEAD_REF, ARTIFACT, PASSED_ARTIFACT and GITHUB_REPOSITORY " ..
        "must name a merge-queue ref, an artifact, an artifact or nothing, and a repository\n")
    return 2
  end
  local entry = queued.pr
  local base, sha = env["BASE_SHA"] or "", env["SHA"] or ""
  if not Github.is_commit(base) or not Github.is_commit(sha) then
    local _, _ = Fs.put(Fs.stderr, "queue-tried-run: BASE_SHA and SHA must name this run's base and commit\n")
    return 2
  end
  local own = math.tointeger(tonumber(env["RUN_ID"] or ""))
  local mine = change_of(host, repository, base, sha)
  if mine == nil then
    Github.say(host, "no verdicts from an earlier try: GitHub did not say what " .. sha .. " changes over " ..
        base .. "; the suites run what they would have answered")
    return 0
  end
  local mine_moded: string? = nil
  local runs, trouble = tried_runs(host, repository, entry, own)
  local why = if runs == nil then trouble else "no failed merge-queue run of pull request " .. entry .. " is listed" end
  for _, tried in ipairs(runs or {}) do
    local id = tried.id
    local held: integer? = nil
    local absent = "run " .. tostring(id) .. " was built on " .. tried.on .. ", which is not on main"
    if on_main(host, repository, tried.on) then
      absent = "run " .. tostring(id) .. " tested another change than this run's"
      local change = change_of(host, repository, tried.on, tried.sha)
      if change ~= nil and change.text == mine.text then
        -- The trees are read only for a change that matches otherwise.
        mine_moded = mine_moded or moded(host, repository, mine)
        absent = "GitHub did not say the modes of the files " .. sha .. " or run " .. tostring(id) .. "'s commit keeps"
        local same = false
        if mine_moded ~= nil then
          local theirs = moded(host, repository, change)
          same = theirs == mine_moded
          if theirs ~= nil and not same then
            absent = "run " .. tostring(id) .. " tested another change than this run's: a mode differs"
          end
        end
        if same then
          -- A run whose ref holds a cache may have restored one that code
          -- which never merges wrote ([`QueueVerdicts.ref_caches`]).
          absent = "run " .. tostring(id) .. "'s ref holds a cache, or GitHub does not say"
          if caches_of(host, repository, tried.ref) == 0 then
            absent = "run " .. tostring(id) .. " did not refuse its ref's caches before and after its jobs"
            if refused_caches(host, repository, id) then
              held, absent = tried_artifact(host, repository, id, name)
              if held == nil and passed ~= "" then
                local missed = absent
                held, absent = tried_artifact(host, repository, id, passed)
                if held == nil then absent = missed .. "; " .. absent end
              end
            end
          end
        end
      end
    end
    if held ~= nil then
      host.output("run=" .. tostring(id))
      host.output("artifact=" .. tostring(held))
      host.print("merge-queue run " .. tostring(id) .. " of pull request " .. entry .. " failed; its artifact " ..
          tostring(held) .. " holds this job's verdicts")
      return 0
    end
    why = absent
  end
  Github.say(host, "no verdicts from an earlier try: " .. why .. "; the suites run what they would have answered")
  return 0
end

function QueueVerdicts.find_tried_command(_argv: {string}): integer
  local env = Env.all()
  return QueueVerdicts.find_tried(env, Github.live(env))
end

--- `name` quoted as an SQL identifier.
local function quoted(name: string): string
  return '"' .. name:gsub('"', '""') .. '"'
end

--- The texts of column 1 of `sql`'s rows on `db`, nil and why.
local function column(db: Sqlite.Handle, sql: string, values?: {Sqlite.Value}): {string}?, string
  local rows, trouble = db:rows(sql, values)
  if rows == nil then return nil, tostring(trouble) end
  local out: mut {string} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = row:as_text(1) or ""
  end
  return out, ""
end

--- Takes the rows of every table of the database `from` into the table of
--- the same name in `into`, in one transaction: a row whose primary key
--- `into` holds already is replaced, since a key names everything its
--- verdict was reached under. A table or index `into` lacks is made as
--- `from` made it; a column only one of them has is left out. The rows
--- taken, or nil and why.
local function merged(into: string, from: string): integer?, string
  local db, opened = Sqlite.open(into, { writable = true })
  if db == nil then return nil, tostring(opened) end
  local function steps(): integer?, string
    local attached, trouble = db:run("ATTACH DATABASE ?1 AS queue", { { text = from } })
    if not attached then return nil, tostring(trouble) end
    local begun, begin_trouble = db:exec("BEGIN IMMEDIATE")
    if not begun then return nil, tostring(begin_trouble) end
    local function within(): integer?, string
      local made, made_trouble = db:rows("SELECT name, sql FROM queue.sqlite_schema " ..
          "WHERE type IN ('table', 'index') AND sql IS NOT NULL AND name NOT LIKE 'sqlite_%' " ..
          "AND name NOT IN (SELECT name FROM main.sqlite_schema) ORDER BY type = 'index', name")
      if made == nil then return nil, tostring(made_trouble) end
      for _, row in ipairs(made) do
        -- One statement that makes a table or an index, as SQLite keeps
        -- it: a file whose schema holds more is no cache of ours.
        local sql = row:text(2)
        if sql:match("^CREATE TABLE ") == nil and sql:match("^CREATE INDEX ") == nil or sql:find(";", 1, true) ~= nil then
          return nil, row:text(1) .. " is made by no single CREATE TABLE or CREATE INDEX"
        end
        local ok, why = db:exec(sql)
        if not ok then return nil, "making " .. row:text(1) .. ": " .. tostring(why) end
      end
      local tables, tables_trouble = column(db, "SELECT name FROM queue.sqlite_schema " ..
          "WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
      if tables == nil then return nil, tables_trouble end
      local taken = 0
      for _, name in ipairs(tables) do
        local shared, shared_trouble = column(db, "SELECT q.name FROM pragma_table_info(?1, 'queue') AS q " ..
            "JOIN pragma_table_info(?1, 'main') AS m ON m.name = q.name ORDER BY q.cid", { { text = name } })
        if shared == nil then return nil, shared_trouble end
        if #shared > 0 then
          local names: mut {string} = {}
          for i, each in ipairs(shared) do
            names[i] = quoted(each)
          end
          local list = table.concat(names, ", ")
          local ok, why = db:run("INSERT OR REPLACE INTO main." .. quoted(name) .. " (" .. list ..
              ") SELECT " .. list .. " FROM queue." .. quoted(name))
          if not ok then return nil, "taking " .. name .. ": " .. tostring(why) end
          local counted, count_trouble = column(db, "SELECT changes()")
          if counted == nil then return nil, count_trouble end
          taken = taken + (math.tointeger(tonumber(counted[1])) or 0)
        end
      end
      return taken, ""
    end
    local taken, why = within()
    if taken == nil then
      local _, _ = db:exec("ROLLBACK")
      return nil, why
    end
    local committed, commit_trouble = db:exec("COMMIT")
    if not committed then return nil, tostring(commit_trouble) end
    return taken, ""
  end
  local taken, why = steps()
  local _, _ = db:close()
  if taken == nil then return nil, why end
  return taken, ""
end

--- Merges each `.db` file in `from` into the file of the same name in
--- `into` (`merged`), and puts a copy where `into` has none. A file that
--- cannot be merged is left as it was and said: the suites run what it
--- would have held verdicts for. 2 where a directory is not absolute,
--- else 0.
function QueueVerdicts.merge(from: string, into: string): QueueVerdicts.Said
  if from:sub(1, 1) ~= "/" or into:sub(1, 1) ~= "/" or from:find("\0", 1, true) ~= nil or
      into:find("\0", 1, true) ~= nil then
    return { code = 2, out = "", err = "verdicts-merge: FROM and the cache's directory must be absolute paths\n" }
  end
  local listed, _ = Fs.list(from)
  local names: mut {string} = {}
  for _, entry in ipairs(listed or {}) do
    if entry:sub(-3) == ".db" then names[#names + 1] = entry end
  end
  table.sort(names)
  if #names == 0 then
    return { code = 0, out = "verdicts-merge: no verdicts from the merge queue in " .. from .. "\n", err = "" }
  end
  local out: mut {string} = {}
  local err: mut {string} = {}
  local made, made_trouble = Fs.mkdirs(into)
  if not made then
    return { code = 0, out = "", err = "verdicts-merge: " .. tostring(made_trouble) .. "\n" }
  end
  for _, name in ipairs(names) do
    local source, target = from .. "/" .. name, into .. "/" .. name
    local present, _ = Fs.stat(target)
    if present == nil then
      local bytes, read_trouble = Fs.read(source)
      local ok, why = false, tostring(read_trouble)
      if bytes ~= nil then
        local wrote_ok, wrote_why = Fs.write(target, bytes)
        ok, why = wrote_ok == true, if wrote_ok then "" else tostring(wrote_why) end
      end
      if ok then
        out[#out + 1] = "verdicts-merge: " .. name .. ": the merge queue's, whole (none was restored)"
      else
        err[#err + 1] = "verdicts-merge: " .. name .. ": " .. why
      end
    else
      local taken, why = merged(target, source)
      if taken ~= nil then
        out[#out + 1] = "verdicts-merge: " .. name .. ": took " .. String.counted(taken, "row") .. " from the merge queue"
      else
        err[#err + 1] = "verdicts-merge: " .. name .. ": left as restored: " .. why
      end
    end
  end
  local function text(lines: {string}): string
    if #lines == 0 then return "" end
    return table.concat(lines, "\n") .. "\n"
  end
  return { code = 0, out = text(out), err = text(err) }
end

--- `driver.tl verdicts-merge FROM`, into the directory of the file
--- COSMIC_VERDICT_CACHE names.
function QueueVerdicts.merge_command(argv: {string}): integer
  local path = Env.get("COSMIC_VERDICT_CACHE") or ""
  local said: QueueVerdicts.Said
  if path:sub(1, 1) ~= "/" then
    said = { code = 0, out = "verdicts-merge: COSMIC_VERDICT_CACHE names no file; nothing to merge into\n", err = "" }
  else
    said = QueueVerdicts.merge(argv[1] or "", Fs.dirname(path))
  end
  if said.out ~= "" then local _, _ = Fs.put(Fs.stdout, said.out) end
  if said.err ~= "" then local _, _ = Fs.put(Fs.stderr, said.err) end
  return said.code
end

--- The file, beside the verdicts the queue uploads, that names the cache
--- they belong in: what the queue's `leg-host-id` named, its host's
--- kernel among it. The relay on main's push (relay.yml) runs on another
--- runner, whose kernel may be another, so it reads the name from here
--- rather than naming its own host.
local KEY_FILE <const> = "cache-key"

--- Whether `key` is the start of a verdict cache's name as `leg-host-id`
--- writes it (ci/host_id.tl): `verdicts-`, the leg and the host's
--- parts, ending in `-`; of the leg `leg` where one is named, whose name
--- is followed by the host's two digests alone (16 hex digits each), so
--- the cache of another job of that host (`linux-x86_64-checked-...`) is
--- none.
local function is_key(key: string, leg?: string): boolean
  if leg ~= nil then
    local start = "verdicts-" .. leg .. "-"
    if key:sub(1, #start) ~= start then return false end
    local rest = key:sub(#start + 1)
    if #rest ~= 34 or rest:match("^%x+%-%x+%-$") == nil or rest:sub(17, 17) ~= "-" then
      return false
    end
  end
  return #key <= 200 and key:match("^verdicts%-[%w_.%-]+%-$") ~= nil
end

--- Writes `key`, the cache the verdicts in `dir` belong in, to `dir`'s
--- KEY_FILE. 2 where `key` is no verdict cache's name, 1 where the file
--- cannot be written, else 0.
function QueueVerdicts.name(dir: string, key: string): QueueVerdicts.Said
  if not is_key(key) then
    return { code = 2, out = "", err = "verdicts-name: VERDICTS names no verdict cache: " .. key .. "\n" }
  end
  local wrote, why = Fs.write(dir .. "/" .. KEY_FILE, key .. "\n")
  if not wrote then
    return { code = 1, out = "", err = "verdicts-name: " .. tostring(why) .. "\n" }
  end
  return { code = 0, out = "verdicts-name: the verdicts in " .. dir .. " belong in " .. key .. "\n", err = "" }
end

--- `driver.tl verdicts-name DIR`, of the cache VERDICTS names.
function QueueVerdicts.name_command(argv: {string}): integer
  local said = QueueVerdicts.name(argv[1] or ".", Env.get("VERDICTS") or "")
  if said.out ~= "" then local _, _ = Fs.put(Fs.stdout, said.out) end
  if said.err ~= "" then local _, _ = Fs.put(Fs.stderr, said.err) end
  return said.code
end

--- `driver.tl verdicts-key DIR LEG`: writes `verdicts=<name>` to the
--- step's outputs, the cache of the leg `leg` the queue's verdicts in `dir`
--- belong in ([`QueueVerdicts.name`]). Where `dir` names none, or one that
--- is no verdict cache of that leg, it says so and writes nothing, and the
--- relay saves no verdicts. Always 0.
function QueueVerdicts.key(dir: string, leg: string, host: Github.Host): integer
  local text, _ = Fs.read(dir .. "/" .. KEY_FILE)
  local key = (text or ""):gsub("\n$", "")
  if not is_key(key, leg) then
    host.print("verdicts-key: " .. dir .. " names no verdict cache of " .. leg .. "; no verdicts are relayed")
    return 0
  end
  host.output("verdicts=" .. key)
  host.print("verdicts-key: the merge queue's verdicts belong in " .. key)
  return 0
end

--- `driver.tl verdicts-key DIR LEG`, on the live API's host.
function QueueVerdicts.key_command(argv: {string}): integer
  local env = Env.all()
  return QueueVerdicts.key(argv[1] or ".", argv[2] or "", Github.live(env))
end

--- `driver.tl queue-ref-caches`: fails a merge-queue run whose own ref,
--- GITHUB_REF in GITHUB_REPOSITORY, holds a cache. No queue run saves one
--- (only main's push and scheduled runs do), but a queue ref's name comes
--- again where the same pull request is queued again on the same commit
--- of main, and a run restores its own ref's caches before main's. So a
--- cache there was saved by code the queue ran, perhaps an earlier head
--- that never merged, which chose what its archive holds, and a restore
--- extracts that over the job's checkout. ci.yml's `queue-ref` job runs
--- this and restores nothing, and every job that restores a cache waits
--- on it, and the `ci` gate runs it again once every job has run. 1
--- where the ref holds one or GitHub does not say, 2 where the step names
--- no queue ref or repository, else 0.
function QueueVerdicts.ref_caches(env: {string:string}, host: Github.Host): integer
  local ref, repository = env["GITHUB_REF"] or "", env["GITHUB_REPOSITORY"] or ""
  if QueueVerdicts.entry_of(ref) == nil or not ref:match("^refs/heads/") or
      not repository:match("^[%w._-]+/[%w._-]+$") then
    local _, _ = Fs.put(Fs.stderr, "queue-ref-caches: GITHUB_REF and GITHUB_REPOSITORY must name a merge-queue ref " ..
        "and a repository\n")
    return 2
  end
  local count = caches_of(host, repository, ref)
  if count == nil then
    local _, _ = Fs.put(Fs.stderr, "queue-ref-caches: GitHub did not say which caches " .. ref ..
        " holds; this run stands on none it cannot vouch for\n")
    return 1
  end
  if count > 0 then
    local _, _ = Fs.put(Fs.stderr, "queue-ref-caches: " .. ref .. " holds " .. String.counted(count, "cache") ..
        ", which no merge-queue run saves: a run of this ref saved it, so this run takes none of its caches; " ..
        "delete them (gh cache delete --ref " .. ref .. " --all) and queue the pull request again\n")
    return 1
  end
  host.print("queue-ref-caches: " .. ref .. " holds no cache of its own")
  return 0
end

function QueueVerdicts.ref_caches_command(_argv: {string}): integer
  local env = Env.all()
  return QueueVerdicts.ref_caches(env, Github.live(env))
end

--- What a lookup of a pull request is read for: the commit its branch is at.
local record PullHead
  sha: string
end
local record PullRow
  head: PullHead
end
local PULL_ROW <const> = Shape.record_of("PullRow")

--- What a comparison's commits are read for.
local record TriedMessage
  message: string
end
local record TriedCommit
  sha: string
  commit: TriedMessage
end
local record TriedRow
  commits: {TriedCommit}
end
local TRIED_ROW <const> = Shape.record_of("TriedRow")

--- `driver.tl queue-head`: says on the run's summary page which commits a
--- merge-queue run tests: the pull request the entry is of, the commit it was put on
--- (BASE_SHA, the entry ahead or main), the entry's commit (SHA) and the
--- commits between them, and the commit the pull request's branch is at now. A
--- run that tested an old copy of a branch (queue run 45399886139 held a
--- test two pushes old) then shows it at once: the commits it names are not
--- the branch's. A lookup that fails is said and does not fail the step: this
--- only reports. 2 where the step names no queue ref, repository or commits, else 0.
function QueueVerdicts.head(env: {string:string}, host: Github.Host): integer
  local ref, repository = env["GITHUB_REF"] or "", env["GITHUB_REPOSITORY"] or ""
  local sha, base = env["SHA"] or "", env["BASE_SHA"] or ""
  local entry = QueueVerdicts.entry_of(ref)
  if entry == nil or not repository:match("^[%w._-]+/[%w._-]+$") or not Github.is_commit(sha) or
      not Github.is_commit(base) then
    local _, _ = Fs.put(Fs.stderr, "queue-head: GITHUB_REF, GITHUB_REPOSITORY, SHA and BASE_SHA must name a merge-queue " ..
        "ref, a repository and two commits\n")
    return 2
  end
  local lines: mut {string} = { "merge-queue entry of pull request #" .. entry.pr .. ": commit " .. sha ..
      " on " .. base }
  local tried = Github.ask(host, "repos/" .. repository .. "/compare/" .. base .. "..." .. sha, false, LOOKUP_SECONDS)
  local compared, _ = TRIED_ROW:decode_into((tried or {})[1] or "")
  if compared == nil then
    lines[#lines + 1] = "the commits it tests: GitHub did not say"
  else
    for _, each in ipairs(compared.commits) do
      lines[#lines + 1] = "  tests " .. each.sha:sub(1, 12) .. " " .. (each.commit.message:match("^[^\n]*") or "")
    end
  end
  local pulls = Github.ask(host, "repos/" .. repository .. "/pulls/" .. entry.pr, false, LOOKUP_SECONDS)
  local pull, _ = PULL_ROW:decode_into((pulls or {})[1] or "")
  if pull == nil then
    lines[#lines + 1] = "the pull request's branch: GitHub did not say"
  else
    lines[#lines + 1] = "the pull request's branch is at " .. pull.head.sha
  end
  for _, line in ipairs(lines) do
    Github.say(host, line)
  end
  return 0
end

function QueueVerdicts.head_command(_argv: {string}): integer
  local env = Env.all()
  return QueueVerdicts.head(env, Github.live(env))
end

--- What main's branch is read for.
local record RefRow
  object?: any
end
local REF_ROW <const> = Shape.record_of("RefRow")
local record ObjectRow
  sha?: any
end
local OBJECT_ROW <const> = Shape.record_of("ObjectRow")

--- `driver.tl main-newest`: writes `newest=false` to the step's outputs
--- where main in GITHUB_REPOSITORY has moved past SHA, so main's push of
--- SHA leaves the save of a cache the relay keeps (relay.yml) to the push
--- of the newer commit: its own, saved later, would be the newest and
--- lack what the newer commit's relay saved. `newest=true` where main is
--- SHA; nothing where GitHub does not say, and the push saves as before.
--- 2 where the step names no commit or repository, else 0.
function QueueVerdicts.newest(env: {string:string}, host: Github.Host): integer
  local sha, repository = env["SHA"] or "", env["GITHUB_REPOSITORY"] or ""
  if not Github.is_commit(sha) or not repository:match("^[%w._-]+/[%w._-]+$") then
    local _, _ = Fs.put(Fs.stderr, "main-newest: SHA and GITHUB_REPOSITORY must name a commit and a repository\n")
    return 2
  end
  local pages = Github.ask(host, "repos/" .. repository .. "/git/ref/heads/main", false, LOOKUP_SECONDS)
  local head = ""
  local ref, _ = REF_ROW:decode_into((pages or {})[1] or "")
  if ref ~= nil then
    local object, _ = OBJECT_ROW:into(ref.object)
    if object ~= nil then
      local named = object.sha
      if named is string then head = named end
    end
  end
  if not Github.is_commit(head) then
    host.print("main-newest: GitHub did not say where main is; this run saves its caches")
    return 0
  end
  host.output("newest=" .. tostring(head == sha))
  if head ~= sha then
    host.print("main-newest: main has moved to " .. head .. "; its relay saves the caches")
  end
  return 0
end

function QueueVerdicts.newest_command(_argv: {string}): integer
  local env = Env.all()
  return QueueVerdicts.newest(env, Github.live(env))
end

return QueueVerdicts
