local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Todos = require("internal.build.todo_items")

--- Nothing beyond its closure: the tests write only to their own temp folders.
Test.policy{}

local function a_db(): (Sqlite.Handle, string)
  local dir = assert(Fs.mkdtemp("ideas-test-"))
  return assert(Todos.open(dir)), dir
end

local function an_entry(title: string, idea: string): Todos.Draft
  return { kind = "idea", title = title, area = "agent", source_thread = "test", what = idea,
    why = "it saves the agent a turn", cost = "", evidence = "", fix = "", check_how = "run cosmic test and see it pass", notes = "" }
end

local function todo_of(draft: Todos.Draft): Todos.Todo
  return { kind = draft.kind, title = draft.title, area = draft.area, source_thread = draft.source_thread,
    what = draft.what, why = draft.why, cost = draft.cost, evidence = draft.evidence, fix = draft.fix,
    notes = draft.notes, created_at = Todos.now(), picked_at = nil, picked_by = nil, done_at = nil,
    done_ref = nil, dropped_at = nil, dropped_why = nil, verified_at = nil, verified_as = nil, verified_evidence = nil, check_how = "",
    group_name = "", impact = 0, effort = "", triage_note = "", triaged_at = nil, part_of = "", blocked_by = "" }
end

local function stamped(db: Sqlite.Handle, dir: string, title: string, which: string, by: string?): integer
  local count, why = Todos.stamp(db, dir, title, which, by)
  assert(count ~= nil, tostring(why))
  return count
end

local function test_problems_teach()
  local entry: Todos.Draft = { kind = "idea", title = "sort", area = "nope", source_thread = "test", what = "short",
    why = "Cost: a lot", cost = "", evidence = "", fix = "", check_how = "", notes = "" }
  local text = table.concat(Todos.problems(todo_of(entry)), "\n")
  assert(text:find("is not an area", 1, true) ~= nil, text)
  assert(text:find("kebab", 1, true) ~= nil, text)
  assert(text:find("20 to 400", 1, true) ~= nil, text)
  assert(text:find("put it in --cost", 1, true) ~= nil, text)
end

local function test_an_empty_add_says_every_problem_in_one_run()
  local entry: Todos.Draft = { kind = "friction", title = "", area = "", source_thread = "", what = "",
    why = "", cost = "", evidence = "", fix = "", check_how = "", notes = "" }
  local todo = todo_of(entry)
  local lines: mut {string} = {}
  for _, line in ipairs(Todos.problems(todo)) do
    table.insert(lines, line)
  end
  for _, line in ipairs(Todos.new_problems(todo)) do
    table.insert(lines, line)
  end
  local text = table.concat(lines, "\n")
  for _, flag in ipairs({ "--area is required; use one of: agent", "--title", "<area>-", "--source", "--what",
      "--evidence", "--cost", "--fix", "--check" }) do
    assert(text:find(flag, 1, true) ~= nil, flag .. " missing from:\n" .. text)
  end
  -- With the area known, the title rule names it.
  local known = todo_of({ kind = "idea", title = "Sort", area = "json", source_thread = "t", what = "",
    why = "", cost = "", evidence = "", fix = "", check_how = "", notes = "" })
  local said = table.concat(Todos.problems(known), "\n")
  assert(said:find("like json-sort-lines", 1, true) ~= nil, said)
end

local function test_add_refuses_a_repeat_unless_distinct()
  local db, dir = a_db()
  local first = assert(Todos.add(db, dir, an_entry("agent-sort-lines", "Add a Host function that sorts lines of text."), nil))
  assert(first.id ~= nil)
  local again = assert(Todos.add(db, dir, an_entry("agent-sort-text-lines", "Add a Host function that sorts the lines of some text."), nil))
  assert(again.id == nil and #again.similar == 1, "a repeat is refused with what it repeats")
  local forced = assert(Todos.add(db, dir, an_entry("agent-sort-text-lines", "Add a Host function that sorts the lines of some text."),
    "this one sorts by a key"))
  assert(forced.id ~= nil)
  local found = assert(Todos.find(db, "agent-sort-text-lines"))
  assert(found[1]!.notes:find("this one sorts by a key", 1, true) ~= nil)
  local other = assert(Todos.add(db, dir, an_entry("agent-held-pdeathsig", "Hold the agent's children with PDEATHSIG so none are orphaned."), nil))
  assert(other.id ~= nil, "an unrelated idea is logged")
  assert(db:close())
  assert(Fs.remove_tree(dir))
end

local function test_state_is_stamps()
  local db, dir = a_db()
  assert(assert(Todos.add(db, dir, an_entry("agent-one", "A first idea that is long enough."), nil)).id ~= nil)
  local idea = assert(Todos.find(db, "agent-one"))[1]
  assert(Todos.state(idea!) == "open" and idea!.picked_at == nil)
  assert(stamped(db, dir, "agent-one", "picked", "thread x") == 1)
  assert(stamped(db, dir, "agent-one", "picked", "thread y") == 0, "a stamp is set once")
  assert(Todos.state(assert(Todos.find(db, "agent-one"))[1]!) == "picked")
  assert(stamped(db, dir, "agent-one", "done", nil) == 1)
  assert(#assert(Todos.list(db, "all", "done", nil)) == 1 and #assert(Todos.list(db, "all", "open", nil)) == 0)
  assert(db:close())
  assert(Fs.remove_tree(dir))
end

local function test_files_are_the_source()
  local db, dir = a_db()
  assert(assert(Todos.add(db, dir, an_entry("agent-kept", "An idea that must survive a reload."), nil)).id ~= nil)
  assert(stamped(db, dir, "agent-kept", "picked", "thread x") == 1)
  assert(db:close())
  local again = assert(Todos.open(dir))
  local found = assert(Todos.find(again, "agent-kept"))[1]!
  assert(found.picked_by == "thread x" and found.done_at == nil, "stamps come back from the file")
  assert(Todos.state(found) == "picked")
  assert(again:close())
  assert(Fs.remove_tree(dir))
end

local function test_edit_changes_a_field_and_checks_it()
  local db, dir = a_db()
  assert(assert(Todos.add(db, dir, an_entry("agent-editable", "An idea whose why gets rewritten later."), nil)).id ~= nil)
  local refused = assert(Todos.edit(db, dir, "agent-editable", { why = "Cost: x" }))
  assert(#refused.problems > 0 and refused.changed == 0, "a bad edit is refused")
  local edited = assert(Todos.edit(db, dir, "agent-editable", { why = "a better reason than before" }))
  assert(edited.changed == 1)
  assert(assert(Todos.edit(db, dir, "agent-nothing", { why = "a reason long enough" })).changed == 0)
  assert(db:close())
  local again = assert(Todos.open(dir))
  assert(assert(Todos.find(again, "agent-editable"))[1]!.why == "a better reason than before", "the file holds the edit")
  assert(again:close())
  assert(Fs.remove_tree(dir))
end

local function test_new_items_need_a_check_and_not_a_one_off()
  local db, dir = a_db()
  local base = an_entry("agent-no-check", "An idea with no way to tell it is fixed.")
  local bare: Todos.Draft = { kind = base.kind, title = base.title, area = base.area, source_thread = base.source_thread,
    what = base.what, why = base.why, cost = "", evidence = "", fix = "", check_how = "", notes = "" }
  local refused = assert(Todos.add(db, dir, bare, nil))
  assert(#refused.problems == 1 and refused.problems[1]!:find("--check", 1, true) ~= nil, "a missing check is refused")
  local once: Todos.Draft = { kind = "friction", title = "ci-one-off", area = "ci", source_thread = "test",
    what = "A one-off timeout on one run of the queue.", why = "", cost = "5 min lost",
    evidence = "2026-11-26, run 1234567", fix = "retry the job automatically", check_how = "ci.yml retries the job",
    notes = "" }
  local text = table.concat(assert(Todos.add(db, dir, once, nil)).problems, "\n")
  assert(text:find("one-off", 1, true) ~= nil and text:find("todos seen", 1, true) ~= nil, text)
  assert(db:close())
  assert(Fs.remove_tree(dir))
end

local function test_verify_records_a_verdict_in_the_file()
  local db, dir = a_db()
  assert(assert(Todos.add(db, dir, an_entry("agent-verified", "An idea that a check of the code will settle."), nil)).id ~= nil)
  local bad, _ = Todos.verify(db, dir, "agent-verified", "maybe", "cosmic/x.tl:1 says so")
  assert(bad == nil, "an unknown verdict is refused")
  assert(assert(Todos.verify(db, dir, "agent-verified", "fixed", "cosmic/x.tl:1 does it")) == 1)
  assert(assert(Todos.verify(db, dir, "agent-nothing", "fixed", "cosmic/x.tl:1 does it")) == 0)
  assert(db:close())
  local again = assert(Todos.open(dir))
  local found = assert(Todos.find(again, "agent-verified"))[1]!
  assert(found.verified_as == "fixed" and found.verified_at ~= nil and found.done_at == nil, "a verdict is not a done stamp")
  assert(again:close())
  assert(Fs.remove_tree(dir))
end

local function test_open_reads_through_the_cache_and_sees_every_change()
  local db, dir = a_db()
  local added, why = Todos.add(db, dir, an_entry("agent-cache-one", "Open reads a settled item from the cache."), nil)
  assert(added ~= nil, tostring(why))
  assert(db:close())
  local path = Todos.items(dir) .. "/agent-cache-one.json"
  -- A fresh file is read every time and kept out of the cache.
  assert(assert(Todos.open(dir)):close())
  local young = assert(Fs.read(Todos.cache(dir)))
  assert(young:find("agent-cache-one", 1, true) == nil, young)
  -- A settled file is cached, and then served from the cache.
  assert(Fs.set_mtime(path, Clock.now_ns() // 1000000000 - 600, 5))
  assert(assert(Todos.open(dir)):close())
  assert(assert(Fs.read(Todos.cache(dir))):find("agent-cache-one", 1, true) ~= nil)
  local body = assert(Fs.read(path))
  local cached = assert(Fs.read(Todos.cache(dir)))
  assert(Fs.write(Todos.cache(dir), (cached:gsub("Open reads a settled", "Open reads a CACHED"))))
  local again = assert(Todos.open(dir))
  local found = assert(Todos.find(again, "agent-cache-one"))
  assert(found[1]!.what:find("CACHED", 1, true) ~= nil, found[1]!.what)
  assert(again:close())
  -- A change to the file (a new size or time) is read, not the cache.
  assert(Fs.write(path, (body:gsub("Open reads a settled", "Open reads an edited"))))
  assert(Fs.set_mtime(path, Clock.now_ns() // 1000000000 - 500, 7))
  local edited = assert(Todos.open(dir))
  local now = assert(Todos.find(edited, "agent-cache-one"))
  assert(now[1]!.what:find("edited", 1, true) ~= nil, now[1]!.what)
  assert(edited:close())
  -- A removed file leaves the cache; a broken cache is ignored.
  assert(Fs.remove(path))
  assert(Fs.write(Todos.cache(dir), "{not json"))
  local empty = assert(Todos.open(dir))
  assert(#assert(Todos.find(empty, "agent-cache-one")) == 0)
  assert(empty:close())
end

local function test_a_cache_among_the_items_is_no_item_and_the_items_folder_is_no_log()
  local db, dir = a_db()
  assert(assert(Todos.add(db, dir, an_entry("agent-kept", "An idea beside a stray cache file."), nil)).id ~= nil)
  assert(db:close())
  assert(Fs.write(Todos.items(dir) .. "/items.cache.json", "{\"files\": {}, \"version\": 1}\n"))
  local again = assert(Todos.open(dir))
  assert(#assert(Todos.list(again, "all", "all", nil)) == 1)
  assert(again:close())
  -- What put it there: the folder of items given as the log's.
  local wrong, why = Todos.open(Todos.items(dir))
  assert(wrong == nil and tostring(why):find("give " .. assert(Fs.absolute(dir)), 1, true) ~= nil, tostring(why))
end

--- A change writes the whole item, so it reads the file again first and keeps what another run wrote since it opened.
local function test_a_change_keeps_what_another_run_wrote()
  local changes: {string: function(Sqlite.Handle, string, string): (integer) | (nil, Failure)} = {
    triage = function(db: Sqlite.Handle, dir: string, title: string): (integer) | (nil, Failure)
      return Todos.triage(db, dir, title, { part_of = "g-one" })
    end,
    verify = function(db: Sqlite.Handle, dir: string, title: string): (integer) | (nil, Failure)
      return Todos.verify(db, dir, title, "open", "cosmic/x.tl:1 shows it")
    end,
    seen = function(db: Sqlite.Handle, dir: string, title: string): (integer) | (nil, Failure)
      return Todos.seen(db, dir, title, "today, in another thread")
    end,
    relink = function(db: Sqlite.Handle, dir: string, title: string): (integer) | (nil, Failure)
      return Todos.relink(db, dir, title, "build/x.tl#1", "internal/build/x.tl#2")
    end,
    done = function(db: Sqlite.Handle, dir: string, title: string): (integer) | (nil, Failure)
      return Todos.stamp(db, dir, title, "done", "#1")
    end,
    unblock = function(db: Sqlite.Handle, dir: string, title: string): (integer) | (nil, Failure)
      return Todos.unblock(db, dir, title)
    end,
    edit = function(db: Sqlite.Handle, dir: string, title: string): (integer) | (nil, Failure)
      local edited, why = Todos.edit(db, dir, title, { why = "a better reason than before" })
      if edited == nil then return nil, why end
      return edited.changed
    end,
  }
  for name, change in pairs(changes) do
    local db, dir = a_db()
    local base = an_entry("agent-shared", "An idea that two runs change at once.")
    assert(assert(Todos.add(db, dir, { kind = base.kind, title = base.title, area = base.area, source_thread = "t",
      what = base.what, why = base.why, cost = "", evidence = "", fix = "", check_how = base.check_how, notes = "",
      code_ref = "build/x.tl#1" }, nil)).id ~= nil)
    assert(assert(Todos.triage(db, dir, "agent-shared", { blocked_by = "#9" })) == 1)
    local other = assert(Todos.open(dir))
    assert(stamped(other, dir, "agent-shared", "picked", "thread x") == 1)
    assert(other:close())
    assert(assert(change(db, dir, "agent-shared")) == 1, name)
    -- Two threads cannot both pick it.
    assert(stamped(db, dir, "agent-shared", "picked", "thread y") == 0, name)
    assert(db:close())
    local again = assert(Todos.open(dir))
    assert(assert(Todos.find(again, "agent-shared"))[1]!.picked_by == "thread x", name)
    assert(again:close())
  end
end

--- An item that another run logged or closed since is not written over by this one.
local function test_a_change_sees_what_another_run_logged_and_closed()
  local db, dir = a_db()
  assert(assert(Todos.add(db, dir, an_entry("agent-let-go", "An idea that one run picks and another closes."), nil)).id ~= nil)
  assert(stamped(db, dir, "agent-let-go", "picked", "thread x") == 1)
  local other = assert(Todos.open(dir))
  assert(assert(Todos.add(other, dir, an_entry("agent-raced", "Hold children with a signal at their parent's end."), nil)).id ~= nil)
  local late = assert(Todos.add(db, dir, an_entry("agent-raced", "Sort lines of text before they are shown."), nil))
  assert(late.id == nil and late.problems[1]!:find("exists", 1, true) ~= nil)
  assert(assert(Fs.read(Todos.items(dir) .. "/agent-raced.json")):find("signal", 1, true) ~= nil)
  assert(stamped(other, dir, "agent-let-go", "done", "#1") == 1)
  assert(other:close())
  assert(assert(Todos.unpick(db, dir, "agent-let-go", "the thread has ended")) == 0)
  assert(assert(Fs.read(Todos.items(dir) .. "/agent-let-go.json")):find("done_at", 1, true) ~= nil)
  assert(db:close())
end

--- relink leaves an item that another run relinked or closed, and refuses a file that holds another item.
local function test_relink_leaves_what_another_run_changed()
  local db, dir = a_db()
  local base = an_entry("agent-moved", "An idea that tracks a TODO in a file.")
  assert(assert(Todos.add(db, dir, { kind = base.kind, title = base.title, area = base.area, source_thread = "t",
    what = base.what, why = base.why, cost = "", evidence = "", fix = "", check_how = base.check_how, notes = "",
    code_ref = "build/x.tl#1" }, nil)).id ~= nil)
  local other = assert(Todos.open(dir))
  assert(assert(Todos.relink(other, dir, "agent-moved", "build/x.tl#1", "build/x.tl#2")) == 1)
  assert(assert(Todos.relink(db, dir, "agent-moved", "build/x.tl#1", "build/x.tl#3")) == 0)
  assert(assert(Todos.find(db, "agent-moved"))[1]!.code_ref == "build/x.tl#2")
  assert(stamped(other, dir, "agent-moved", "dropped", "no use") == 1)
  assert(other:close())
  assert(assert(Todos.relink(db, dir, "agent-moved", "build/x.tl#2", "build/x.tl#3")) == 0)
  assert(assert(Todos.find(db, "agent-moved"))[1]!.code_ref == "build/x.tl#2")
  local path = Todos.items(dir) .. "/agent-moved.json"
  local renamed = assert(Fs.read(path)):gsub("agent%-moved", "agent-other")
  assert(Fs.write(path, renamed))
  local moved, why = Todos.relink(db, dir, "agent-moved", "build/x.tl#2", "build/x.tl#3")
  assert(moved == nil and tostring(why):find("it holds the item agent-other", 1, true) ~= nil, tostring(why))
  assert(db:close())
end

local function test_relink_moves_the_check_that_promote_wrote()
  local db, dir = a_db()
  local base = an_entry("agent-promoted", "An idea that tracks a TODO in a file.")
  local function log_as(title: string, what: string, check: string)
    assert(assert(Todos.add(db, dir, { kind = base.kind, title = title, area = base.area, source_thread = "t", what = what,
      why = base.why, cost = "", evidence = "", fix = "", check_how = check, notes = "", code_ref = "build/x.tl#1" }, "apart")).id ~= nil)
    assert(assert(Todos.relink(db, dir, title, "build/x.tl#1", "internal/build/x.tl#1")) == 1)
  end
  log_as("agent-promoted", base.what, Todos.promoted_check("build/x.tl"))
  log_as("agent-own-check", "Another idea with its own words for a check.", "build/x.tl prints one line")
  assert(assert(Todos.find(db, "agent-promoted"))[1]!.check_how == Todos.promoted_check("internal/build/x.tl"))
  assert(assert(Todos.find(db, "agent-own-check"))[1]!.check_how == "build/x.tl prints one line")
  assert(db:close())
end
