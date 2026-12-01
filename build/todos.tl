--- `cosmic todos`: every `TODO:` comment in the tree, each with the
--- commit that last touched its line and when, as `git blame` says.
---
--- The index is built by the build itself: [`build.work.stage`] scans each
--- file it stages ([`build.todo_scan`]) as it reads it, into `todos` in
--- `build.db`. That covers what the build consumes (Teal and, in
--- cosmic's own tree, the C core, build.zig, bin/zig and the patch
--- records, whose notes and replace blocks alone are the tree's own:
--- [`build.todo_scan.scan_record`]) and, through
--- `scanned`, everything else the walk passes: scripts and, in cosmic's
--- own tree, `bin/`, `eval/`, `ci/` and `.github/` (workflows, actions
--- and scripts). `scanned` fingerprints those files, which are read only
--- when the fingerprint moves. Blame is kept in `blames`, and only this
--- verb runs git. With no git, or outside a repository, TODOs are still
--- listed, with no commit.
---
--- It only reads ([`verb_spec.Spec`]'s `reads`): it waits for no other
--- run. Where one holds `build.db`'s write lock, or the check of the
--- tool before it went on without holding the tool to the tree
--- ([`reboot.unchecked`]), it stages and blames nothing and lists what
--- is committed there (`read`).

local work_schema = require("build.work_schema")
local type Database = work_schema.Database
local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Signal = require("cosmic.signal")
local Code = require("build.todo_code")
local Items = require("build.todo_items_cli")
local Verb = require("cmd.cosmic.help.todos")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Clock = require("cosmic.clock")
local Time = require("cosmic.time")
local build_paths = require("build.paths")
local clock = require("build.clock")
local link_text = require("cosmic.internal.link_text")
local narrow = require("build.narrow")
local plural = require("build.plural")
local reboot = require("build.reboot")
local work = require("build.work")

local logger = require("build.logger")
local log = logger.log
local verb_spec = require("build.verb_spec")

--- One comment `db` holds that opens with a near miss of the indexed
--- spelling ([`build.todo_scan.misses`]): where, and the opening as written.
local record Miss
  file: string
  line: integer
  spelling: string
end

local record todos
  --- The verb's registration: see build/verb_spec.tl.
  mut spec: verb_spec.Spec
  run: function(argv: {string}, at?: string, seen?: reboot.Seen): integer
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
    misses: {Miss}
    --- Each matching TODO's rank, for a search; nil for none.
    ranks: {integer:integer}?
  end

  --- A command line split by `arguments`.
  record Arguments
    --- As [`build.narrow.paths`] returns them; none for the whole tree.
    paths: {string}
    --- The words read as paths, as written.
    named: {string}
    --- What to search the TODOs' text for.
    words: {string}
  end
end

--- What `git blame --line-porcelain` said, by final line number.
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

--- How long one git call may take before it is ended and its output
--- taken as none: a TODO is listed unblamed rather than not at all.
local git_timeout_ns = Clock.seconds(30)

--- A stand-in for git, which [`todos.list`] takes in its place: returns
--- the output of one call's arguments (past `-C root`) where it succeeds
--- and nil where git would fail. A caller that names none runs the
--- system's git.
local type GitRunner = function(root: string, args: {string}): string?

--- Runs git in `root`, its output when it succeeds, through `run_git`
--- where one is given.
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

--- Whether `root` lies in a git repository: whether it, or a directory
--- above it, holds a `.git` -- a repository's directory, or a
--- worktree's file -- as git looks for one. A repository named by
--- GIT_DIR alone, with no `.git` above the tree, is not looked for.
local function in_repository(root: string): boolean
  local dir, _ = Fs.absolute(root)
  while dir ~= nil do
    -- One that cannot be looked at (EACCES) is none git could open.
    local there_status, _ = Fs.status(dir .. "/.git")
    local there = there_status ~= nil and there_status.exists
    if there == true then return true end
    local parent = Fs.dirname(dir)
    if parent == dir then return false end
    dir = parent
  end
  return false
end

--- The commit `HEAD` names, or "" with no git or no repository. Outside
--- a repository no git is looked for or started, and so none of the
--- blame after it: a tree that is no checkout lists its TODOs unblamed
--- and reads nothing of the system's.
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

--- How many `git blame` calls run at once: one per processor, up to a
--- few, since each is a short process mostly waiting on the disk.
local function blame_jobs(): integer
  return math.max(1, math.min(8, Proc.cpu_count()))
end

--- The commits blame passes over, one hash a line, when the tree's root
--- holds the file: a commit that only rewrote lines (a sweep of the
--- tree's comments) leaves each line on the commit that wrote it.
local IGNORED_REVS <const> = ".git-blame-ignore-revs"

--- The arguments of the `git blame` that says who wrote `lines` of `file`,
--- past the commits `ignored` (a file of them) lists, where there is one.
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

--- The file of commits to pass over, where `root` holds one.
local function ignored_revs(root: string): string?
  local listed_status, _ = Fs.status(root .. "/" .. IGNORED_REVS)
  local listed = listed_status ~= nil and listed_status.exists
  if listed == true then return root .. "/" .. IGNORED_REVS end
  return nil
end

--- One `git blame` under way: when it must be given up on, what it said
--- once it has ended (nil where it failed), and how to drop it.
local record BlameRun
  file: string
  deadline: integer
  handle?: Child.Handle
  said: function(): string?
  drop: function()
end

--- How [`blame_all`] runs its blames: `start` begins the one with these
--- arguments, and `wait` returns which of the `running` has ended, or
--- none and whether supervising them failed.
local record Blamer
  start: function(file: string, args: {string}): BlameRun?
  wait: function(running: {BlameRun}): BlameRun?, boolean
end

--- A [`Blamer`] that starts the system's git `program` in `root`.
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

--- A [`Blamer`] that calls `run_git` for each blame at its start, so
--- every one has ended as soon as it is asked of.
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

--- Blame for the first line of each TODO in several files, by file,
--- running the calls [`blame_jobs`] at a time, past the commits
--- `IGNORED_REVS` lists; a file git has nothing to
--- say about maps to an empty table. Once `guard` has caught a signal,
--- it ends every git and stops. With `run_git`, each call's output
--- is what it returns, and no process starts.
local function blame_all(root: string, lines: {string:{integer}}, order: {string},
                         guard: Signal.Guard?,
                         run_git: GitRunner?): {string:{integer:todos.Blame}}
  local out: mut {string:{integer:todos.Blame}} = {}
  local ignored = ignored_revs(root)
  local blamer: Blamer
  if run_git ~= nil then
    blamer = answering(run_git, root)
  else
    -- git as `git` finds it, found once for every call.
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

--- [`blame_all`] under a [`Signal.guard`]: SIGINT or SIGTERM ends every git
--- still running, then this process when the guard closes, as
--- [`build.test`] does for its workers. Under a guard of its caller's
--- (todos's `run` called in-process under one), the signal is left to
--- that one. Unguarded where no guard can be had, where a signal acts
--- as it would.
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

--- Whether a commit hash is the one blame gives a line not committed.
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

--- Every TODO in the staged tree with what is known of its blame, in
--- file and line order: a row with no blame for `head` has `commit` ""
--- and `blamed` false.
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
        local blamed = not row:is_null(6)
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

--- Moves the blame recorded at an earlier `HEAD` on to `head`, for
--- every file the commits between them did not touch: git blames such
--- a file's lines on the same commits as before. That takes two git
--- calls per earlier `HEAD`, whatever the number of files. A file they
--- touched, or every file when the earlier `HEAD` is not an ancestor of
--- this one -- a rebase or a reset, which may have dropped the commits
--- the rows name -- is left to be blamed again.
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
      -- A commit blame now passes over, or no longer does, may be the
      -- one any line is blamed on.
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

--- Blames every row not yet blamed for `head`, one git call per file,
--- keeping what it says in `blames`, and drops the rows there no TODO
--- stands on any more. Returns how many files it blamed.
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
  local pending: mut {string:{Row}} = {}
  for _, row in ipairs(rows) do
    if not row.blamed then
      local file = row.todo.file
      if pending[file] == nil then
        pending[file] = {}
        order[#order + 1] = file
      end
      table.insert(pending[file], row) -- checked: overload_none -- untyped: call
    end
  end
  local lines: mut {string:{integer}} = {}
  for _, file in ipairs(order) do
    lines[file] = {}
    for _, row in ipairs((assert(pending[file], "every file in order has pending rows"))) do
      table.insert(lines[file], row.todo.line) -- checked: overload_none -- untyped: call
    end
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

--- `rows` as a listing, `blamed` files having been blamed for it.
local function listing_of(rows: {Row}, blamed: integer): todos.Listing
  local out: mut {todos.Todo} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = row.todo
  end
  return { todos = out, blamed = blamed }
end

--- Every TODO in the tree staged into `db`, blamed where git can,
--- in file and line order, and how many files had to be blamed. `run_git`,
--- where given, runs every git call in the system's place (a test's
--- recorded output); the tree must still lie in a repository.
function todos.list(db: Database, root: string,
                    run_git?: function(root: string, args: {string}): string?
): todos.Listing?, string
  local head = head_of(root, run_git)
  local carried, carry_trouble = carry_forward(db, root, head, run_git)
  if not carried then
    return nil, carry_trouble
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

--- Every TODO `db` holds, as [`todos.list`] returns, but writing
--- nothing: a TODO not yet blamed for `HEAD` is listed with no commit,
--- and none is blamed. What `todos` lists from a working database
--- another run holds the write lock of.
local function read(db: Database, root: string): todos.Listing?, string
  local rows, trouble = rows_of(db, head_of(root, nil))
  if rows == nil then
    return nil, trouble
  end
  return listing_of(rows, 0), ""
end

--- Every near miss `db` holds, in file order, but a bare `TODO` in Markdown,
--- where a `#` or `*` line is a heading or a list item rather than a
--- comment. Read apart here, since a row is the bytes' alone and says
--- nothing of the file's name.
local function misses_of(db: Database): {Miss}?, string
  local answered, answer_why = db:map(
    "SELECT f.path, m.line, m.spelling FROM " ..
      "(SELECT path, sha256 FROM files UNION SELECT path, sha256 FROM tool " ..
      "UNION SELECT path, sha256 FROM scanned) f " ..
      "JOIN todo_misses m ON m.sha256 = f.sha256 ORDER BY f.path, m.line", {},
    function(row: Sqlite.Row): Miss
      return { file = row:text(1), line = row:integer(2), spelling = row:text(3) }
    end)
  if not answered then return nil, tostring(answer_why) end
  return answered, ""
end

--- Whether `miss` is one `todos` names: not a bare `TODO` in Markdown ([`misses_of`]).
local function shown_miss(miss: Miss): boolean
  return miss.spelling ~= "TODO" or miss.file:match("%.md$") == nil
end

--- What `todos` says of the near misses under `paths`, a line for each kind:
--- how many open with it, where the first is, and the spelling it is
--- indexed under. None where there are none.
local function misses_said(misses: {Miss}, paths: {string}): {string}
  local kinds: {string} = { "tag", "bare", "fixme" }
  local counted: mut {string:integer} = {}
  local first: mut {string:Miss} = {}
  local alike: mut {string:boolean} = {}
  for _, miss in ipairs(misses) do
    if narrow.holds(paths, miss.file) and shown_miss(miss) then
      local kind = if miss.spelling:sub(1, 5) == "TODO(" then "tag"
        elseif miss.spelling == "TODO" then "bare" else "fixme" end
      counted[kind] = (counted[kind] or 0) + 1
      local earlier = first[kind]
      if earlier == nil then
        first[kind] = miss
        alike[kind] = true
      elseif earlier.spelling ~= miss.spelling then
        alike[kind] = false
      end
    end
  end
  local lines: mut {string} = {}
  for _, kind in ipairs(kinds) do
    local count, miss = counted[kind], first[kind]
    if count ~= nil and miss ~= nil then
      local where = miss.file .. ":" .. tostring(miss.line)
      local shown = "`" .. miss.spelling .. "`"
      local spelled = "`TODO: ...`"
      if kind == "tag" then
        local tag = miss.spelling:match("^TODO%(([^)]*)%)") or ""
        if alike[kind] ~= true then tag = "<tag>" end
        spelled = "`TODO: " .. (if tag ~= "" then tag .. ": " else "" end) .. "...`"
      elseif kind == "bare" then
        shown = "`TODO` with no colon"
      end
      local opening = if count == 1 then plural.count(count, "comment") .. " opens with " .. shown .. " and is not indexed (" ..
          where .. ")"
        else plural.count(count, "comment") .. " open with " .. shown .. (if alike[kind] == true then "" else " or the like" end) ..
          " and are not indexed (" .. where .. " and " .. tostring(count - 1) .. " more)" end
      lines[#lines + 1] = opening .. ": write " .. spelled
    end
  end
  return lines
end

--- A time in seconds since the epoch as its UTC date, `YYYY-MM-DD`, or
--- `??????????` for one outside what Time's nanoseconds hold (a forged
--- commit date), rather than a date the product wrapped to.
function todos.date(seconds: integer): string
  if seconds < math.mininteger // Clock.seconds(1) + 1 or seconds > math.maxinteger // Clock.seconds(1) then
    return "??????????"
  end
  return Time.format_date(Clock.seconds(seconds))
end

--- One TODO as `todos` lists it: where, when, which commit, and what,
--- a link shown as its code span ([`link_text.unlinked`]). A line blamed on
--- the edge of a shallow history (`^`) is older than the date says, so its
--- date is `unknown`.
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

--- `query`'s words as an FTS5 query every one of them must match, each
--- quoted so it reads as a literal rather than as FTS5 syntax -- as
--- `cosmic docs` searches.
local function quoted_words(query: string): string
  local words: mut {string} = {}
  for word in query:gmatch("[%w_]+") do
    words[#words + 1] = '"' .. word .. '"'
  end
  return table.concat(words, " ")
end

--- The TODOs whose text matches `query`, as the rank of each by `id`,
--- best first from 1. The query is FTS5's own syntax -- a "phrase",
--- OR, a prefix* -- when it parses as that, and its words, each quoted
--- and every one required, when it does not (as [`cosmic.sys`] does not).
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

--- The command line's words split into paths and words to search the
--- TODOs for. A word is a path when it names one that can be looked at,
--- absolutely or relative to `root` (the working directory `run`
--- resolves). Paths narrow the listing as [`build.narrow`] reads them for
--- every verb; `.` names the whole tree, so it narrows nothing.
function todos.arguments(root: string, argv: {string}): todos.Arguments
  local named: mut {string} = {}
  local written: mut {string} = {}
  local words: mut {string} = {}
  for _, word in ipairs(argv) do
    -- A path when it names one, and words to search for when not, as
    -- `cosmic docs` takes a symbol first and words after.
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

--- Where the tree keeps the git output its tests replay: recordings that
--- hold `TODO:` lines of their own, which are not the tree's.
local FIXTURES <const> = "testdata/todos_git/"

--- Whether `file` is one of the recorded git outputs ([`FIXTURES`]).
local function fixture(file: string): boolean
  return file:sub(1, #FIXTURES) == FIXTURES
end

--- The index `cosmic todos` reads: stages the tree as a build does (or
--- reads what is committed, where another run holds the working
--- database), blames the files that moved, and searches for `query`
--- when it is not empty. Returns nil and the exit status when it
--- cannot, having said why.
--- @param root the tree
--- @param query the words to search the TODOs' text for, "" for none
--- @param seen how a test has the check see the running tool ([`reboot.Seen`])
function todos.index(root: string, query: string, seen?: reboot.Seen): (todos.Indexed) | (nil, integer)
  local standing, standing_trouble = reboot.standing(root, seen)
  if standing == nil then
    log:complain("todos: " .. standing_trouble)
    return nil, 1
  end
  -- Made again where it is of another schema and no run holds it, as a
  -- build makes it; where the check above went on without holding the
  -- tool to the tree, this tool's code may be older than the tree's, so
  -- it stages nothing and reads what is there, where this tool's code
  -- staged it ([`work.other_code`]).
  local handle: work.Handle? = nil
  local other: string? = nil
  if not reboot.unchecked(root) then
    local opening, open_trouble = work.try_open_remaking(root)
    if opening == nil then
      log:complain("todos: " .. open_trouble)
      return nil, 1
    end
    handle, other = opening.handle, opening.other_schema
  end
  local db: Database
  if handle ~= nil then
    -- TODO: blame outside the write transaction. A free database is
    -- staged and blamed, one git run per file, under its write lock, so
    -- a `cosmic test` started meanwhile waits for this `todos`. It waits
    -- on [`todos.list`] split in two: a read of the rows and their blame
    -- by git with no transaction held, then one short write of what git
    -- said, made again where the rows moved meanwhile.
    local staged, stage_trouble = work.stage(handle, standing)
    if staged == nil then
      local _, _ = work.abort(handle)
      log:complain("todos: " .. stage_trouble)
      return nil, 1
    end
    db = handle.db
  else
    local working = build_paths.resolve(root).working
    local readable: Sqlite.Handle? = nil
    if other == nil then
      if not reboot.unchecked(root) then work.tell_busy("todos", working) end
      local opened, read_trouble = Sqlite.open(working)
      if opened == nil then
        log:complain("todos: " .. working .. ": " .. tostring(read_trouble))
        return nil, 1
      end
      local found, schema_trouble = work.other_schema(opened)
      if found == nil and schema_trouble ~= "" then
        local _, _ = opened:close()
        log:complain("todos: " .. schema_trouble)
        return nil, 1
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
      log:complain("todos: no TODOs listed, the working database being another tool's")
      return nil, 1
    end
    -- Rows this process did not stage: another code's it reads none of.
    local staged_by, staged_by_trouble = work.other_code(readable)
    if staged_by == nil and staged_by_trouble ~= "" then
      local _, _ = readable:close()
      log:complain("todos: " .. staged_by_trouble)
      return nil, 1
    end
    if staged_by ~= nil then
      local _, _ = readable:close()
      work.tell_other_code("todos", working, staged_by, root)
      log:complain("todos: no TODOs listed, the working database being staged by another tool's code")
      return nil, 1
    end
    -- A file whose tables are not this tool's, though its stamps say so, is read no more than another tool's is.
    local typed, typed_trouble = Sqlite.hold(readable, work_schema.Database)
    if typed == nil then
      local _, _ = readable:close()
      if typed_trouble.code ~= nil then
        log:complain("todos: " .. tostring(typed_trouble))
        return nil, 1
      end
      work.tell_other_schema("todos", working, "of another shape", root)
      log:complain("todos: no TODOs listed, the working database being another tool's")
      return nil, 1
    end
    db = typed
  end
  -- Each step's trouble ends the run with `db` let go: a handle's, as a
  -- build abandons it; a read's, closed.
  local function failed(trouble: string): integer
    if handle ~= nil then
      local _, _ = work.abort(handle)
    else
      local _, _ = db:close()
    end
    log:complain("todos: " .. trouble)
    return 1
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
      return nil, 1
    end
  else
    local _, _ = db:close()
  end
  return { all = all, blamed = blamed, misses = misses, ranks = ranks }
end

--- The TODOs of `all` as sources for [`Code.rows`]. Where several in a file
--- read alike, each is given the line after it, which tells them apart: the file is
--- read under `root` for that.
local function sources_of(root: string, all: {todos.Todo}): {Code.Source}
  local total: mut {string: integer} = {}
  for _, each in ipairs(all) do
    local key = Code.key(each.file, each.text)
    total[key] = (total[key] or 0) + 1
  end
  local spans: mut {string: mut {todos.Todo}} = {}
  for _, each in ipairs(all) do
    if (total[Code.key(each.file, each.text)] or 1) > 1 then
      if spans[each.file] == nil then spans[each.file] = {} end
      table.insert(assert(spans[each.file], "just made"), each)
    end
  end
  local after_of: mut {string: string} = {}
  for file, those in pairs(spans) do
    local text, _ = Fs.read(root .. "/" .. file)
    if text ~= nil then
      local lines: mut {string} = {}
      for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        lines[#lines + 1] = line
      end
      local inside: mut {integer: boolean} = {}
      for _, each in ipairs(all) do
        if each.file == file then
          for at = each.line, each.last do
            inside[at] = true
          end
        end
      end
      for _, each in ipairs(those) do
        local at = each.last + 1
        while at <= #lines and (inside[at] == true or assert(lines[at]):match("^%s*$") ~= nil) do
          at = at + 1
        end
        after_of[each.file .. ":" .. tostring(each.line)] = lines[at] or ""
      end
    end
  end
  local found: mut {Code.Source} = {}
  for _, each in ipairs(all) do
    local date, commit = "", ""
    if each.commit ~= "" then
      -- A line blamed on a shallow history's edge has no date known.
      if not each.boundary then date = todos.date(each.author_time) end
      commit = (if each.boundary then "^" else "" end) .. each.commit:sub(1, 8)
    end
    found[#found + 1] = { path = each.file, line = each.line, text = each.text, date = date, commit = commit,
      after = after_of[each.file .. ":" .. tostring(each.line)] }
  end
  return found
end

--- The overlay folder `argv` names (`--overlay DIR` or `--overlay=DIR`, anywhere), or else `$TODO_DIR`,
--- and `argv` without it. An empty `--overlay ""` or `$TODO_DIR` turns the overlay off.
--- @param argv the command line
--- @return the folder ("" for none), or nil where nothing names one
--- @return the command line with the option taken out
local function overlay_of(argv: {string}): string?, {string}
  local kept: mut {string} = {}
  local folder: string? = nil
  local slot = 1
  while argv[slot] ~= nil do
    local word = argv[slot]
    if word == "--overlay" and argv[slot + 1] ~= nil then
      folder = argv[slot + 1]
      slot = slot + 1
    elseif word:sub(1, 10) == "--overlay=" then
      folder = word:sub(11)
    else
      kept[#kept + 1] = word
    end
    slot = slot + 1
  end
  if folder == nil then folder = Env.get("TODO_DIR") end
  return folder, kept
end

--- `cosmic todos [--oldest] [path...]`: stages the tree as a build
--- does, which indexes its TODOs, blames the ones not yet blamed, and
--- lists them one per line, in file order or, with `--oldest`, oldest
--- commit first, then its summary on stderr. Where another run holds
--- the working database's write lock, or the check of the tool went on
--- unchecked ([`reboot.unchecked`]), it lists what is committed there
--- (`read`), staging nothing and waiting for none.
--- @param argv the command line, re-entered if this binary embeds a
---   stale copy of [`build.todos`] itself -- see [`build.reboot.stale_exit`]
--- @param at the tree, the working directory by default
--- @param seen how a test has the check see the running tool ([`reboot.Seen`])
function todos.run(argv: {string}, at?: string, seen?: reboot.Seen): integer
  local started = Clock.monotonic_ns()
  local found_root, root_trouble = Fs.absolute(at or ".")
  if found_root == nil then
    log:complain("todos: " .. tostring(root_trouble))
    return 1
  end
  local root: string = found_root
  local overlay, rest = overlay_of(argv)
  local verb = rest[2]
  if verb == nil then
    log:complain("todos: give a command (list, items, code, add, search, show, ...); usage: cosmic todos " ..
        tostring(Verb.usage))
    return 2
  end
  if verb:sub(1, 1) == "-" then
    log:complain("todos: no such option: " .. verb .. "; usage: cosmic todos " .. tostring(Verb.usage))
    return 2
  end
  if verb ~= "list" then
    local given: mut {string} = { verb }
    if overlay ~= nil and verb ~= "areas" and verb ~= "help" and verb ~= "docs" then -- "" turns the overlay off, even against $TODO_DIR
      given[#given + 1] = "--overlay"
      given[#given + 1] = overlay
    end
    for index = 3, #rest do
      given[#given + 1] = rest[index]
    end
    return Items(given, function(): ({Code.Row}) | (nil, string)
      local indexed, exit = todos.index(root, "", seen)
      if indexed == nil then
        return nil, "reading the tree's TODOs failed (exit " .. tostring(exit) .. ")"
      end
      return Code.rows(sources_of(root, indexed.all))
    end)
  end
  -- TODO: list TODOs when only the core is stale, since nothing here
  -- runs it: after a C edit build.reboot's guard boots before any verb
  -- goes on (or refuses, under COSMIC_AUTO_BOOT=0). A read-only verb
  -- could go on once the Teal side is fresh, which build.reboot's
  -- state_of would have to tell apart from both.
  local code = reboot.stale_exit(argv, true, root, seen)
  if code ~= nil then
    return code
  end
  local listing: mut {string} = { rest[1] or "todos" }
  for index = 3, #rest do
    listing[#listing + 1] = rest[index]
  end
  local list_spec: {string: boolean | Flags.Option} = { ["--oldest"] = { about = "list the oldest first, even when searching" } }
  local parsed, parse_trouble = Flags.parse(listing, 2, list_spec)
  if parsed == nil then
    log:complain("todos: " .. parse_trouble .. "; usage: cosmic todos " .. tostring(Verb.usage))
    return 2
  end
  local oldest = parsed.set["--oldest"] == true
  local arguments = todos.arguments(root, parsed.words)
  local paths, words = arguments.paths, arguments.words
  local query = table.concat(words, " ")

  local indexed, exit = todos.index(root, query, seen)
  if indexed == nil then
    return exit
  end
  local all, blamed, misses, ranks = indexed.all, indexed.blamed, indexed.misses, indexed.ranks

  local listed: mut {todos.Todo} = {}
  for _, todo in ipairs(all) do
    if narrow.holds(paths, todo.file) and (ranks == nil or ranks[todo.id] ~= nil) then
      listed[#listed + 1] = todo
    end
  end
  if ranks ~= nil and not oldest then
    -- Best match first; a TODO in several files with the same bytes
    -- shares one rank, so those keep file order among themselves.
    local order = ranks
    table.sort(listed, function(a: todos.Todo, b: todos.Todo): boolean
      if a.id ~= b.id then
        return assert(order[a.id], "a listed TODO was ranked") < assert(order[b.id], "a listed TODO was ranked")
      end
      return a.file < b.file
    end)
  end
  -- What the listing may lack: a comment spelled so it is not indexed, and a word read as a path that holds none.
  local notes: mut {string} = {}
  for _, said in ipairs(misses_said(misses, paths)) do
    notes[#notes + 1] = said
  end
  if #listed == 0 then
    for _, word in ipairs(arguments.named) do
      if word:match("^[%w_]+$") ~= nil then
        notes[#notes + 1] = "'" .. word .. "' was read as a path, which holds no TODO: to search the TODOs for the word, " ..
          "write `" .. word .. ":`, or `^" .. word .. "` for those that open with it"
      end
    end
  end
  local noted = ""
  for _, note in ipairs(notes) do
    noted = noted .. "; " .. note
  end
  local undated = 0
  for _, todo in ipairs(listed) do
    if todo.boundary then undated = undated + 1 end
  end
  if undated > 0 then
    noted = noted .. "; " .. plural.count(undated, "TODO") .. " blamed on a shallow clone's edge (^) have no known date: " ..
      "`git fetch --unshallow` dates them"
  end
  if ranks ~= nil and #listed == 0 and not (overlay ~= nil and overlay ~= "" and #paths == 0) then
    local _, _ = logger.summary("todos", "no TODO matches '" .. query .. "', " ..
        clock.took(started) .. noted)
    return 1
  end
  if oldest then
    -- Unblamed rows last: a TODO not committed yet is the newest there is.
    table.sort(listed, function(a: todos.Todo, b: todos.Todo): boolean
      local a_known, b_known = a.commit ~= "" and not a.boundary, b.commit ~= "" and not b.boundary
      if a_known ~= b_known then
        return a_known
      end
      if a.author_time ~= b.author_time then
        return a.author_time < b.author_time
      end
      if a.file ~= b.file then
        return a.file < b.file
      end
      return a.line < b.line
    end)
  end
  local files: mut {string:boolean} = {}
  local file_count = 0
  for _, todo in ipairs(listed) do
    log:say(todos.render(todo))
    if files[todo.file] ~= true then
      files[todo.file] = true
      file_count = file_count + 1
    end
  end
  local _, _ = logger.summary("todos", plural.count(#listed, "todo") .. " in " .. plural.count(file_count, "file") ..
      ", " .. plural.count(blamed, "file") .. " blamed, " .. clock.took(started) .. noted)
  if overlay ~= nil and overlay ~= "" and #paths == 0 then
    -- The overlay's items follow the TODOs: those that match the words, or all the open ones.
    local shown: mut {string} = (if #words > 0 then { "search", "--no-code" } else { "items" } end)
    shown[#shown + 1] = "--overlay"
    shown[#shown + 1] = overlay
    for _, word in ipairs(words) do
      shown[#shown + 1] = word
    end
    return Items(shown)
  end
  return 0
end

--- The slot of the command word in `argv` (`cosmic todos [--overlay DIR] <command> ...`): from it on, the
--- words are the command's own, so `cosmic todos promote --help` is `promote`'s help, which
--- [`build.todo_items_cli`] prints, rather than the verb's. nil for `list`, which the verb's help
--- describes, and for a line that names no command.
--- @param argv the command line, the verb first
local function command_slot(argv: {string}): integer?
  local slot = 2
  while argv[slot] ~= nil do
    local word = argv[slot]
    if word == "--overlay" then
      slot = slot + 2
    elseif word:sub(1, 10) == "--overlay=" then
      slot = slot + 1
    else
      if word == "list" or word:sub(1, 1) == "-" then return nil end
      return slot
    end
  end
  return nil
end

--- The `todos` verb as [`cmd/cosmic/verb_list.tl`] lists it.
todos.spec = {
  name = "todos",
  summarizes_failure = true,
  guide = "none: lists the tree's TODO comments for its maintainers, described by `cosmic help todos`",
  tests = { "cmd.cosmic.todos_test", "build.todos_git_test" },
  run = function(argv: {string}): integer return todos.run(argv) end,
  program_slot = command_slot,
  bare = false,
  reads = true,
  recheck_on_refusal = false,
  own_line = true,
  takes = "the files or directories to act on",
}

return todos
