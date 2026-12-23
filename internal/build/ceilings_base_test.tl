--- Tests of [`internal.build.ceilings_base`]: the markers of the tree are held to those of the files at the merge base, from the base CI
--- names or that the checkout finds, and a run that cannot name one fails in CI and is skipped (saying why) only where none can exist.
--- The checkout is a stand-in that answers from fields.
local CeilingsBase = require("internal.build.ceilings_base")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Markers = require("internal.build.markers")
local Test = require("cosmic.test")
local TextFixture = require("internal.build.text_fixture")

Test.policy{}

local BASE <const> = "0123456789abcdef0123456789abcdef01234567"

--- A checkout that answers from fields: what it holds, and how many times the files of the base were read.
local class Fake is CeilingsBase.Source
  --- Whether the tree is a git checkout.
  mut inside: boolean
  --- The merge base of HEAD and origin/main, or nil where there is none.
  mut base?: string
  --- Whether the checkout holds the base commit, and whether a fetch brings it.
  mut present: boolean
  mut arrives: boolean
  --- How many times it was fetched.
  mut fetched: integer
  --- Whether it is shallow, and whether the base is an ancestor of HEAD.
  mut cut: boolean
  mut descends: boolean
  --- The files of the base by path, or nil where they cannot be listed.
  mut files?: {string: string}
  --- How many times the files of the base were listed or read.
  mut reads: integer
  --- Whether it tells which files the tree holds as the base does, as a checkout does; where not, every file is read
  --- from the base.
  mut compares?: boolean
  --- The files of the base it was asked to read, the last time.
  mut asked?: {string}

  function checkout(self): boolean return self.inside end
  function merge_base(self, _a: string, _b: string): string? return self.base end
  function has(self, _base: string): boolean return self.present end
  function fetch(self, _base: string): string?
    self.fetched = self.fetched + 1
    if self.arrives then
      self.present = true
      return nil
    end
    return "the remote refused"
  end
  function shallow(self): boolean return self.cut end
  function ancestor(self, _base: string): boolean return self.descends end
  function paths(self, _base: string): {string: boolean}?
    self.reads = self.reads + 1
    local files = self.files
    if files == nil then return nil end
    local out: mut {string: boolean} = {}
    for path in pairs(files) do
      out[path] = true
    end
    return out
  end
  function blobs(self, _base: string, wanted: {string}): {string: string}?
    self.reads = self.reads + 1
    self.asked = wanted
    local files = self.files
    if files == nil then return nil end
    local out: mut {string: string} = {}
    for _, path in ipairs(wanted) do
      out[path] = files[path] or ""
    end
    return out
  end
  function same(self, _base: string, root: string, paths: {string}): {string: boolean}
    local out: mut {string: boolean} = {}
    local files = self.files
    if self.compares ~= true or files == nil then return out end
    for _, path in ipairs(paths) do
      local there, _ = Fs.read(root .. "/" .. path)
      if there ~= nil and there == files[path] then out[path] = true end
    end
    return out
  end
end

--- A checkout that is none: it holds nothing and fetches nothing.
local function nothing(): Fake
  return { inside = false, base = nil, present = false, arrives = false, fetched = 0, cut = true, descends = true,
    files = nil, reads = 0, compares = nil, asked = nil }
end

--- A shallow checkout that has the base commit, an ancestor of HEAD, and the files `files` (path to text) at it.
local function marked_base(files: {string: string}): Fake
  return { inside = true, base = nil, present = true, arrives = false, fetched = 0, cut = true, descends = true,
    files = files, reads = 0, compares = nil, asked = nil }
end

--- The tree at `tmp`.
local function tree_with(tmp: string): string
  assert(Fs.mkdirs(tmp .. "/internal/build"))
  return tmp
end

--- A branch push's environment in CI, with `extra` set.
local function ci(extra: {string:string}): {string:string}
  local env: mut {string:string} = { GITHUB_ACTIONS = "true", COSMIC_CI_EVENT = "push", GITHUB_REF = "refs/heads/feature" }
  for name, value in pairs(extra) do
    env[name] = value
  end
  return env
end

local has = TextFixture.holds

local KEY <const> = "-- checked:"

local function test_a_base_the_checkout_lacks_is_fetched_once_and_a_fetch_that_fails_fails_the_check(tmp: string)
  local root = tree_with(tmp)
  local checkout = nothing()
  local verdict = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), checkout)
  assert(#verdict.lines == 1 and has(verdict.lines[1], "is not in this checkout") and
      has(verdict.lines[1], "(the remote refused)"), table.concat(verdict.lines, "\n"))
  assert(checkout.fetched == 1, "fetched " .. tostring(checkout.fetched))
  -- a fetch that brings the base is the end of the matter
  local arriving = nothing()
  arriving.arrives = true
  local fine = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), arriving)
  assert(#fine.lines == 0 and arriving.fetched == 1, table.concat(fine.lines, "\n"))
end

local function test_a_base_that_is_not_an_ancestor_of_head_is_refused(tmp: string)
  local root = tree_with(tmp)
  local checkout = marked_base({})
  checkout.cut = false
  checkout.descends = false
  local verdict = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), checkout)
  assert(#verdict.lines == 1 and has(verdict.lines[1], "is not an ancestor of HEAD"), table.concat(verdict.lines, "\n"))
  -- a shallow checkout cannot tell, as a branch push's cannot, and is not refused for it
  checkout.cut = true
  local shallow = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), checkout)
  assert(#shallow.lines == 0, table.concat(shallow.lines, "\n"))
end

local function test_a_base_that_is_not_a_full_hash_fails(tmp: string)
  local root = tree_with(tmp)
  local short = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = "0" }), marked_base({}))
  assert(#short.lines == 1 and has(short.lines[1], "no full commit hash"), table.concat(short.lines, "\n"))
end

--- No other variable names the base of the markers, whatever else is set, and a run that names none fails closed.
local function test_no_other_variable_names_the_base_of_the_markers(tmp: string)
  local root = tree_with(tmp)
  local train = ci({ COSMIC_CI_EVENT = "pull_request", COSMIC_CI_BASE_SHA = BASE })
  local verdict = CeilingsBase.check(root, train, marked_base({}))
  assert(#verdict.lines == 1 and has(verdict.lines[1], "CI names no base (COSMIC_CEILINGS_BASE)"), table.concat(verdict.lines, "\n"))
  -- the base the workflow names for the markers is the one held to, whatever else is set
  local other = "1111111111111111111111111111111111111111"
  local named = ci({ COSMIC_CI_EVENT = "pull_request", COSMIC_CI_BASE_SHA = other, COSMIC_CEILINGS_BASE = BASE })
  local held = CeilingsBase.check(root, named, marked_base({}))
  assert(#held.lines == 0 and has(held.note, "0123456789ab"), table.concat(held.lines, "\n") .. held.note)
end

local function test_a_run_of_ci_that_holds_a_change_and_names_no_base_fails(tmp: string)
  local root = tree_with(tmp)
  for _, env in ipairs({
      ci({}),
      ci({ COSMIC_CI_EVENT = "pull_request" }),
      ci({ COSMIC_CI_BASE_SHA = "unknown" }),
      ci({ COSMIC_CI_EVENT = "workflow_dispatch" }),
  }) do
    local verdict = CeilingsBase.check(root, env, nothing())
    assert(#verdict.lines == 1 and has(verdict.lines[1], "so they are refused"), table.concat(verdict.lines, "\n"))
  end
end

local function test_the_runs_of_main_itself_are_skipped_saying_so(tmp: string)
  local root = tree_with(tmp)
  for _, env in ipairs({
      ci({ COSMIC_CI_EVENT = "schedule" }),
      ci({ COSMIC_CI_EVENT = "workflow_dispatch", GITHUB_REF = "refs/heads/main" }),
      ci({ GITHUB_REF = "refs/heads/main" }),
  }) do
    local verdict = CeilingsBase.check(root, env, nothing())
    assert(#verdict.lines == 0 and has(verdict.note, "run of main itself"), verdict.note)
  end
end

local function test_a_checkout_without_git_or_origin_main_is_skipped_saying_so_and_one_with_both_is_held(tmp: string)
  local root = tree_with(tmp)
  local held: CeilingsBase.Held = { ["internal/build/a.tl"] = { ["checked map_field"] = 1 } }
  local outside = CeilingsBase.check(root, {}, nothing(), held)
  assert(#outside.lines == 0 and has(outside.note, "no git checkout"), outside.note)
  local answers = marked_base({})
  local lonely = CeilingsBase.check(root, {}, answers, held)
  assert(#lonely.lines == 0 and has(lonely.note, "no merge base with origin/main"), lonely.note)
  answers.base = BASE
  local verdict = CeilingsBase.check(root, {}, answers, held)
  assert(#verdict.lines == 1 and has(verdict.lines[1], "1 of its markers hold checked map_field and no file held one at the merge base"),
    table.concat(verdict.lines, "\n"))
end

-- The markers: a file may hold no more of a stage's code than it did at the merge base. A marker in a fixture is written as
-- `KEY .. " ..."` so that this file holds none.

local function test_a_file_with_more_markers_of_a_code_than_the_base_is_refused(tmp: string)
  local root = tree_with(tmp)
  local base = marked_base({ ["internal/build/a.tl"] = "f() " .. KEY .. " map_field\ng()\n" })
  local held: CeilingsBase.Held = { ["internal/build/a.tl"] = { ["checked map_field"] = 2, ["checked any_use"] = 1 } }
  local verdict = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), base, held)
  assert(#verdict.lines == 2, table.concat(verdict.lines, "\n"))
  assert(has(verdict.lines[1], "internal/build/a.tl: 1 of its markers hold checked any_use and no file held one at the merge base"),
    verdict.lines[1])
  assert(has(verdict.lines[2], "2 of its markers hold checked map_field and the merge base held 1"), verdict.lines[2])
end

local function test_a_new_file_of_markers_is_refused_and_a_file_at_or_under_its_base_is_not(tmp: string)
  local root = tree_with(tmp)
  local base = marked_base({ ["internal/build/a.tl"] = "f() " .. KEY .. " map_field*3\n" })
  local fine: CeilingsBase.Held = { ["internal/build/a.tl"] = { ["checked map_field"] = 3 } }
  local verdict = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), base, fine)
  assert(#verdict.lines == 0, table.concat(verdict.lines, "\n"))
  local lower: CeilingsBase.Held = { ["internal/build/a.tl"] = { ["checked map_field"] = 1 } }
  assert(#CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), base, lower).lines == 0)
  local added: CeilingsBase.Held = { ["internal/build/a.tl"] = { ["checked map_field"] = 3 }, ["internal/build/new.tl"] = { ["checked map_field"] = 1 } }
  local refused = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), base, added)
  assert(#refused.lines == 1 and has(refused.lines[1], "internal/build/new.tl: 1 of its markers hold checked map_field and the " ..
      "merge base held 0"), table.concat(refused.lines, "\n"))
end

--- Code that moved into a new file (a file renamed, or split out of another) keeps its markers: a marker of a file the base
--- lacks is carried where a file of the base held the same code on the same line and no longer does. A marker on a line of
--- its own, one more than moved, and a file the base has, are held to their own counts; a base that cannot be listed fails.
local function test_a_new_file_carries_the_markers_of_lines_that_moved_into_it(tmp: string)
  local root = tree_with(tmp)
  local base = marked_base({ ["internal/build/a.tl"] = "f() " .. KEY .. " map_field*3\n" })
  local function check(a: string?, b: string): {string}
    if a ~= nil then
      assert(Fs.write(root .. "/internal/build/a.tl", a))
    else
      local _, _ = Fs.remove(root .. "/internal/build/a.tl")
    end
    assert(Fs.write(root .. "/internal/build/b.tl", b))
    local held: mut {string: {string: integer}} = { ["internal/build/b.tl"] = Markers.counts(b, "internal/build/b.tl") }
    if a ~= nil then held["internal/build/a.tl"] = Markers.counts(a, "internal/build/a.tl") end
    return CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), base, held).lines
  end
  local split = check("f() " .. KEY .. " map_field\n", "  f()  " .. KEY .. " map_field*2\n")
  assert(#split == 0, table.concat(split, "\n"))
  local moved = check(nil, "f() " .. KEY .. " map_field*3\n")
  assert(#moved == 0, table.concat(moved, "\n"))
  local more = check("f() " .. KEY .. " map_field\n", "f() " .. KEY .. " map_field*3\n")
  assert(#more == 1 and has(more[1], "internal/build/b.tl: 3 of its markers hold checked map_field and the merge base lacks " ..
      "the file, which carries only the 2 that hold the same line as a marker a file of the base lost"), table.concat(more, "\n"))
  local own = check("f()\n", "g() " .. KEY .. " map_field\n")
  assert(#own == 1 and has(own[1], "which carries only the 0"), table.concat(own, "\n"))
  -- A line whose strings alone changed, as when a module it names is renamed, is the same line.
  local based = marked_base({ ["internal/build/a.tl"] = 'f("old.name", \'x\') ' .. KEY .. " map_field\n" })
  base = based
  local renamed = check(nil, 'f("new.name", \'y\') ' .. KEY .. " map_field\n")
  assert(#renamed == 0, table.concat(renamed, "\n"))
  local recoded = check(nil, 'g("new.name") ' .. KEY .. " map_field\n")
  assert(#recoded == 1 and has(recoded[1], "which carries only the 0"), table.concat(recoded, "\n"))
  -- A quote left open blanks nothing after it: the code there is the line's own.
  base = marked_base({ ["internal/build/a.tl"] = 'f("a") --[[it\'s]] x() ' .. KEY .. " map_field\n" })
  local open = check(nil, 'f("b") --[[it\'s]] y() ' .. KEY .. " map_field\n")
  assert(#open == 1 and has(open[1], "which carries only the 0"), table.concat(open, "\n"))
  base = marked_base({ ["internal/build/a.tl"] = "f() " .. KEY .. " map_field*3\n" })
  -- A file the base has holds its own count, whatever another file lost.
  base.files = { ["internal/build/a.tl"] = "f() " .. KEY .. " map_field*3\n", ["internal/build/b.tl"] = "f()\n" }
  local kept = check(nil, "f() " .. KEY .. " map_field\n")
  assert(#kept == 1 and has(kept[1], "internal/build/b.tl: 1 of its markers hold checked map_field and the merge base held 0"),
    table.concat(kept, "\n"))
  -- Where the checkout cannot list the base, the check fails.
  base.files = nil
  local unlisted = check(nil, "f() " .. KEY .. " map_field\n")
  assert(#unlisted == 1 and has(unlisted[1], "cannot be listed"), table.concat(unlisted, "\n"))
end

local function test_a_base_without_markers_makes_every_marker_new_and_a_tree_without_markers_reads_no_file(tmp: string)
  local root = tree_with(tmp)
  local held: CeilingsBase.Held = { ["internal/build/a.tl"] = { ["checked map_field"] = 1 } }
  local verdict = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), marked_base({}), held)
  assert(#verdict.lines == 1, table.concat(verdict.lines, "\n"))
  local asked = marked_base({})
  local none = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), asked, {})
  assert(#none.lines == 0 and asked.reads == 0, tostring(asked.reads))
end

local function test_a_base_whose_files_cannot_be_listed_fails_the_check(tmp: string)
  local root = tree_with(tmp)
  local base = marked_base({})
  base.files = nil
  local held: CeilingsBase.Held = { ["internal/build/a.tl"] = { ["checked map_field"] = 1 } }
  local verdict = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), base, held)
  assert(#verdict.lines == 1 and has(verdict.lines[1], "cannot be listed"), table.concat(verdict.lines, "\n"))
end

local function test_code_that_moved_keeps_its_count_of_markers_and_passes(tmp: string)
  local root = tree_with(tmp)
  local before = "a()\nb() " .. KEY .. " map_field\nc() " .. KEY .. " map_field, any_use\n"
  -- the same findings three lines lower, after code added above them
  local after = "x()\ny()\nz()\na()\nb() " .. KEY .. " map_field\nc() " .. KEY .. " map_field, any_use\n"
  local base = marked_base({ ["internal/build/a.tl"] = before })
  local held: CeilingsBase.Held = { ["internal/build/a.tl"] = Markers.counts(after, "internal/build/a.tl") }
  assert(held["internal/build/a.tl"] ~= nil and (held["internal/build/a.tl"] or {})["checked map_field"] == 2)
  local verdict = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), base, held)
  assert(#verdict.lines == 0, table.concat(verdict.lines, "\n"))
  -- a marker added on one of the new lines is one more than the base held
  local more = after .. "d() " .. KEY .. " map_field\n"
  held = { ["internal/build/a.tl"] = Markers.counts(more, "internal/build/a.tl") }
  local refused = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), base, held)
  assert(#refused.lines == 1 and has(refused.lines[1], "3 of its markers hold checked map_field and the merge base " ..
      "held 2"), table.concat(refused.lines, "\n"))
end

--- A marker for a code no file held a marker of at the merge base is told that its rule has no exceptions, which replaces the
--- list of closed codes: a code with no marker is closed by that. A code some other file holds is told as a count that only falls.
local function test_a_marker_for_a_code_no_file_held_is_told_the_rule_has_no_exceptions(tmp: string)
  local root = tree_with(tmp)
  local base = marked_base({ ["internal/build/a.tl"] = "f() " .. KEY .. " map_field\n" })
  local held: CeilingsBase.Held = { ["internal/build/a.tl"] = { ["checked map_field"] = 1, ["checked arity"] = 1 },
    ["internal/build/b.tl"] = { ["checked map_field"] = 1 } }
  local verdict = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), base, held)
  assert(#verdict.lines == 2, table.concat(verdict.lines, "\n"))
  assert(has(verdict.lines[1], "internal/build/a.tl: 1 of its markers hold checked arity and no file held one at the merge base: " ..
      "this rule has no exceptions, so fix the code and write no marker"), verdict.lines[1])
  assert(has(verdict.lines[2], "internal/build/b.tl: 1 of its markers hold checked map_field and the merge base held 0; a marker is " ..
      "never added"), verdict.lines[2])
  -- Each names the change the checker's catalog says fixes the finding.
  assert(has(verdict.lines[2], "fix the finding instead (the catalog's fix, `<...>` the names of the code: write `<m>[\"<k>\"]`, or declare a record for the fields)"),
    verdict.lines[2])
end

--- A code the merge base held in another stage is not closed: a marker for it in this stage is told as a count that only falls.
local function test_a_code_held_at_the_base_in_another_stage_is_not_told_to_have_no_exceptions(tmp: string)
  local root = tree_with(tmp)
  local base = marked_base({ ["internal/build/a.tl"] = "f() -- declared: float_key\n" })
  local held: CeilingsBase.Held = { ["internal/build/a.tl"] = { ["declared float_key"] = 1 }, ["internal/build/b.tl"] = { ["checked float_key"] = 1 } }
  local verdict = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), base, held)
  assert(#verdict.lines == 1, table.concat(verdict.lines, "\n"))
  assert(has(verdict.lines[1], "internal/build/b.tl: 1 of its markers hold checked float_key and the merge base held 0; a marker is " ..
      "never added and a count only falls"), verdict.lines[1])
  assert(not has(verdict.lines[1], "no exceptions"), verdict.lines[1])
end

--- A narrowed run holds its named files alone. A file it does not hold, the same on disk as at the base, is lexed only to
--- word a refusal: a code it held at the base is not closed, and one no file held is.
local function test_a_file_the_run_does_not_hold_and_did_not_change_still_keeps_its_codes_open(tmp: string)
  local root = tree_with(tmp)
  local unchanged = "f() " .. KEY .. " map_field\n"
  assert(Fs.write(root .. "/internal/build/a.tl", unchanged))
  for _, compares in ipairs({ false, true }) do
    local base = marked_base({ ["internal/build/a.tl"] = unchanged, ["internal/build/c.tl"] = "g() " .. KEY .. " arity\n" })
    base.compares = compares
    local held: CeilingsBase.Held = { ["internal/build/b.tl"] = { ["checked map_field"] = 1, ["checked arity"] = 1 } }
    local verdict = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), base, held)
    -- internal/build/c.tl is gone from disk, so it is read from the base whether or not the checkout compares, and its code is open.
    assert(#verdict.lines == 2, table.concat(verdict.lines, "\n"))
    assert(has(verdict.lines[1], "internal/build/b.tl: 1 of its markers hold checked arity and the merge base held 0"), verdict.lines[1])
    assert(has(verdict.lines[2], "internal/build/b.tl: 1 of its markers hold checked map_field and the merge base held 0"),
      verdict.lines[2])
    local asked = table.concat(base.asked or {}, " ")
    assert(asked == (if compares then "internal/build/c.tl" else "internal/build/a.tl internal/build/c.tl" end), asked)
  end
  local base = marked_base({ ["internal/build/a.tl"] = unchanged })
  base.compares = true
  local fine: CeilingsBase.Held = { ["internal/build/b.tl"] = {} }
  local passed = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), base, fine)
  assert(#passed.lines == 0, table.concat(passed.lines, "\n"))
  local held: CeilingsBase.Held = { ["internal/build/b.tl"] = { ["checked map_field"] = 1, ["checked arity"] = 1 } }
  local verdict = CeilingsBase.check(root, ci({ COSMIC_CEILINGS_BASE = BASE }), base, held)
  assert(#verdict.lines == 2, table.concat(verdict.lines, "\n"))
  assert(has(verdict.lines[1], "internal/build/b.tl: 1 of its markers hold checked arity and no file held one at the merge base"),
    verdict.lines[1])
  assert(has(verdict.lines[2], "internal/build/b.tl: 1 of its markers hold checked map_field and the merge base held 0; a marker is " ..
      "never added"), verdict.lines[2])
end

--- Who the commits of a test are by.
local WHO <const>: Git.Person = { name = "Test", email = "test@example.com", time = 1767225900, tz = "+0000" }

--- An empty repository at `root`.
local function repository(root: string): Git.Repo
  assert(Fs.mkdirs(root .. "/.git/objects"))
  assert(Fs.mkdirs(root .. "/.git/refs/heads"))
  assert(Fs.write(root .. "/.git/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(root .. "/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"))
  return (assert(Git.open(root, { plain = true })))
end

--- The checkout tells a file it holds as the commit does by the blob's name: the same bytes are the same, an edit or a
--- line ending changed is not, and a file the commit lacks or the disk lacks is left out.
local function test_the_checkout_tells_the_files_it_holds_as_the_commit_does(tmp: string)
  local root = tmp .. "/repo"
  assert(Fs.mkdirs(root .. "/internal/build"))
  for _, name in ipairs({ "a", "b", "c", "gone" }) do
    assert(Fs.write(root .. "/internal/build/" .. name .. ".tl", "f() " .. KEY .. " map_field\n" .. name .. "()\n"))
  end
  local repo = repository(root)
  assert(repo:add({ "internal/build/a.tl", "internal/build/b.tl", "internal/build/c.tl", "internal/build/gone.tl" }))
  local commit = assert(repo:commit({ message = "base", author = WHO, committer = WHO }))
  assert(Fs.write(root .. "/internal/build/b.tl", "f() " .. KEY .. " map_field\nb() -- edited\n"))
  assert(Fs.write(root .. "/internal/build/c.tl", "f() " .. KEY .. " map_field\r\nc()\r\n"))
  assert(Fs.remove(root .. "/internal/build/gone.tl"))
  assert(Fs.write(root .. "/internal/build/new.tl", "new()\n"))
  local source = CeilingsBase.live(root)
  -- a checkout with no origin fetches nothing, and says so; a tree that is no checkout says that
  local missing = ("0"):rep(40)
  assert(source:fetch(missing) == "this checkout names no origin")
  assert(not source:has(missing))
  assert(CeilingsBase.live(tmp):fetch(missing) == "this tree is no git checkout")
  local same = source:same(commit, root, { "internal/build/a.tl", "internal/build/b.tl", "internal/build/c.tl", "internal/build/gone.tl", "internal/build/new.tl" })
  local found: mut {string} = {}
  for path in pairs(same) do
    found[#found + 1] = path
  end
  table.sort(found)
  assert(table.concat(found, " ") == "internal/build/a.tl", table.concat(found, " "))
end

-- What a verdict on the whole tree keys on ([`internal.build.fix.verdict`]): the questions `check` asks to find its base, never a fetch.
local function test_the_inputs_hear_what_the_check_asks_to_find_its_base_and_never_fetch(tmp: string)
  local root = tree_with(tmp)
  local found = marked_base({})
  found.base = BASE
  local heard = CeilingsBase.inputs(root, {}, found)
  assert(has(heard, BASE), heard)
  assert(found.reads == 0, "the inputs read no files of the base")
  local other = marked_base({})
  other.base = BASE:reverse()
  assert(CeilingsBase.inputs(root, {}, other) ~= heard, "another base is another text")
  local lacking = nothing()
  lacking.inside = true
  local missing = CeilingsBase.inputs(root, { COSMIC_CEILINGS_BASE = BASE }, lacking)
  assert(has(missing, "fetch not asked"), missing)
  assert(lacking.fetched == 0, "the inputs never fetch")
end

--- A marker an edit took off is named only by a finding it can hold: a breach of a contract on the line is none of it.
local function test_a_lost_marker_is_told_by_a_finding_it_holds(tmp: string)
  local root = tree_with(tmp)
  local repo = repository(root)
  local file = "internal/build/a.tl"
  assert(Fs.write(root .. "/" .. file, "f() " .. KEY .. " map_field\n"))
  assert(repo:add({ file }))
  assert(repo:commit({ message = "base", author = WHO, committer = WHO }))
  assert(Fs.write(root .. "/" .. file, "f()\n"))
  local held = CeilingsBase.lost_markers(root, { file .. ":1:1: no such key (map_field): name one" })
  assert(#held == 1 and has(held[1], "`-- checked: map_field` at its end"), table.concat(held, "\n"))
  local breach = CeilingsBase.lost_markers(root, { file .. ":1:1: its failure is ignored (call_ignored): handle it" })
  assert(#breach == 0, table.concat(breach, "\n"))
end
