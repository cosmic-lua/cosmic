--- `cosmic todos`: lists every `TODO:` comment in the tree, along with the commit and date that last touched its line
--- from `git blame`.
---
--- The build maintains the index itself. [`internal.build.work.stage`] scans each file it stages with
--- [`lang.todo_scan`] and writes the results to `todos` in `build.db`. That covers everything the build consumes:
--- Teal files and, in cosmic's own tree, the C core, build.zig, bin/zig and the patch records (whose notes and
--- replace blocks belong to the tree: [`internal.build.todo_record`]). Through `scanned`, it also covers other files
--- the walk passes: scripts and, in cosmic's own tree, `bin/`, `eval/`, `internal/ci/` and `.github/` (workflows,
--- actions and scripts). `scanned` fingerprints those files and reads them only when the fingerprint changes. Blame
--- data lives in `blames`, and only this verb runs git. Without git, or outside a repository, TODOs are still listed
--- without commit info.
---
--- This verb only reads (`reads` on `Spec` in [`cmd/cosmic/verb_spec.tl`], set in [`cmd/cosmic/todos.tl`]), so it
--- does not wait for other runs. If another run holds `build.db`'s write lock, or the pre-run tool check continued
--- without matching the tool to the tree ([`reboot.unchecked`]), it skips staging and blaming and lists what is
--- already committed (`read`).

local work_schema = require("internal.build.work_schema")
local type Database = work_schema.Database
local Child = require("cosmic.child")
local Signal = require("cosmic.signal")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Clock = require("cosmic.clock")
local Time = require("cosmic.time")
local build_paths = require("internal.build.paths")
local link_text = require("internal.cosmic.link_text")
local narrow = require("internal.build.narrow")
local reboot = require("internal.build.reboot")
local work = require("internal.build.work")

local logger = require("internal.build.logger")
local log = logger.log

local record todos
  --- A comment in the working database that opens with a near miss of the indexed TODO spelling
  --- ([`lang.todo_scan.misses`]): its location and the opening as written.
  record Miss
    file: string
    line: integer
    spelling: string
  end

  --- What blame says about one line.
  record Blame
    --- The commit's full hash; all zeros for a line not committed yet.
    commit: string
    --- When the commit was authored, in seconds since the epoch.
    mut author_time: integer
    --- The commit's subject line.
    mut summary: string
    --- Whether the commit is the edge of a shallow history, so the line
    --- may be older than it says.
    mut boundary: boolean
  end

  --- One row of the index.
  record Todo
    --- Its row in `todos`, shared by every file with the same bytes:
    --- what `search` returns.
    id: integer
    file: string
    line: integer
    last: integer
    text: string
    --- "" when the line was not blamed: no git, a file git does not
    --- track, or a line not committed yet.
    mut commit: string
    mut author_time: integer
    mut summary: string
    mut boundary: boolean
  end

  --- What `list` found: every TODO, and how many files it had to blame.
  record Listing
    todos: {Todo}
    blamed: integer
  end

  --- What `index` found.
  record Indexed
    all: {Todo}
    blamed: integer
    misses: {todos.Miss}
    --- Each matching TODO's rank for a search, or nil when there is no search.
    ranks: {integer:integer}?
  end

  --- A command line split by `arguments`.
  record Arguments
    --- Paths as returned by [`internal.build.narrow.paths`], or empty for the whole tree.
    paths: {string}
    --- The words read as paths, as written.
    named: {string}
    --- What to search the TODOs' text for.
    words: {string}
  end
end

--- Parses `git blame --line-porcelain` output into a table keyed by final line number.
function todos.parse_blame(porcelain: string): {integer:todos.Blame}
  local out: mut {integer:todos.Blame} = {}
  local current: todos.Blame? = nil
  local final: integer? = nil
  for line in porcelain:gmatch("([^\n]*)\n?") do
    local commit, at = line:match("^(%x+) %d+ (%d+)")
    if commit ~= nil and #commit >= 40 then
      final = math.tointeger(tonumber(at))
      current = { commit = commit, author_time = 0, summary = "", boundary = false }
    elseif current ~= nil then
      if line:sub(1, 1) == "\t" then
        if final ~= nil then
          out[final] = current
        end
        current = nil
        final = nil
      elseif line:sub(1, 12) == "author-time " then
        current.author_time = math.tointeger(tonumber(line:sub(13))) or 0
      elseif line:sub(1, 8) == "summary " then
        current.summary = line:sub(9)
      elseif line == "boundary" then
        current.boundary = true
      end
    end
  end
  return out
end

--- Maximum time a single git call may run before it is stopped and its output discarded, so a TODO is listed unblamed
--- rather than omitted.
local git_timeout_ns = Clock.seconds(30)

--- Stand-in for git passed to [`todos.list`]. Returns the output for one call's arguments (after `-C root`) on
--- success, or nil if git would fail. When nil, the system's git runs instead.
local type GitRunner = function(root: string, args: {string}): string?

--- Runs git in `root` (using `run_git` if provided). Returns its output on success, or nil on failure.
local function git(root: string, args: {string}, run_git: GitRunner?): string?
  if run_git ~= nil then
    return run_git(root, args)
  end
  local found, _ = Proc.find("git")
  if found == nil then
    return nil
  end
  local argv: mut {string} = { found, "-C", root }
  for _, each in ipairs(args) do
    argv[#argv + 1] = each
  end
  local result, _ = Child.run(argv, {
    stdin = "null", stdout = "capture", stderr = "null", timeout_ns = git_timeout_ns,
  })
  local result_stdout = result and result.stdout
  if result == nil or not result.ok or result_stdout == nil then
    return nil
  end
  return result_stdout
end

--- Returns true if `root` or an ancestor directory contains a `.git` entry (a repository directory or a worktree
--- file), as git looks for one. Does not check for a repository named by GIT_DIR alone without a `.git` above the
--- tree.
local function in_repository(root: string): boolean
  local dir, _ = Fs.absolute(root)
  while dir ~= nil do
    -- If `.git` cannot be accessed (EACCES), git could not open it either.
    local there_status, _ = Fs.status(dir .. "/.git")
    local there = there_status ~= nil and there_status.exists
    if there == true then return true end
    local parent = Fs.dirname(dir)
    if parent == dir then return false end
    dir = parent
  end
  return false
end

--- Returns the commit `HEAD` names, or "" if git is unavailable or `root` is not in a repository. Outside a
--- repository, git is neither looked for nor started, and blame is skipped: a tree that is not a checkout lists its
--- TODOs unblamed and reads nothing from the system.
local function head_of(root: string, run_git: GitRunner?): string
  if not in_repository(root) then
    return ""
  end
  local out = git(root, { "rev-parse", "--verify", "-q", "HEAD" }, run_git)
  if out == nil then
    return ""
  end
  return out:match("^(%x+)") or ""
end

--- Returns the number of `git blame` calls that run at once. The count is one per processor, up to a few, because
--- each call is a short process mostly waiting on the disk.
local function blame_jobs(): integer
  return math.max(1, math.min(8, Proc.cpu_count()))
end

--- File at the tree's root listing commits that `git blame` skips, one hash per line. When the file exists, a commit
--- that only rewrote lines (such as a sweep of the tree's comments) leaves each line on the commit that wrote it.
local IGNORED_REVS <const> = ".git-blame-ignore-revs"

--- Returns the `git blame` arguments to blame `lines` of `file`, skipping the commits listed in the file `ignored` if
--- given.
local function blame_args(file: string, lines: {integer}, ignored: string?): {string}
  local args: mut {string} = { "blame", "--line-porcelain" }
  if ignored ~= nil then
    args[#args + 1] = "--ignore-revs-file"
    args[#args + 1] = ignored
  end
  for _, line in ipairs(lines) do
    args[#args + 1] = "-L"
    args[#args + 1] = tostring(line) .. "," .. tostring(line)
  end
  args[#args + 1] = "--"
  args[#args + 1] = file
  return args
end

--- Returns the path to the file of commits to skip if it exists in `root`, or nil.
local function ignored_revs(root: string): string?
  local listed_status, _ = Fs.status(root .. "/" .. IGNORED_REVS)
  local listed = listed_status ~= nil and listed_status.exists
  if listed == true then return root .. "/" .. IGNORED_REVS end
  return nil
end

--- A running `git blame` call: its deadline, its output once it ends (nil if it failed), and how to drop it.
local record BlameRun
  file: string
  deadline: integer
  handle?: Child.Handle
  said: function(): string?
  drop: function()
end

--- How [`blame_all`] runs its blames: `start` begins a blame with the given arguments, and `wait` returns the run in
--- `running` that has ended, or nil and whether supervision failed.
local record Blamer
  start: function(file: string, args: {string}): BlameRun?
  wait: function(running: {BlameRun}): BlameRun?, boolean
end

--- Returns a [`Blamer`] that starts the system's git `program` in `root`.
local function spawning(program: string, root: string): Blamer
  local run_of: mut {Child.Handle:BlameRun} = {}
  return {
    start = function(file: string, args: {string}): BlameRun?
      local argv: mut {string} = { program, "-C", root }
      for _, each in ipairs(args) do
        argv[#argv + 1] = each
      end
      local handle, _ = Child.start(argv, { timeout_ns = Child.FOREVER, stdin = "null", stdout = "capture", stderr = "null" })
      if handle == nil then return nil end
      local run: BlameRun = {
        file = file,
        deadline = Clock.monotonic_ns() + git_timeout_ns,
        handle = handle,
        said = function(): string?
          local result, _ = handle:wait()
          local stdout = result and result.stdout
          if result ~= nil and result.ok and stdout ~= nil then
            return stdout
          end
          return nil
        end,
        drop = function()
          local _, _ = handle:close()
        end,
      }
      run_of[handle] = run
      return run
    end,
    wait = function(running: {BlameRun}): BlameRun?, boolean
      local handles: mut {Child.Handle} = {}
      for _, run in ipairs(running) do
        local waited_on = run.handle
        if waited_on ~= nil then handles[#handles + 1] = waited_on end
      end
      local done, trouble = Child.wait_any(handles, Clock.ms(100))
      if done == nil then return nil, trouble.kind ~= "timeout" end
      return run_of[done], false
    end,
  }
end

--- Returns a [`Blamer`] that calls `run_git` when each blame starts, so every blame has already ended by the time it
--- is checked.
local function answering(run_git: GitRunner, root: string): Blamer
  return {
    start = function(file: string, args: {string}): BlameRun?
      local answer = run_git(root, args)
      return {
        file = file,
        deadline = math.maxinteger,
        said = function(): string? return answer end,
        drop = function() end,
      }
    end,
    wait = function(running: {BlameRun}): BlameRun?, boolean
      return running[1], false
    end,
  }
end

--- Returns blame for the first line of each TODO across files, keyed by file. Runs up to [`blame_jobs`] git calls at
--- a time, skipping commits listed in `IGNORED_REVS`. A file with no git output maps to an empty table. Once `guard`
--- catches a signal, every running git process is ended and blaming stops. If `run_git` is given, its return value is
--- used as each call's output and no process starts.
local function blame_all(root: string, lines: {string:{integer}}, order: {string},
                         guard: Signal.Guard?,
                         run_git: GitRunner?): {string:{integer:todos.Blame}}
  local out: mut {string:{integer:todos.Blame}} = {}
  local ignored = ignored_revs(root)
  local blamer: Blamer
  if run_git ~= nil then
    blamer = answering(run_git, root)
  else
    -- Locate `git` once and reuse it for every call.
    local program, _ = Proc.find("git")
    if program == nil then
      for _, file in ipairs(order) do
        out[file] = {}
      end
      return out
    end
    blamer = spawning(program, root)
  end
  local limit = blame_jobs()
  local running: mut {BlameRun} = {}
  local next_file = 1
  while next_file <= #order or #running > 0 do
    while #running < limit and next_file <= #order do
      local file = assert(order[next_file], "next_file is within order")
      next_file = next_file + 1
      out[file] = {}
      local run = blamer.start(file, blame_args(file, assert(lines[file], "every file in order has its lines"), ignored))
      if run ~= nil then
        running[#running + 1] = run
      end
    end
    if #running == 0 then
      break
    end
    if guard ~= nil and guard:cancelled() ~= 0 then
      break
    end
    local done, failed = blamer.wait(running)
    local now = Clock.monotonic_ns()
    local still: mut {BlameRun} = {}
    for _, run in ipairs(running) do
      if rawequal(run, done) then
        local said = run.said()
        if said ~= nil then
          out[run.file] = todos.parse_blame(said)
        end
      elseif (done == nil and failed) or now >= run.deadline then
        -- Supervision failed, or git ran past its time: the file's
        -- TODOs are listed unblamed.
        run.drop()
      else
        still[#still + 1] = run
      end
    end
    running = still
  end
  for _, run in ipairs(running) do
    run.drop()
  end
  return out
end

--- Runs [`blame_all`] under a [`Signal.guard`]. SIGHUP, SIGINT or SIGTERM ends every running git process, then ends
--- this process when the guard closes, as [`internal.build.test`] does for its workers. If the caller already holds a
--- guard (such as `run` called in-process), the signal is left to the caller's guard. If no guard can be opened, runs
--- unguarded and signals act as usual.
local function blame_files(root: string,
                           lines: {string:{integer}},
                           order: {string},
                           run_git: GitRunner?): {string:{integer:todos.Blame}}
  if run_git ~= nil then return blame_all(root, lines, order, nil, run_git) end
  local opened, _ = Signal.guard()
  if opened == nil then return blame_all(root, lines, order, nil, nil) end
  local guard <close> = opened
  return blame_all(root, lines, order, guard, nil)
end

--- Returns true if the commit hash is the hash blame gives an uncommitted line.
local function uncommitted(commit: string): boolean
  return commit:match("^0+$") ~= nil
end

--- One TODO with the digest of the file text it was found in, and whether
--- `blames` holds its blame for the current `HEAD`.
local record Row
  todo: todos.Todo
  sha256: string
  blamed: boolean
end

--- Returns every TODO in the staged tree with its known blame, in file and line order. A row with no blame for `head`
--- has `commit` "" and `blamed` false.
local function rows_of(db: Database, head: string): {Row}?, string
  local answered, answer_why = db:map(
    "SELECT f.path, t.line, t.last, t.text, t.sha256, b.commit_id, " ..
      "b.author_time, b.summary, b.boundary, t.id FROM " ..
      "(SELECT path, sha256 FROM files UNION SELECT path, sha256 FROM tool " ..
      "UNION SELECT path, sha256 FROM scanned) f " ..
      "JOIN todos t ON t.sha256 = f.sha256 " ..
      "LEFT JOIN blames b ON b.path = f.path AND b.line = t.line " ..
      "AND b.sha256 = t.sha256 AND b.head = ?1 " ..
      "ORDER BY f.path, t.line", { { text = head } }, function(row: Sqlite.Row): Row
        local blamed = not row:null(6)
        return {
          todo = {
            id = row:integer(10),
            file = row:text(1),
            line = row:integer(2),
            last = row:integer(3),
            text = row:text(4),
            commit = if blamed then row:text(6) else "" end,
            author_time = if blamed then row:integer(7) else 0 end,
            summary = if blamed then row:text(8) else "" end,
            boundary = blamed and row:integer(9) ~= 0,
          },
          sha256 = row:text(5),
          blamed = blamed,
        }
      end)
  if not answered then return nil, tostring(answer_why) end
  return answered, ""
end

--- Moves the blame recorded at an earlier `HEAD` to `head` for every file not touched by the commits between them,
--- because git blames those lines on the same commits as before. This takes two git calls per earlier `HEAD`,
--- regardless of the number of files. Any file touched between them is left to be blamed again. If the earlier `HEAD`
--- is not an ancestor of `head` (after a rebase or reset that may have dropped referenced commits), every file is
--- left to be blamed again.
local function carry_forward(db: Database, root: string, head: string,
                             run_git: GitRunner?): boolean, string
  if head == "" then
    return true, ""
  end
  local heads, trouble = db:rows(
    "SELECT DISTINCT head FROM blames WHERE head != ?1 AND head != ''",
    { { text = head } })
  if heads == nil then
    return false, tostring(trouble)
  end
  for _, row in ipairs(heads) do
    local old = row:text(1)
    local ancestor = git(root, { "merge-base", "--is-ancestor", old, head }, run_git)
    local changed: string? = nil
    if ancestor ~= nil then
      changed = git(root, { "diff", "--name-only", "--no-renames", "--relative",
        old, head, "--" }, run_git)
    end
    if changed ~= nil then
      local touched: mut {string:boolean} = {}
      for path in changed:gmatch("([^\n]+)") do
        touched[path] = true
      end
      -- A commit added to or removed from the ignored-revs file may be the commit that any line is blamed on.
      local ignore_moved = touched[IGNORED_REVS] == true
      local kept, rows_trouble = db:rows(
        "SELECT DISTINCT path FROM blames WHERE head = ?1", { { text = old } })
      if kept == nil then
        return false, tostring(rows_trouble)
      end
      for _, each in ipairs(kept) do
        if not ignore_moved and touched[each:text(1)] ~= true then
          local ok, move_trouble = db:run(
            "UPDATE blames SET head = ?1 WHERE head = ?2 AND path = ?3",
            { { text = head }, { text = old }, { text = each:text(1) } })
          if not ok then
            return false, tostring(move_trouble)
          end
        end
      end
    end
  end
  return true, ""
end

--- Drops the blame of every line blamed on an edge of history that is not an edge now. After `git fetch --unshallow`
--- or `--deepen`, the commit a shallow clone stopped at has parents again, and blame names the commit that really
--- wrote the line. A root commit stays an edge, so a line blamed on it keeps its blame. Runs one git call
--- (`rev-list --no-walk --parents`) that reads only the edge commits, and only when a line is blamed on an edge. A
--- shallow clone's edge shows no parents. If git fails, the blame is kept.
local function drop_stale_edges(db: Database, root: string, head: string,
                                run_git: GitRunner?): boolean, string
  if head == "" then
    return true, ""
  end
  local edges, trouble = db:rows(
    "SELECT DISTINCT commit_id FROM blames WHERE head = ?1 AND boundary != 0",
    { { text = head } })
  if edges == nil then
    return false, tostring(trouble)
  end
  if edges[1] == nil then
    return true, ""
  end
  local args: mut {string} = { "rev-list", "--no-walk", "--parents" }
  for _, edge in ipairs(edges) do
    args[#args + 1] = edge:text(1)
  end
  local said = git(root, args, run_git)
  if said == nil then
    return true, ""
  end
  local grown: mut {string:boolean} = {}
  for line in said:gmatch("([^\n]+)") do
    local commit, parents = line:match("^(%x+)(.*)$")
    if commit ~= nil and parents ~= nil and parents:find("%x") ~= nil then
      grown[commit] = true
    end
  end
  for _, edge in ipairs(edges) do
    local commit = edge:text(1)
    if grown[commit] == true then
      local ok, drop_trouble = db:run(
        "DELETE FROM blames WHERE head = ?1 AND boundary != 0 AND commit_id = ?2",
        { { text = head }, { text = commit } })
      if not ok then
        return false, tostring(drop_trouble)
      end
    end
  end
  return true, ""
end

--- Blames every row not yet blamed for `head` (one git call per file), stores the results in `blames`, and drops rows
--- with no matching TODO. Returns the number of files blamed.
local function blame_rows(db: Database, root: string, head: string,
                          rows: {Row}, run_git: GitRunner?): integer?, string
  local pruned, prune_trouble = db:run(
    "DELETE FROM blames WHERE head != ?1 OR NOT EXISTS (SELECT 1 FROM " ..
      "(SELECT path, sha256 FROM files UNION SELECT path, sha256 FROM tool " ..
      "UNION SELECT path, sha256 FROM scanned) f " ..
      "JOIN todos t ON t.sha256 = f.sha256 WHERE f.path = blames.path " ..
      "AND t.line = blames.line AND t.sha256 = blames.sha256)",
    { { text = head } })
  if not pruned then
    return nil, tostring(prune_trouble)
  end
  if head == "" then
    return 0, ""
  end
  local order: mut {string} = {}
  local pending: mut {string:mut {Row}} = {}
  for _, row in ipairs(rows) do
    if not row.blamed then
      local file = row.todo.file
      if pending[file] == nil then order[#order + 1] = file end
      local held = pending[file] or {}
      pending[file] = held
      table.insert(held, row)
    end
  end
  local lines: mut {string:{integer}} = {}
  for _, file in ipairs(order) do
    local at: mut {integer} = {}
    for _, row in ipairs((assert(pending[file], "every file in order has pending rows"))) do
      table.insert(at, row.todo.line)
    end
    lines[file] = at
  end
  local blamed = blame_files(root, lines, order, run_git)
  for _, file in ipairs(order) do
    local said = assert(blamed[file], "every file in order was blamed")
    for _, row in ipairs((assert(pending[file], "every file in order has pending rows"))) do
      local line = said[row.todo.line]
      local known = if line ~= nil and not uncommitted(line.commit) then line else nil end
      local todo = row.todo
      todo.commit = if known ~= nil then known.commit else "" end
      todo.author_time = if known ~= nil then known.author_time else 0 end
      todo.summary = if known ~= nil then known.summary else "" end
      todo.boundary = if known ~= nil then known.boundary else false end
      local ok, trouble = db:run(
        "INSERT OR REPLACE INTO blames (path, line, sha256, head, commit_id, " ..
          "author_time, summary, boundary) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
        { { text = file }, { integer = todo.line }, { text = row.sha256 },
          { text = head }, { text = todo.commit }, { integer = todo.author_time },
          { text = todo.summary }, { integer = if todo.boundary then 1 else 0 end } })
      if not ok then
        return nil, file .. ": " .. tostring(trouble)
      end
    end
  end
  return #order, ""
end

--- Returns `rows` as a listing with `blamed` as the count of blamed files.
local function listing_of(rows: {Row}, blamed: integer): todos.Listing
  local out: mut {todos.Todo} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = row.todo
  end
  return { todos = out, blamed = blamed }
end

--- Returns every TODO in the tree staged into `db` in file and line order, blamed when git can, along with how many
--- files were blamed. If `run_git` is given, it handles every git call instead of the system git (for a test's
--- recorded output). The tree must still be in a repository.
function todos.list(db: Database, root: string,
                    run_git?: function(root: string, args: {string}): string?
): todos.Listing?, string
  local head = head_of(root, run_git)
  local carried, carry_trouble = carry_forward(db, root, head, run_git)
  if not carried then
    return nil, carry_trouble
  end
  local kept, edge_trouble = drop_stale_edges(db, root, head, run_git)
  if not kept then
    return nil, edge_trouble
  end
  local rows, trouble = rows_of(db, head)
  if rows == nil then
    return nil, trouble
  end
  local blamed, blame_trouble = blame_rows(db, root, head, rows, run_git)
  if blamed == nil then
    return nil, blame_trouble
  end
  return listing_of(rows, blamed), ""
end

--- Returns every TODO that `db` holds, as [`todos.list`] does, without writing anything. A TODO not yet blamed for
--- `HEAD` is listed with no commit, and no TODO is blamed. This is what `todos` lists from a working database when
--- another run holds the write lock.
local function read(db: Database, root: string): todos.Listing?, string
  local rows, trouble = rows_of(db, head_of(root, nil))
  if rows == nil then
    return nil, trouble
  end
  return listing_of(rows, 0), ""
end

--- Returns every near miss in `db` in file order, except a bare `TODO` in Markdown, where a `#` or `*` line is a
--- heading or a list item rather than a comment. Filtered here because a stored row depends only on the file's bytes
--- and does not record the file's name.
local function misses_of(db: Database): {todos.Miss}?, string
  local answered, answer_why = db:map(
    "SELECT f.path, m.line, m.spelling FROM " ..
      "(SELECT path, sha256 FROM files UNION SELECT path, sha256 FROM tool " ..
      "UNION SELECT path, sha256 FROM scanned) f " ..
      "JOIN todo_misses m ON m.sha256 = f.sha256 ORDER BY f.path, m.line", {},
    function(row: Sqlite.Row): todos.Miss
      return { file = row:text(1), line = row:integer(2), spelling = row:text(3) }
    end)
  if not answered then return nil, tostring(answer_why) end
  return answered, ""
end

--- Formats `seconds` since the epoch as a UTC date (`YYYY-MM-DD`). Returns `??????????` if `seconds` falls outside
--- the nanosecond range of Time (such as a forged commit date), instead of a wrapped date.
function todos.date(seconds: integer): string
  if seconds < math.mininteger // Clock.seconds(1) + 1 or seconds > math.maxinteger // Clock.seconds(1) then
    return "??????????"
  end
  return Time.format_date(Clock.seconds(seconds))
end

--- Formats `todo` as `todos` lists it: location, date, commit, and text, with links shown as their code spans
--- ([`link_text.unlinked`]). A line blamed on the edge of a shallow history (`^`) is older than that commit's date,
--- so its date is `unknown`.
function todos.render(todo: todos.Todo): string
  local when = "----------"
  local commit = "-------"
  if todo.commit ~= "" then
    when = if todo.boundary then "unknown   " else todos.date(todo.author_time) end
    commit = (if todo.boundary then "^" else "" end) .. todo.commit:sub(1, 7)
  end
  return todo.file .. ":" .. tostring(todo.line) .. ": " .. when .. " " .. commit ..
    " " .. link_text.unlinked(todo.text)
end

--- Returns the words of `query` as an FTS5 query that requires every word to match, matching how `cosmic docs`
--- searches. Each word is quoted so FTS5 treats it as a literal rather than syntax.
local function quoted_words(query: string): string
  local words: mut {string} = {}
  for word in query:gmatch("[%w_]+") do
    words[#words + 1] = '"' .. word .. '"'
  end
  return table.concat(words, " ")
end

--- Returns the TODOs whose text matches `query` as a map from `id` to rank, starting at 1 for the best match. Parses
--- `query` as FTS5 syntax (a "phrase", OR, a prefix*) when valid. Otherwise (as for [`cosmic.sys`], which is not valid
--- FTS5 syntax), quotes each word and requires every word to match.
function todos.search(db: Database, query: string): {integer:integer}?, string
  local sql = "SELECT rowid FROM todos_fts WHERE todos_fts MATCH ?1 ORDER BY rank"
  local first, _ = db:rows(sql, { { text = query } })
  local rows: Sqlite.Rows = {}
  if first ~= nil then
    rows = first
  else
    local words = quoted_words(query)
    if words == "" then
      return {}, ""
    end
    local retried, trouble = db:rows(sql, { { text = words } })
    if retried == nil then
      return nil, tostring(trouble)
    end
    rows = retried
  end
  local out: mut {integer:integer} = {}
  for index, row in ipairs(rows) do
    out[row:integer(1)] = index
  end
  return out, ""
end

--- Splits `argv` into paths and search words. A word is treated as a path when it resolves absolutely or relative to
--- `root` (the working directory `run` resolves). Paths narrow the listing as [`internal.build.narrow`] does for
--- every verb; `.` names the whole tree, so it narrows nothing.
function todos.arguments(root: string, argv: {string}): todos.Arguments
  local named: mut {string} = {}
  local written: mut {string} = {}
  local words: mut {string} = {}
  for _, word in ipairs(argv) do
    -- Treat an argument as a path if it resolves, and as a search word otherwise, like `cosmic docs` takes a symbol
    -- first and words after.
    local full = if word:sub(1, 1) == "/" then word else root .. "/" .. word end
    local absolute, _ = Fs.absolute(full)
    if word ~= "" and absolute ~= nil then
      named[#named + 1] = full
      written[#written + 1] = word
    else
      words[#words + 1] = word
    end
  end
  return { paths = narrow.paths(root, named), named = written, words = words }
end

--- Directory of recorded git output that tests replay. These recordings contain `TODO:` lines of their own that do
--- not belong to the tree.
local FIXTURES <const> = "testdata/todos_git/"

--- Returns true if `file` is one of the recorded git outputs ([`FIXTURES`]).
local function fixture(file: string): boolean
  return file:sub(1, #FIXTURES) == FIXTURES
end

--- Returns the index that `cosmic todos` reads. Stages the tree as a build does (or reads committed data if another
--- run holds the working database), blames the files that changed, and searches for `query` when it is not empty.
--- Returns nil and an exit status on failure, after logging the reason. `query` is the text to search TODOs for, or
--- "" for no search. `seen` lets a test control how the check sees the running tool ([`reboot.Seen`]).
function todos.index(root: string, query: string, seen?: reboot.Seen): (todos.Indexed) | (nil, integer)
  local standing, standing_trouble = reboot.standing(root, seen)
  if standing == nil then
    log:complain("todos: " .. standing_trouble)
    return nil, 5
  end
  -- Remake the working database if it has another schema and no run holds it, as a build does, unless a newer tool
  -- created it and this is not the tree's own binary. If the check above proceeded without verifying the tool against
  -- the tree, this tool's code may be older than the tree's; stage nothing and read what is already there, provided
  -- this tool's code staged it ([`work.other_code`]).
  local handle: work.Handle? = nil
  local other: string? = nil
  if not reboot.unchecked(root) then
    local opening, open_trouble = work.try_open_remaking(root, reboot.runs_own(root, seen))
    if opening == nil then
      log:complain("todos: " .. open_trouble)
      return nil, 5
    end
    handle, other = opening.handle, opening.other_schema
  end
  local db: Database
  if handle ~= nil then
    -- Stage and blame under the write lock. A `cosmic test` started meanwhile waits for it, which takes seconds only
    -- on a tree not blamed before, because later runs blame only the files that changed. This is simpler than adding
    -- a second transaction.
    local staged, stage_trouble = work.stage(handle, standing)
    if staged == nil then
      local _, _ = work.abort(handle)
      log:complain("todos: " .. stage_trouble)
      return nil, 5
    end
    db = handle.db
  else
    local working = build_paths.resolve(root).working
    local readable: Sqlite.Handle? = nil
    if other == nil then
      if not reboot.unchecked(root) then work.tell_busy("todos", working) end
      local opened, read_trouble = Sqlite.open(working)
      if opened == nil then
        log:complain("todos: " .. tostring(read_trouble))
        return nil, 5
      end
      local found, schema_trouble = work.other_schema(opened)
      if found == nil and schema_trouble ~= "" then
        local _, _ = opened:close()
        log:complain("todos: " .. schema_trouble)
        return nil, 5
      end
      if found == nil then
        readable = opened
      else
        local _, _ = opened:close()
        other = found
      end
    end
    if readable == nil then
      work.tell_other_schema("todos", working, other or "", root)
      log:complain("todos: no TODOs listed; the working database belongs to another tool")
      return nil, 5
    end
    -- Refuse to read rows staged by another tool's code.
    local staged_by, staged_by_trouble = work.other_code(readable)
    if staged_by == nil and staged_by_trouble ~= "" then
      local _, _ = readable:close()
      log:complain("todos: " .. staged_by_trouble)
      return nil, 5
    end
    if staged_by ~= nil then
      local _, _ = readable:close()
      work.tell_other_code("todos", working, staged_by, root)
      log:complain("todos: no TODOs listed; another tool's code staged the working database")
      return nil, 5
    end
    -- Refuse to read a database whose tables do not match this tool's schema, even if its stamps match.
    local typed, typed_trouble = Sqlite.hold(readable, work_schema.Database)
    if typed == nil then
      local _, _ = readable:close()
      if typed_trouble.code ~= nil then
        log:complain("todos: " .. tostring(typed_trouble))
        return nil, 5
      end
      work.tell_other_schema("todos", working, "of another shape", root)
      log:complain("todos: no TODOs listed; the working database belongs to another tool")
      return nil, 5
    end
    db = typed
  end
  -- Logs `trouble` and releases `db`: aborts the handle if held, or closes `db` on a read-only run.
  local function failed(trouble: string): integer
    if handle ~= nil then
      local _, _ = work.abort(handle)
    else
      local _, _ = db:close()
    end
    log:complain("todos: " .. trouble)
    return 5
  end
  local listing, list_trouble: todos.Listing?, string
  if handle ~= nil then
    listing, list_trouble = todos.list(db, root)
  else
    listing, list_trouble = read(db, root)
  end
  if listing == nil then
    return nil, failed(list_trouble)
  end
  local blamed = listing.blamed
  local all: mut {todos.Todo} = {}
  for _, each in ipairs(listing.todos) do
    if not fixture(each.file) then all[#all + 1] = each end
  end
  local misses, misses_trouble = misses_of(db)
  if misses == nil then
    return nil, failed(misses_trouble)
  end
  local ranks: {integer:integer}? = nil
  if query ~= "" then
    local found, search_trouble = todos.search(db, query)
    if found == nil then
      return nil, failed(search_trouble)
    end
    ranks = found
  end
  if handle ~= nil then
    local closed, close_trouble = work.close(handle)
    if not closed then
      log:complain("todos: " .. close_trouble)
      return nil, 5
    end
  else
    local _, _ = db:close()
  end
  return { all = all, blamed = blamed, misses = misses, ranks = ranks }
end

return todos
