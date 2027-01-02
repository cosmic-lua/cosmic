--- The workers of a test run: starts them, feeds each its tests, follows what they report, and ends those past their
--- deadline ([`TestPool.run_jobs`]).

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Failure = require("cosmic.failure")
local Signal = require("cosmic.signal")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local progress = require("internal.build.progress")
local plural = require("lang.plural")
local test_report = require("internal.build.test_report")
local worker = require("internal.build.test_worker")
local test_key = require("internal.build.test_key")
local type State = require("internal.build.test_state")
local logger = require("internal.build.logger")
local type Recording = State.Recording
local type Job = State.Job
local TestFinish = require("internal.build.test_finish")

--- Tests from one module to start together. When `fork` is true, one worker runs each test in a copy of itself if it
--- can ([`test_key.prepare`]); otherwise, a single test runs in its own worker.
local record Unit
  jobs: {Job}
  fork: boolean
end

--- Runner state for a worker that runs its module's tests in copies of itself ([`worker.run`]'s `--fork`).
local record Batch
  --- The job the worker was prepared for (holding its handle), and its tests in the order the worker runs them.
  lead: Job
  jobs: {Job}
  --- How many of `jobs` have their result.
  mut settled: integer
  --- The test whose copy is currently running, or nil between tests.
  mut flying?: Job
  --- The reader for incoming records ([`worker.Relay`]), and the partial data of a record not yet complete.
  reader: integer
  mut buffer: string
  --- What the test whose copy is running has printed so far, and how many bytes that is.
  mut printed: mut {string}
  mut printed_size: integer
  --- The host scratch directory shared by the worker's tests in turn, or nil if the worker uses its sandbox's own
  --- scratch directory. It is removed with the worker unless the last test failed, in which case it is kept to
  --- inspect just as a dedicated worker would leave it.
  scratch?: string
  mut keep_scratch: boolean
  --- Whether the worker reported that it forks, whether it reported that it will run no more tests, and whether it
  --- stopped because no worker can fork for this module (in which case the remaining tests each get their own
  --- worker).
  mut forked: boolean
  mut retired: boolean
  mut unforkable: boolean
  --- The module's timeout, and when the worker itself is overdue: while it loads, and between two tests.
  timeout_ns: integer
  mut idle_deadline_ns: integer
end

--- State for one run of [`run_jobs`]: units waiting to start, running workers, and what the run records about its
--- forking workers.
local record JobRun
  rec: Recording
  guard?: Signal.Guard
  bail: boolean
  --- Time when the run stops starting jobs (`limits.deadline_ns`), or nil if there is no deadline.
  stop_at?: integer
  --- The maximum number of workers that run at once (`limits.jobs`, until a start is refused for memory in
  --- [`put_back`]), and how many starts were refused.
  mut most: integer
  mut starved: integer
  --- How many starts of a worker were tried.
  mut starts: integer
  --- What this process spends on each worker between the tests: no other worker starts or is collected meanwhile.
  own: test_report.Spent
  --- When [`serve`]'s last wait ended: the time a worker's deadline is judged at.
  mut served_ns: integer
  --- How long the runner was away between the end of the previous wait and the last wait ([`missed_ns`]).
  mut away_ns: integer
  --- How much of the time since the last wait was spent reading from forking workers (not counted as time away).
  mut reading_ns: integer
  --- The units still to start, in order, starting at `next_unit`, grouping a module's tests together when there are
  --- several.
  pending: mut {Unit}
  mut next_unit: integer
  --- Single-test workers and forking workers ([`Batch`]).
  mut running: mut {Job}
  mut batches: mut {Batch}
  --- The modules a worker said it cannot fork for, whose tests each get a worker for the rest of the run.
  unforkable_modules: mut {string:boolean}
  --- Summary of forking workers: how many tests ran in copies, how many workers ran them, how many retired, and why
  --- the first unforkable module could not be forked.
  mut copies: integer
  mut workers: integer
  mut retirements: integer
  mut refusals: integer
  mut first_refusal: string
  mut first_retirement: string
end

local record TestPool
end

--- Returns the message of a failure returned by a child's handle, or "" if `why` is nil.
local function words(why: Failure?): string
  if why == nil then return "" end
  return why.message
end

--- Removes the scratch directory of each job in `jobs` whose test finished and passed. A failing test's directory is
--- left to inspect, and a running test is not finished. If `ended` is true, removes every job's directory: each is a
--- worker that a cancelled run ended before collecting its result, so nothing reports pass or fail. A directory that
--- cannot be removed (for example, if a test left an entry that cannot be deleted) adds a run error naming the
--- directory. [`Fs.remove_tree`] stops at the first entry it cannot remove, so the rest of that directory stays too.
local function sweep(rec: Recording, jobs: {Job}, ended?: boolean)
  for _, job in ipairs(jobs) do
    local scratch = job.scratch
    if (ended == true or job.passed == true) and scratch ~= nil then
      local gone, trouble = Fs.remove_tree(scratch)
      if not gone then
        local said = tostring(trouble)
        rec.errors[#rec.errors + 1] = job.id .. ": could not remove its directory: " .. said
      end
      job.scratch = nil
    end
  end
end

--- The maximum number of bytes kept from one test's output (the newest bytes), matching what [`cosmic.child`] keeps
--- of a captured stream.
local output_limit <const> = 16 * 1024 * 1024

--- Returns the units `jobs` start as, in order. A module's tests are split across as many workers as can run at once,
--- so they run beside each other as they would with one worker per test. A module with no more tests than that gets
--- one worker per test. In a run with more modules than that, other modules' tests run beside them, so a worker is
--- given `shared_least` tests if its module has that many, because starting a worker costs the runner more than
--- running its tests.
local function units_of(jobs: {Job}, limits: State.Limits): mut {Unit}
  local pending: mut {Unit} = {}
  local together: mut {Job} = {}
  local shared_least <const> = 8
  local modules = 0
  for at, job in ipairs(jobs) do
    local following = jobs[at + 1]
    if following == nil or following.m.path ~= job.m.path then modules = modules + 1 end
  end
  local crowded = modules > limits.jobs
  for at, job in ipairs(jobs) do
    together[#together + 1] = job
    local following = jobs[at + 1]
    if following == nil or following.m.path ~= job.m.path then
      local each = (#together + limits.jobs - 1) // limits.jobs
      if crowded then each = math.max(each, math.min(#together, shared_least)) end
      local hand: mut {Job} = {}
      for _, dealt in ipairs(together) do
        hand[#hand + 1] = dealt
        if #hand == each then
          table.insert(pending, { jobs = hand, fork = #hand > 1 })
          hand = {}
        end
      end
      if #hand > 0 then table.insert(pending, { jobs = hand, fork = #hand > 1 }) end
      together = {}
    end
  end
  return pending
end

--- Keeps the profiles relayed by `job`'s worker in the run's profile directory ([`worker.keep_relayed`]) now that it
--- has ended with `result`. Records a run error saying what was lost if saving fails. Keeps none for a worker that
--- ended unwaited, with no result.
local function keep_profiles(run: JobRun, job: Job, result: Child.Result?)
  local fd, dir = job.profile_fd, run.rec.profile
  if fd == nil or dir == nil or result == nil then return end
  local relayed = result.captured[fd]
  if relayed == nil or relayed == "" then return end
  local trouble = worker.keep_relayed(relayed, dir)
  if trouble ~= "" then
    run.rec.errors[#run.rec.errors + 1] = job.m.path .. ": could not keep all worker profiles: " .. trouble
  end
end

--- Records `job`'s verdict and adds the time that recording took to the run's.
local function collect(run: JobRun, job: Job, result: Child.Result?, trouble: string)
  keep_profiles(run, job, result)
  local own = run.own
  local recording = Clock.monotonic_ns()
  own.tests_ns = own.tests_ns + TestFinish.finish(run.rec, job, result, trouble)
  own.ran = own.ran + 1
  own.recording_ns = own.recording_ns + (Clock.monotonic_ns() - recording)
end

--- Drops `job.handle` and `job.plan` once `job`'s worker is over, to free their memory: the job stays until the run
--- ends, and the handle holds all output the worker wrote, including the profile of every test in a forking worker.
--- A job that starts again is planned again.
local function let_go(job: Job)
  job.handle, job.plan = nil, nil
end

--- Puts `left` back at the head of the pending units: together again if `fork` is true, or one worker per job
--- otherwise.
local function requeue(run: JobRun, left: {Job}, fork: boolean)
  if #left == 0 then return end
  if fork and #left > 1 then
    table.insert(run.pending, run.next_unit, { jobs = left, fork = true })
    return
  end
  for at = #left, 1, -1 do
    table.insert(run.pending, run.next_unit, { jobs = { assert(left[at]) }, fork = false })
  end
end

--- Returns the tests of `batch` that have no result yet.
local function unfinished(batch: Batch): {Job}
  local left: mut {Job} = {}
  for at = batch.settled + 1, #batch.jobs do
    left[#left + 1] = assert(batch.jobs[at])
  end
  return left
end

--- Returns true if the run stops starting jobs, either because a bailing run has seen a failure or because the clock
--- passed the run's deadline. Records what stopped it first in `rec.stopped_by`.
local function bailing(run: JobRun): boolean
  local rec = run.rec
  -- Once stopped, the run stays stopped for what stopped it first.
  if rec.stopped_by ~= nil then return true end
  -- A failure recorded before any job starts (such as an unmet requirement) stops a bailing run, just as a job
  -- failure does.
  if run.bail and #rec.failures > 0 then
    rec.stopped_by = "the first failure"
    return true
  end
  local stop_at = run.stop_at
  if stop_at ~= nil and Clock.monotonic_ns() >= stop_at then
    rec.stopped_by = "the deadline"
    return true
  end
  return false
end

--- Returns an error message explaining that `id`'s worker could not start (`why`) even with no other worker running.
--- A process that holds as many mappings as Linux allows is refused another regardless of free memory, so the message
--- includes how many mappings the runner holds.
local function starved_alone(id: string, why: string): string
  local said = id .. ": its worker could not start, with no other running: " .. why
  local maps, most = Fs.read("/proc/self/maps"), Fs.read("/proc/sys/vm/max_map_count")
  if maps == nil or most == nil then return said end
  local _, held = maps:gsub("\n", "")
  return said .. " (the runner holds " .. plural.count(held, "mapping") .. " of the " .. most:gsub("%s+$", "") ..
    " that vm.max_map_count allows)"
end

--- Returns true if `refused` is an ENOMEM failure (a worker start refused for memory, which says nothing about
--- `job`'s test). When true, puts `unit` back to start next and caps the worker count at the number currently
--- running, because those workers free memory when they end. If no worker is running, nothing will free memory, so
--- the run records an error and stops.
local function put_back(run: JobRun, unit: Unit, job: Job, refused: Failure): boolean
  if refused.errno ~= sys.ENOMEM then return false end
  local rec, most = run.rec, #run.running + #run.batches
  sweep(rec, { job }, true)
  table.insert(run.pending, run.next_unit, unit)
  run.starved = run.starved + 1
  run.most = most
  if most == 0 then
    local said = starved_alone(job.id, refused.message)
    rec.errors[#rec.errors + 1] = said
    rec.stopped_by = "a worker's start was refused for memory"
  end
  return true
end

--- Starts the worker `command` names. COSMIC_TEST_REFUSED_STARTS ("2-3") has the run's second and third starts
--- refused for memory instead, for the runner's own tests.
local function start_worker(run: JobRun, command: worker.Command): (Child.Handle) | (nil, Failure)
  run.starts = run.starts + 1
  local first, last = (Env.read("COSMIC_TEST_REFUSED_STARTS") or ""):match("^(%d+)%-(%d+)$")
  if first ~= nil and last ~= nil and run.starts >= assert(math.tointeger(tonumber(first))) and
      run.starts <= assert(math.tointeger(tonumber(last))) then
    return nil, Failure.of_errno(sys.ENOMEM, "Out of memory")
  end
  return Child.start(command.argv, command.options)
end

--- Starts the worker for `job` with what [`test_key.prepare`] builds. Returns false if the worker could not start;
--- that failure is recorded for the test unless [`put_back`] puts `unit` back in the queue.
local function launch(run: JobRun, unit: Unit, job: Job): boolean
  local rec = run.rec
  -- Set before anything can fail, because `finish` measures elapsed time from it.
  job.started_ns = Clock.monotonic_ns()
  local prepared = test_key.prepare(rec, job)
  local command = prepared.command
  if command == nil then
    local _ = TestFinish.finish(rec, job, nil, prepared.trouble, prepared.refused, prepared.unavailable)
    return false
  end
  local handle, start_trouble = start_worker(run, command)
  if handle == nil then
    if not put_back(run, unit, job, start_trouble) then
      local _ = TestFinish.finish(rec, job, nil, tostring(start_trouble))
    end
    return false
  end
  job.handle = handle
  job.profile_fd = command.profile_fd
  return true
end

--- Starts `unit`: its worker joins `running` or `batches`, or its failure to start is recorded.
local function start_unit(run: JobRun, unit: Unit)
  local rec = run.rec
  local lead = assert(unit.jobs[1], "a unit holds a job")
  if not unit.fork or #unit.jobs < 2 or run.unforkable_modules[lead.m.path] == true then
    requeue(run, unit.jobs, false)
    local alone = assert(run.pending[run.next_unit])
    local job = assert(alone.jobs[1], "a unit holds a job")
    run.next_unit = run.next_unit + 1
    if launch(run, alone, job) then run.running[#run.running + 1] = job end
    return
  end
  local names: mut {string} = {}
  for _, job in ipairs(unit.jobs) do
    names[#names + 1] = job.name
  end
  lead.started_ns = Clock.monotonic_ns()
  local prepared = test_key.prepare(rec, lead, names)
  local command, relay = prepared.command, prepared.relay
  local others: mut {Job} = {}
  for at = 2, #unit.jobs do
    others[#others + 1] = assert(unit.jobs[at])
  end
  if command == nil then
    local _ = TestFinish.finish(rec, lead, nil, prepared.trouble, prepared.refused, prepared.unavailable)
    requeue(run, others, false)
    return
  end
  local handle, start_trouble = start_worker(run, command)
  if relay ~= nil then local _, _ = sys.close(relay.writer) end
  if handle == nil then
    if relay ~= nil then local _, _ = sys.close(relay.reader) end
    if put_back(run, unit, lead, start_trouble) then return end
    local _ = TestFinish.finish(rec, lead, nil, tostring(start_trouble))
    requeue(run, others, false)
    return
  end
  lead.handle = handle
  lead.profile_fd = command.profile_fd
  if relay == nil then
    -- This module's tests cannot share a worker: this worker runs only `lead`.
    run.running[#run.running + 1] = lead
    requeue(run, others, false)
    return
  end
  local started, deadline = assert(lead.started_ns), assert(lead.deadline_ns)
  for _, job in ipairs(others) do
    job.own_scratch, job.plan = lead.own_scratch, lead.plan
  end
  -- The batch's scratch directory belongs to each test in turn, not to `lead`.
  local scratch = lead.scratch
  lead.scratch = nil
  run.workers = run.workers + 1
  run.batches[#run.batches + 1] = { lead = lead, jobs = unit.jobs, settled = 0, reader = relay.reader, buffer = "",
    printed = {}, printed_size = 0, scratch = scratch, keep_scratch = false,
    forked = false, retired = false, unforkable = false, timeout_ns = deadline - started,
    idle_deadline_ns = deadline }
end

--- Returns everything printed by the running test copy and clears the buffer for the next test. If the output exceeds
--- `output_limit`, returns only the newest `output_limit` bytes.
local function printed_by(batch: Batch): string
  local whole = table.concat(batch.printed)
  batch.printed, batch.printed_size = {}, 0
  if #whole > output_limit then return whole:sub(-output_limit) end
  return whole
end

--- Ends `batch` after its worker has exited or been stopped. Any running test copy fails with `ended` and `trouble`,
--- and the remaining tests are requeued with `fork`.
local function over(run: JobRun, batch: Batch, ended: Child.Result?, trouble: string, fork: boolean)
  keep_profiles(run, batch.lead, ended)
  local _, _ = sys.close(batch.reader)
  local flying = batch.flying
  if flying ~= nil then
    batch.flying = nil
    batch.settled = batch.settled + 1
    collect(run, flying, worker.unreported_result(ended, printed_by(batch)), trouble)
    batch.keep_scratch = flying.passed ~= true
  end
  for _, job in ipairs(batch.jobs) do
    let_go(job)
  end
  local scratch = batch.scratch
  if scratch ~= nil and not batch.keep_scratch then
    local gone, gone_trouble = Fs.remove_tree(scratch)
    if not gone then
      local said = tostring(gone_trouble)
      run.rec.errors[#run.rec.errors + 1] = batch.lead.id .. ": could not remove its worker's directory: " .. said
    end
  end
  if bailing(run) then return end
  -- If a worker exited without settling any test, run each remaining test in its own worker instead of starting
  -- another forking worker that could fail the same way forever.
  requeue(run, unfinished(batch), fork and batch.settled > 0)
end

--- Returns how much extra time to give a test or worker started at `started_ns` when the runner was away for
--- `away_ns` up to `now` (starting, keying, recording, ending workers, or not scheduled). While the runner is away,
--- nothing reads from the worker, so a worker writing a report or test output blocks once its pipe or socket fills. A
--- hung test gets this extension too, because the runner cannot tell it apart; it times out that much later. Time
--- spent reading from forking workers does not count as away time, or tests that print continuously would delay each
--- other's timeouts.
local function missed_ns(away_ns: integer, started_ns: integer, now: integer): integer
  return math.max(0, math.min(away_ns, now - started_ns))
end

--- Moves the deadline of each worker of `run` by what [`missed_ns`] gives it.
local function spare(run: JobRun, away_ns: integer, now: integer)
  for _, job in ipairs(run.running) do
    job.deadline_ns = assert(job.deadline_ns) + missed_ns(away_ns, assert(job.started_ns), now)
  end
  for _, batch in ipairs(run.batches) do
    local flying = batch.flying
    if flying ~= nil then
      flying.deadline_ns = assert(flying.deadline_ns) + missed_ns(away_ns, assert(flying.started_ns), now)
    else
      batch.idle_deadline_ns = batch.idle_deadline_ns +
        missed_ns(away_ns, batch.idle_deadline_ns - batch.timeout_ns, now)
    end
  end
end

--- Returns the deadline for `batch`: the running test's deadline, or the batch's idle deadline if no test is running.
local function deadline_of(batch: Batch): integer
  local flying = batch.flying
  return if flying ~= nil then assert(flying.deadline_ns) else batch.idle_deadline_ns end
end

--- Reads what `batch`'s worker has written if `ready` is true (its reader polled readable, hung up, or failed) and
--- acts on each complete record. Returns false once the batch is over.
local function follow(run: JobRun, batch: Batch, ready: boolean): boolean
  local handle = assert(batch.lead.handle)
  local reading, read_cpu_ns, recorded_ns = Clock.monotonic_ns(), Clock.cpu_ns(), run.own.recording_ns
  -- A worker that relays profiles writes them to a stream captured by its handle, and nothing else reads that stream
  -- while the worker runs. Drain it now, or a worker that fills the pipe blocks ([`worker.keep_relayed`]).
  if batch.lead.profile_fd ~= nil then local _, _ = handle:try_wait() end
  local chunks: mut {string} = { batch.buffer }
  local ended = false
  -- Skip reading a worker that wrote nothing: a 1 MiB read calls fstat to size its buffer on every tick for every
  -- batch, which otherwise takes most of the time spent following them. A batch at its deadline is still read so a
  -- record written after the poll is not lost to the timeout.
  if not ready and run.served_ns >= deadline_of(batch) then ready = true end
  while ready do
    local data, _ = sys.read(batch.reader, 1 << 20)
    if data == nil then break end
    if data == "" then
      ended = true
      break
    end
    chunks[#chunks + 1] = data
  end
  local buffer = table.concat(chunks)
  local at = 1
  local broken = ""
  while broken == "" do
    local found = worker.record_at(buffer, at)
    if found == nil then break end
    at = found.after
    local flying = batch.flying
    if found.kind == "forks" then
      batch.forked = true
    elseif found.kind == "unforkable" then
      batch.retired, batch.unforkable = true, true
      run.unforkable_modules[batch.lead.m.path] = true
      run.workers, run.refusals = run.workers - 1, run.refusals + 1
      if run.first_refusal == "" then
        run.first_refusal = batch.lead.m.path .. ": " .. (found.why or "")
      end
    elseif found.kind == "retire" then
      batch.retired = true
      run.retirements = run.retirements + 1
      if run.first_retirement == "" then
        run.first_retirement = batch.lead.m.path .. ": " .. (found.why or "")
      end
    elseif found.kind == "test" and flying == nil then
      local job = batch.jobs[batch.settled + 1]
      local started = found.started_ns
      if job == nil or job.name ~= found.name or started == nil then
        broken = "its worker started a test out of turn"
      else
        job.started_ns, job.deadline_ns = started, started + batch.timeout_ns + missed_ns(run.away_ns, started, run.served_ns)
        job.scratch = batch.scratch
        batch.flying = job
      end
    elseif found.kind == "output" and flying ~= nil then
      local data = found.output or ""
      batch.printed[#batch.printed + 1] = data
      batch.printed_size = batch.printed_size + #data
      if batch.printed_size > 2 * output_limit then
        local newest = table.concat(batch.printed):sub(-output_limit)
        batch.printed, batch.printed_size = { newest }, #newest
      end
    elseif found.kind == "result" and flying ~= nil then
      batch.flying = nil
      batch.settled = batch.settled + 1
      batch.idle_deadline_ns = Clock.monotonic_ns() + batch.timeout_ns
      run.copies = run.copies + 1
      collect(run, flying, worker.forked_result(found, printed_by(batch)), "")
      -- A failing test is the last its worker runs, and its scratch directory is kept; a passing test leaves the
      -- directory for the next test. A worker using a host scratch directory waits for this signal before emptying
      -- the directory, because a test that passed in the worker can still fail here (such as one that made no call to
      -- `assert` in a held run).
      batch.keep_scratch = flying.passed ~= true
      if flying.passed == true then flying.scratch = nil end
      if batch.scratch ~= nil then
        local _, _ = sys.write(batch.reader, if flying.passed == true then worker.go_on else worker.stop end)
      end
      if bailing(run) then
        local _, _ = handle:close()
        over(run, batch, nil, "", false)
        return false
      end
    else
      broken = "its worker wrote an unexpected message: " .. (found.why or found.kind)
    end
  end
  batch.buffer = buffer:sub(at)
  -- Cap `reading_ns` at the CPU time spent since this read began: a runner stopped or not scheduled while reading
  -- counts as away.
  run.reading_ns = run.reading_ns + math.min(Clock.cpu_ns() - read_cpu_ns,
    Clock.monotonic_ns() - reading - (run.own.recording_ns - recorded_ns))
  if broken ~= "" then
    local _, _ = handle:close()
    over(run, batch, nil, broken, false)
    return false
  end
  if ended then
    local result, trouble = handle:wait()
    -- A worker that reported retiring is followed by another forking worker; one that exited without saying so is
    -- followed by a separate worker for each remaining test.
    over(run, batch, result, words(trouble), batch.retired and not batch.unforkable)
    return false
  end
  local flying = batch.flying
  if run.served_ns >= deadline_of(batch) then
    -- Past its deadline: read what the worker is waiting on first, then `wait(0)` ends the worker and its namespace.
    if flying ~= nil then flying.waited = worker.waited(handle.pid) end
    local result, stop_trouble = handle:wait(0)
    if result == nil then local _, _ = handle:close() end
    local guard = run.guard
    if result == nil and guard ~= nil and guard:cancelled() ~= 0 then
      -- The signal ended the worker first: it belongs to the cancelled run, so leave it unreported.
      return true
    end
    -- If the worker hung with no test copy running, record a run error and run each remaining test in its own worker.
    if flying == nil then
      run.rec.errors[#run.rec.errors + 1] = batch.lead.m.path .. ": its worker exceeded the module timeout with no " ..
        "test running, " .. (if batch.forked then "between two tests" else "loading the module" end) ..
        ", and was stopped; each remaining test runs in its own worker"
    end
    over(run, batch, result, words(stop_trouble), flying ~= nil and batch.forked)
    return false
  end
  return true
end

--- Waits for a running worker to exit, a forking worker to write, or the earliest deadline to arrive. The wait is at
--- most 100 ms, or 1 ms while a single-test worker is also running (because a forking worker's write does not wake
--- that wait). Then collects each worker that exited or passed its deadline, and follows each forking worker. Shifts
--- all deadlines by the time the runner was away ([`spare`]).
local function serve(run: JobRun)
  local rec, guard = run.rec, run.guard
  local waiting = Clock.monotonic_ns()
  local away_ns = math.max(0, waiting - run.served_ns - run.reading_ns)
  run.reading_ns = 0
  spare(run, away_ns, waiting)
  local earliest = math.maxinteger
  local handles: mut {Child.Handle} = {}
  for i, job in ipairs(run.running) do
    handles[i] = assert(job.handle)
    local deadline = assert(job.deadline_ns)
    if deadline < earliest then earliest = deadline end
  end
  local readers: mut {integer} = {}
  local wanted: mut {integer} = {}
  -- A forking worker's profile relay is drained only inside `follow`, and writes to that relay do not wake the wait.
  -- Cap the wait at 5 ms so test copies do not block on a full pipe.
  local most_ns = Clock.ms(100)
  for i, batch in ipairs(run.batches) do
    readers[i], wanted[i] = batch.reader, sys.POLLIN
    local deadline = deadline_of(batch)
    if deadline < earliest then earliest = deadline end
    if batch.lead.profile_fd ~= nil then most_ns = Clock.ms(5) end
  end
  -- `wait_any` alone serves a single-test worker's exit and captured streams, and a zero-length wait does not serve
  -- them. Because records from forking workers do not wake `wait_any`, it waits at most a millisecond when both run,
  -- and their records are read after each wait.
  if #handles > 0 and #readers > 0 then most_ns = Clock.ms(1) end
  local left_ns = math.max(0, math.min(most_ns, earliest - waiting))
  local done: Child.Handle? = nil
  -- Wait error message (excluding timeouts), or "" if the wait succeeded or timed out.
  local trouble = ""
  -- Poll events for each reader in `run.batches` order, or nil if no readers were polled.
  local polled: {integer}? = nil
  if #handles > 0 then
    local first, why = Child.wait_any(handles, left_ns)
    done = first
    if why ~= nil and why.kind ~= "timeout" then trouble = why.message end
  else
    -- A forking worker's record wakes the wait.
    local revents, _ = sys.poll(readers, wanted, (left_ns + 999999) // 1000000)
    polled = revents
  end
  local served = Clock.monotonic_ns()
  -- If the wait took much longer than requested, the runner was not scheduled. Ignore small overruns: every wait has
  -- them, and shifting deadlines for them would keep pushing the earliest deadline out of reach.
  local late_ns = served - waiting - left_ns
  if late_ns > Clock.ms(100) then
    spare(run, late_ns, served)
    away_ns = away_ns + late_ns
  end
  run.away_ns, run.served_ns = away_ns, served
  if #readers > 0 and polled == nil then
    -- Check which readers are ready after the wait; if the poll fails, read all of them.
    local revents, _ = sys.poll(readers, wanted, 0)
    polled = revents
  end
  local still: mut {Job} = {}
  for _, job in ipairs(run.running) do
    local job_handle = job.handle
    local handle = assert(job_handle)
    if job_handle == done then
      -- Already settled, so this returns at once with the Result or the settle error.
      -- What the settle left is in the Result's `remains`.
      local result, why = handle:wait()
      collect(run, job, result, words(why))
      let_go(job)
    elseif trouble ~= "" then
      -- Supervision itself failed; end this worker and say why.
      local _, _ = handle:close()
      collect(run, job, nil, trouble)
      let_go(job)
    elseif run.served_ns >= assert(job.deadline_ns) then
      -- Past its deadline: read what the worker is waiting on first, then `wait(0)` ends it (or reports if the
      -- guard's signal arrived first). `close` ensures it is gone.
      job.waited = worker.waited(handle.pid)
      local result, stop_trouble = handle:wait(0)
      if result == nil then local _, _ = handle:close() end
      if result == nil and guard ~= nil and guard:cancelled() ~= 0 then
        -- The signal ended the worker before its timeout could: it belongs to the cancelled run, so leave it
        -- unreported.
        still[#still + 1] = job
      else
        collect(run, job, result, words(stop_trouble))
        let_go(job)
      end
    else
      still[#still + 1] = job
    end
  end
  if #still < #run.running then
    -- An unsandboxed worker that has exited may leave processes outside the process group ended with it. This runner
    -- adopts those processes and ends them before the next test starts and, on Linux, before removing directories
    -- they could still write into. A worker still running may also have orphans adopted by this runner when their
    -- parent exited, and its test may still be waiting on them. Orphans in the worker's own process group are spared
    -- until the worker exits and ends that group. An orphan in a group the worker itself started is adopted by the
    -- worker, because starting a group made the worker a subreaper ([`Child.start`]). A sandboxed worker leaves no
    -- strays: it runs as pid 2 in its own pid namespace, whose init exits with it and ends everything in the
    -- namespace before `wait` returns. In a sandboxed run this runner adopts nothing, because it starts no sandboxed
    -- worker with a process group.
    --
    -- Two limits remain. First, a stray this runner cannot end (any stray on macOS, where none is adopted, or a Linux
    -- process that outlives SIGKILL by a second) can write into a directory while it is being removed; a failed
    -- removal is recorded as a run error naming the directory (`sweep`). Second, an orphan of a running worker that
    -- this runner adopted in a group or session started by a descendant of the worker is ended with the strays.
    if not rec.sandbox then
      local groups: mut {integer} = {}
      for _, job in ipairs(still) do
        groups[#groups + 1] = assert(job.handle).pid
      end
      Child.end_strays(groups)
    end
    sweep(rec, run.running)
  end
  run.running = still
  local following: mut {Batch} = {}
  for i, batch in ipairs(run.batches) do
    if follow(run, batch, polled == nil or polled[i] ~= 0) then
      following[#following + 1] = batch
    end
  end
  run.batches = following
end

--- Ends any workers still running when the run stops (only a cancelled run has any) without reporting on them, and
--- removes what they leave behind.
local function end_left(run: JobRun)
  local rec, running = run.rec, run.running
  for _, batch in ipairs(run.batches) do
    local _, _ = sys.close(batch.reader)
    -- Return the batch's scratch directory to `batch.lead` so the sweep below removes it, unless a failing test kept
    -- it.
    if not batch.keep_scratch then batch.lead.scratch = batch.scratch end
    running[#running + 1] = batch.lead
  end
  for _, job in ipairs(running) do
    local handle = assert(job.handle)
    local closed, trouble = handle:close()
    -- Only a successful close settles the child: waiting after a failed close could block forever, because a worker
    -- has no deadline.
    local remains: string? = nil
    if closed then
      local settled, _ = handle:wait()
      if settled ~= nil then remains = settled.remains end
    end
    local scratch = job.scratch
    if (not closed or remains ~= nil) and scratch ~= nil then
      -- A member of its group may still be writing into it.
      local said = remains or tostring(trouble)
      rec.errors[#rec.errors + 1] = job.id .. ": its directory is kept: " .. scratch .. ": " .. said
      job.scratch = nil
    end
  end
  if not rec.sandbox then Child.end_strays() end
  -- Only a cancelled run ends here with workers running, none of them
  -- collected, so nothing reports on what is in their directories. A
  -- stray can race this removal as it can the one above.
  sweep(rec, running, true)
end

--- Says how many tests of the program stood, or would have, on the modules they read ([`test_key.observed_summary`]).
function TestPool.say_observed(rec: Recording)
  local observed = test_key.observed_summary(rec)
  if observed ~= nil then local _, _ = logger.summary("test", observed) end
end

--- Runs every job, `limits.jobs` at a time (fewer once a start is refused for memory: [`put_back`]), each to its
--- verdict or its deadline. If `guard` catches SIGHUP, SIGINT, or SIGTERM, every running worker is stopped and the
--- signal number is returned so the caller terminates with it when the guard closes. Without a guard, signals keep
--- their default behavior and the function returns 0.
---
--- Consecutive tests from the same module start in one worker that runs each test in a forked copy when it can
--- ([`Batch`]). That runs one worker (and one test of that module) at a time, counting as one slot of `limits.jobs`.
--- A worker that retires (because a test failed or left state behind) is replaced by another forking worker for the
--- remaining tests. A worker that cannot fork for its module, or exits without reporting why, is followed by a
--- separate worker for each remaining test. If a worker exits while a test copy is running, that test fails just as
--- if its worker exited before reporting.
---
--- With `bail`, any failure in `rec.failures` (including one recorded before the run) stops new jobs from starting.
--- Passing `limits.deadline_ns` does the same. Jobs already running finish with their own verdicts. Jobs that never
--- start are counted in `rec.not_run` and have no recorded result. A forking worker is stopped once its currently
--- running test finishes.
function TestPool.run_jobs(rec: Recording, jobs: {Job}, limits: State.Limits,
                           guard: Signal.Guard?, bail?: boolean, spent?: test_report.Spent): integer
  if #jobs == 0 then return 0 end
  local program, program_trouble = worker.program()
  if program == nil then
    rec.errors[#rec.errors + 1] = "the test runner cannot find itself: " .. program_trouble
    return 0
  end
  local ran_before = rec.tally.ran
  local run: JobRun = {
    rec = rec, guard = guard, bail = bail == true, own = spent or test_report.unspent(),
    served_ns = Clock.monotonic_ns(), away_ns = 0, reading_ns = 0,
    pending = units_of(jobs, limits), next_unit = 1, running = {}, batches = {}, unforkable_modules = {}, copies = 0,
    workers = 0, retirements = 0, refusals = 0, first_refusal = "", first_retirement = "", stop_at = limits.deadline_ns,
    most = limits.jobs, starved = 0, starts = 0,
  }
  local cancelled = 0
  local phase = progress.phase("test", "running", "test")
  while run.next_unit <= #run.pending or #run.running + #run.batches > 0 do
    while #run.running + #run.batches < run.most and run.next_unit <= #run.pending and not bailing(run) do
      -- The loop's own test holds `next_unit <= #pending`.
      local unit = assert(run.pending[run.next_unit], "next_unit is within pending")
      run.next_unit = run.next_unit + 1
      local starting = Clock.monotonic_ns()
      start_unit(run, unit)
      run.own.starting_ns = run.own.starting_ns + (Clock.monotonic_ns() - starting)
    end
    if #run.running + #run.batches == 0 then
      if bailing(run) then break end
      continue
    end
    if guard ~= nil then
      cancelled = guard:cancelled()
      if cancelled ~= 0 then break end
    end
    serve(run)
    phase.tick(rec.tally.ran - ran_before, #jobs, function(): string
      local busy = Array.copy(run.running)
      for _, batch in ipairs(run.batches) do
        local flying = batch.flying
        if flying ~= nil then busy[#busy + 1] = flying end
      end
      return TestFinish.running_detail(rec, busy)
    end)
  end
  -- No test is left to collect. The workers still running are ended below and are not reported on.
  test_key.keep_waiting(rec)
  if cancelled == 0 and rec.tally.ran - ran_before < #jobs then
    rec.not_run = #jobs - (rec.tally.ran - ran_before)
  end
  if run.most > 0 and run.starved > 0 then
    local _, _ = logger.summary("test", "memory: " .. plural.count(run.starved, "worker's start", "workers' starts") ..
        " refused for memory and requeued; at most " .. tostring(run.most) .. " ran at once afterward")
  end
  if run.workers + run.refusals > 0 then
    local said = "forks: " .. plural.count(run.copies, "test") .. " ran in copies of " ..
      plural.count(run.workers, "worker") .. ", " .. tostring(run.retirements) .. " of which retired early" ..
      (if run.first_retirement ~= "" then " (the first, " .. run.first_retirement .. ")" else "" end)
    if run.refusals > 0 then
      said = said .. "; " .. plural.count(run.refusals, "module") .. " ran a worker for each test, since none could " ..
        "fork (" .. run.first_refusal .. ")"
    end
    local _, _ = logger.summary("test", said)
  end
  TestPool.say_observed(rec)
  end_left(run)
  if guard == nil then return 0 end
  return guard:cancelled()
end

return TestPool
