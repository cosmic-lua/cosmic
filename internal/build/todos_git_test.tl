--- `cosmic todos` over a repository's history: blame recorded at one
--- `HEAD` carries on to the next for every file the commits between them
--- leave alone. What git prints is recorded in testdata/todos_git
--- (testdata/todos_git/record.sh makes it again from the system's git),
--- and the test hands [`todos.list`] a stand-in that replays it, so none
--- starts a process. internal/build/todos_live_git_test.tl runs the system's git
--- itself, once, for what a recording cannot say: that git takes the
--- arguments the verb gives it.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local todos = require("internal.build.todos")
local work = require("internal.build.work")
local support = require("internal.build.test_support_fixture")

Test.policy{ grants = { { path = "testdata/todos_git", letters = "r" } } }

local DATA <const> = "testdata/todos_git"

--- Lines joined into one file's text, so no line of this file opens
--- with a comment marker and is listed itself.
local function text(lines: {string}): string
  return table.concat(lines, "\n") .. "\n"
end

--- Which recorded step of a scenario the repository stands at, and
--- whether `.git-blame-ignore-revs` is there for blame to name.
local record Replay
  scenario: string
  mut step: string
  mut ignored: boolean
  -- The line ranges blame is asked for, as `first,last` words.
  mut ranges: string
end

--- A recorded file of the replay's step.
local function recorded(replay: Replay, name: string): string?
  local data, _ = Fs.read(DATA .. "/" .. replay.scenario .. "/" .. replay.step .. "/" .. name)
  return data
end

--- git's output for one call in `root`, from what was recorded at the
--- replay's step: a call the recording holds no output for, or one in
--- another shape than the verb's, fails the test, where git would
--- have said something the test cannot know.
local function answer(replay: Replay, root: string, args: {string}): string?
  local said = table.concat(args, " ")
  local head = assert(recorded(replay, "head"), "no head recorded: " .. said)
  local verb = args[1]
  if verb == "rev-parse" then
    assert(said == "rev-parse --verify -q HEAD", said)
    return head
  elseif verb == "merge-base" then
    assert(#args == 4 and args[2] == "--is-ancestor" and args[4] .. "\n" == head, said)
    local ancestors = assert(recorded(replay, "ancestors"))
    return if ("\n" .. ancestors):find("\n" .. support.nth(args, 3) .. "\n", 1, true) then "" else nil end
  elseif verb == "diff" then
    assert(#args == 7 and table.concat(args, " ", 1, 4) == "diff --name-only --no-renames --relative" and
        support.nth(args, 6) .. "\n" == head and args[7] == "--", said)
    return (assert(recorded(replay, "diff-" .. support.nth(args, 5)), "no diff recorded: " .. said))
  elseif verb == "rev-list" then
    -- Every recorded history is one line from its root, the last ancestor: the only edge, with no parents.
    assert(#args == 4 and table.concat(args, " ", 1, 3) == "rev-list --no-walk --parents", said)
    local ancestors = assert(recorded(replay, "ancestors"))
    local edge = support.nth(args, 4)
    assert(edge == ancestors:match("(%x+)\n?$"), said)
    return edge .. "\n"
  elseif verb == "blame" then
    local at = 3
    assert(args[2] == "--line-porcelain", said)
    if replay.ignored then
      assert(args[3] == "--ignore-revs-file" and args[4] == root .. "/.git-blame-ignore-revs", said)
      at = 5
    end
    local asked: mut {string} = {}
    while args[at] == "-L" do
      asked[#asked + 1] = support.nth(args, at + 1)
      at = at + 2
    end
    assert(table.concat(asked, " ") == replay.ranges and #args == at + 1 and args[at] == "--", said)
    return (assert(recorded(replay, support.nth(args, at + 1):gsub("/", "_") .. ".blame"), "no blame recorded: " .. said))
  end
  error("unexpected git call: " .. said)
end

--- A repository's marker in `root`, which is all the verb looks for
--- before it asks git, and a replay of `scenario` to ask.
local function replaying(root: string, scenario: string): Replay, function(string, {string}): string?
  assert(Fs.mkdirs(root .. "/.git"))
  local replay: Replay = { scenario = scenario, step = "1", ignored = false, ranges = "1,1" }
  return replay, function(at: string, args: {string}): string?
    return answer(replay, at, args)
  end
end

local function test_blame_carries_across_commits_that_leave_a_file_alone()
  local root = assert(Fs.mkdtemp("cosmic-todos-test-"))
  local replay, run_git = replaying(root, "carries")
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: first" })))
  assert(Fs.write(root .. "/b.tl", text({ "-- TODO: second" })))
  local handle = assert(work.open(root))
  local function listed(step: string): {todos.Todo}, integer
    replay.step = step
    assert(work.stage(handle, { own = false }))
    local listing = assert(todos.list(handle.db, root, run_git))
    return listing.todos, listing.blamed
  end
  local all, blamed = listed("1")
  assert(blamed == 2, "blamed " .. tostring(blamed))
  assert(support.nth(all, 1).commit ~= "" and support.nth(all, 1).summary == "one", support.nth(all, 1).summary)

  -- A commit that touches neither file blames neither again.
  assert(Fs.write(root .. "/c.tl", text({ "local c = 3" })))
  all, blamed = listed("2")
  assert(blamed == 0, "blamed " .. tostring(blamed))
  assert(support.nth(all, 2).summary == "one" and support.nth(all, 2).commit ~= "", support.nth(all, 2).summary)

  -- One that touches a file blames that file alone.
  assert(Fs.write(root .. "/b.tl", text({ "-- TODO: second, reworded" })))
  all, blamed = listed("3")
  assert(blamed == 1, "blamed " .. tostring(blamed))
  assert(support.nth(all, 1).summary == "one" and support.nth(all, 2).summary == "three", support.nth(all, 2).summary)

  -- A rewritten history may have dropped the commits a row names.
  all, blamed = listed("4")
  assert(blamed == 2, "blamed " .. tostring(blamed))
  assert(support.nth(all, 2).summary == "three again", support.nth(all, 2).summary)
  assert(work.close(handle))
  assert(Fs.remove_tree(root))
end

--- A commit the tree's `.git-blame-ignore-revs` lists is passed over: a
--- line it rewrote is blamed on the commit before it, once the file is
--- there, even for a file blamed at an earlier `HEAD`. A link in the
--- TODO is listed as its code span.
local function test_blame_passes_over_the_commits_the_tree_ignores()
  local root = assert(Fs.mkdtemp("cosmic-todos-test-"))
  local replay, run_git = replaying(root, "ignores")
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: see [`x`]" })))
  local handle = assert(work.open(root))
  local function listed(): {todos.Todo}
    assert(work.stage(handle, { own = false }))
    return assert(todos.list(handle.db, root, run_git)).todos
  end
  local all = listed()
  assert(support.nth(all, 1).summary == "sweep", support.nth(all, 1).summary)
  assert(todos.render(support.nth(all, 1)):find("see `x`$") ~= nil, todos.render(support.nth(all, 1)))
  replay.step = "2"
  replay.ignored = true
  assert(Fs.write(root .. "/.git-blame-ignore-revs", assert(recorded({ scenario = "ignores", step = "1",
    ignored = false, ranges = "1,1" }, "head"))))
  all = listed()
  assert(support.nth(all, 1).summary == "one" and support.nth(all, 1).commit ~= "", support.nth(all, 1).summary)
  assert(work.close(handle))
  assert(Fs.remove_tree(root))
end

--- Lists the tree at `dir` once, staged first, and closes it.
local function list_once(dir: string, run_git: function(string, {string}): string?): todos.Listing
  local handle = assert(work.open(dir))
  assert(work.stage(handle, { own = false }))
  local listing = assert(todos.list(handle.db, dir, run_git))
  assert(work.close(handle))
  return listing
end

--- A tree is blamed from the repository it sits in, as the verb looks for
--- one: a `.git` above the tree, not in it, and a worktree's checkout,
--- whose `.git` is a file.
local function test_a_tree_in_a_repository_below_its_root_or_in_a_worktree_is_blamed(tmp: string)
  local root = tmp .. "/repository"
  assert(Fs.mkdirs(root .. "/sub"))
  local replay, run_git = replaying(root, "placed")
  replay.step = "below"
  assert(Fs.write(root .. "/sub/a.tl", text({ "-- TODO: below the root" })))
  local below = list_once(root .. "/sub", run_git)
  assert(below.blamed == 1, "blamed " .. tostring(below.blamed))
  assert(#below.todos == 1 and below.todos[1].summary == "one", support.nth(below.todos, 1).summary)

  local checkout = tmp .. "/worktree"
  assert(Fs.mkdirs(checkout .. "/sub"))
  assert(Fs.write(checkout .. "/.git", "gitdir: " .. root .. "/.git/worktrees/worktree\n"))
  assert(assert(Fs.stat(checkout .. "/.git")).kind == "file", "a worktree's .git is a file")
  assert(Fs.write(checkout .. "/sub/a.tl", text({ "-- TODO: below the root" })))
  replay.step = "worktree"
  local listing = list_once(checkout, run_git)
  assert(listing.blamed == 1, "blamed " .. tostring(listing.blamed))
  assert(#listing.todos == 1 and listing.todos[1].summary == "one", support.nth(listing.todos, 1).summary)
end

--- A file's several TODOs are blamed in one call, a range to each, and
--- each is listed on the commit that wrote its line.
local function test_a_files_todos_are_blamed_in_one_call_by_line()
  local root = assert(Fs.mkdtemp("cosmic-todos-test-"))
  local replay, run_git = replaying(root, "pair")
  replay.ranges = "1,1 3,3"
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: first", "local x = 1", "-- TODO: third" })))
  local listing = list_once(root, run_git)
  assert(listing.blamed == 1, "blamed " .. tostring(listing.blamed))
  assert(#listing.todos == 2, #listing.todos)
  assert(listing.todos[1].summary == "one" and listing.todos[2].summary == "two",
    listing.todos[1].summary .. listing.todos[2].summary)
  assert(listing.todos[1].commit ~= listing.todos[2].commit)
  assert(Fs.remove_tree(root))
end

--- What `git blame --line-porcelain -L 1,1` prints for one line written
--- by `commit`, marked as an edge of history where `edge` says so.
local function porcelain(commit: string, summary: string, edge: boolean): string
  return commit .. " 1 1 1\nauthor t\nauthor-time 1767225660\nsummary " .. summary .. "\n" ..
    (if edge then "boundary\n" else "" end) .. "filename a.tl\n\t-- TODO: deep\n"
end

--- A line a shallow clone blames on the commit it stops at is blamed
--- again once that commit has parents (`git fetch --unshallow`), though
--- `HEAD` stays: the edge's blame is no blame. A root commit's stays.
local function test_a_line_blamed_on_a_shallow_edge_is_blamed_again_after_unshallow()
  local root = assert(Fs.mkdtemp("cosmic-todos-test-"))
  assert(Fs.mkdirs(root .. "/.git"))
  local head = ("a"):rep(40)
  local edge = ("e"):rep(40)
  local writer = ("c"):rep(40)
  local state: mut {string: string} = { roots = edge, blame = porcelain(edge, "edge", true) }
  local calls: mut {string} = {}
  local function run_git(_: string, args: {string}): string?
    local said = table.concat(args, " ")
    local verb = support.nth(args, 1)
    calls[#calls + 1] = verb
    if said == "rev-parse --verify -q HEAD" then return head .. "\n" end
    if verb == "rev-list" then
      if state["fail"] == "yes" then return nil end
      assert(#args == 4 and table.concat(args, " ", 1, 3) == "rev-list --no-walk --parents", said)
      local commit = support.nth(args, 4)
      return commit .. (if commit == state["roots"] then "" else " " .. ("0"):rep(39) .. "1" end) .. "\n"
    end
    if args[1] == "blame" then return state["blame"] end
    error("unexpected git call: " .. said)
  end
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: deep" })))
  local handle = assert(work.open(root))
  local function listed(): todos.Listing
    assert(work.stage(handle, { own = false }))
    return (assert(todos.list(handle.db, root, run_git)))
  end
  local first = listed()
  assert(first.blamed == 1 and support.nth(first.todos, 1).boundary, "the shallow clone blames the edge")
  -- Still shallow: the edge is still an edge, so nothing is blamed again.
  local still = listed()
  assert(still.blamed == 0 and support.nth(still.todos, 1).boundary, "blamed " .. tostring(still.blamed))
  -- Where git cannot say, the blame is kept.
  state["fail"] = "yes"
  assert(listed().blamed == 0)
  state["fail"] = "no"
  -- Unshallowed: the edge has parents now, and the line's writer is found.
  state["roots"] = ("f"):rep(40)
  state["blame"] = porcelain(writer, "wrote it", false)
  local deep = listed()
  assert(deep.blamed == 1, "blamed " .. tostring(deep.blamed))
  local row = support.nth(deep.todos, 1)
  assert(row.commit == writer and not row.boundary and row.summary == "wrote it", row.summary)
  -- A root commit is an edge for good: its line keeps its blame.
  state["roots"] = writer
  state["blame"] = porcelain(writer, "root", true)
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: deep", "" })))
  assert(listed().blamed == 1)
  local before = #calls
  local again = listed()
  assert(again.blamed == 0 and support.nth(again.todos, 1).boundary, "blamed " .. tostring(again.blamed))
  assert(calls[before + 2] == "rev-list" and calls[before + 3] == nil, table.concat(calls, " "))
  assert(work.close(handle))
  assert(Fs.remove_tree(root))
end
