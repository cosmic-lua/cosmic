local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local TodoRecord = require("internal.build.todo_record")
local todo_scan = require("internal.build.todo_scan")
local todos = require("internal.build.todos")
local invoke = require("cmd.cosmic.invoke")
local narrow = require("internal.build.narrow")
local work = require("internal.build.work")
local support = require("internal.build.test_support_fixture")
local Untyped = require("internal.build.untyped_fixture")

--- Nothing beyond its closure: the trees these tests list are in no
--- repository, so `cosmic todos` starts no git for them
--- ([`test_a_tree_in_no_repository_starts_no_git`]). The tests that
--- blame a repository's lines, against recorded output of git, are
--- internal/build/todos_git_test.tl's.

--- Lines joined into one file's text, so no line of this file opens
--- with a comment marker and is listed itself.
local function text(lines: {string}): string
  return table.concat(lines, "\n") .. "\n"
end

local function test_a_todo_carries_on_through_its_paragraph()
  local found = todo_scan.scan(text({
    "local x = 1",
    "  -- TODO: drop the cast once the pin names a cosmic",
    "  -- carrying the fix.",
    "  --",
    "  -- Not part of it.",
    "  return x",
  }))
  assert(#found == 1, "found " .. tostring(#found))
  assert(support.nth(found, 1).line == 2 and support.nth(found, 1).last == 3)
  assert(support.nth(found, 1).text ==
      "drop the cast once the pin names a cosmic carrying the fix.",
    support.nth(found, 1).text)
end

local function test_a_paragraph_ends_at_code_a_new_marker_or_the_next_todo()
  local found = todo_scan.scan(text({
    "# TODO: first",
    "# TODO: second",
    "  # indented, so another comment",
    "-- TODO: third",
    "x = 1",
    "--- TODO: fourth",
    "-- another marker",
  }))
  assert(#found == 4, "found " .. tostring(#found))
  for index, want in ipairs({ "first", "second", "third", "fourth" }) do
    assert(support.nth(found, index).text == want, support.nth(found, index).text)
    assert(support.nth(found, index).last == support.nth(found, index).line)
  end
end

local function test_a_sentence_opened_on_a_new_line_starts_a_new_paragraph()
  local found = todo_scan.scan(text({
    "#!/bin/sh",
    "# TODO: replace with a Teal script run by `cosmic --standalone`,",
    "# as bin/zig is.",
    "# Runs this checkout's CI job on this machine.",
  }))
  local todo = support.nth(found, 1)
  assert(#found == 1 and todo.last == 3, tostring(todo.last))
  assert(todo.text ==
      "replace with a Teal script run by `cosmic --standalone`, as bin/zig is.",
    todo.text)
end

--- Outside a script's leading header a TODO of several sentences is one TODO: a sentence opened on a new line carries it on.
local function test_a_todo_of_several_sentences_past_the_header_is_kept_whole()
  local found = todo_scan.scan(text({
    "#!/bin/sh",
    "# Runs a thing.",
    "x=1",
    "# TODO: say more.",
    "# Then say the rest.",
    "",
    "-- TODO: first sentence.",
    "-- Second sentence.",
  }))
  assert(#found == 2, "found " .. tostring(#found))
  assert(support.nth(found, 1).text == "say more. Then say the rest." and support.nth(found, 1).last == 5,
    support.nth(found, 1).text)
  assert(support.nth(found, 2).text == "first sentence. Second sentence.", support.nth(found, 2).text)
  -- A header may follow `#!` and a blank line; a C file's `#include` is no header.
  local spaced = todo_scan.scan(text({ "#!/bin/sh", "", "# TODO: say more.", "# Runs a thing." }))
  assert(#spaced == 1 and support.nth(spaced, 1).text == "say more.", support.nth(spaced, 1).text)
  local c = todo_scan.scan(text({ "#include <x.h>", "// TODO: say more.", "// Then the rest." }))
  assert(#c == 1 and support.nth(c, 1).text == "say more. Then the rest.", support.nth(c, 1).text)
end

--- A block comment's `*/` ends a TODO, so the next comment is not taken in.
local function test_the_end_of_a_block_comment_ends_a_todo()
  local found = todo_scan.scan(text({
    "/* TODO: one block. */",
    "/* Another comment. */",
    "/*",
    " * TODO: keep going",
    " * across lines. */",
    "/* A NaN key. */",
  }))
  assert(#found == 2, "found " .. tostring(#found))
  assert(support.nth(found, 1).text == "one block." and support.nth(found, 1).last == 1, support.nth(found, 1).text)
  assert(support.nth(found, 2).text == "keep going across lines." and support.nth(found, 2).last == 5,
    support.nth(found, 2).text)
end

local function test_a_c_comment_block()
  local found = todo_scan.scan(text({
    "/*",
    " * The allocator.",
    " *",
    " * TODO: keep blocks past 2 MiB too, once the",
    " * cache is bounded by bytes.",
    " */",
    "static int x;",
  }))
  assert(#found == 1 and found[1].line == 4 and found[1].last == 5)
  assert(found[1].text == "keep blocks past 2 MiB too, once the cache is bounded by bytes.",
    found[1].text)
end

--- A Markdown list's next item does not carry on a TODO in the one above, whatever a line further up holds.
local function test_a_markdown_bullet_ends_at_the_next()
  local found = todo_scan.scan(text({
    "/* A comment. */",
    "Files under `src/*` are read:",
    "* TODO: a.",
    "* b.",
  }))
  assert(#found == 1 and found[1].text == "a." and found[1].last == 3, "found " .. tostring(#found))
  -- A block comment's own lines need no `*` for a TODO in it to carry on.
  for _, opening in ipairs({ "int x;/* An overview.", "int x; /* An overview." }) do
    local block = todo_scan.scan(text({ opening, "   It goes on.", "", " * TODO: one", " * two", " */" }))
    assert(#block == 1 and block[1].text == "one two", opening)
  end
  local glob = todo_scan.scan(text({ "Remove `${dir}/*` first.", "", "* TODO: one", "* two" }))
  assert(#glob == 1 and glob[1].text == "one")
end

local function test_block_comments_and_other_markers()
  local found = todo_scan.scan(text({
    "/* TODO: a block comment",
    " * that goes on */",
    "// TODO: a line comment",
    ";; TODO: lisp */",
  }))
  assert(#found == 3, "found " .. tostring(#found))
  assert(support.nth(found, 1).text == "a block comment that goes on", support.nth(found, 1).text)
  assert(support.nth(found, 1).last == 2)
  assert(support.nth(found, 2).text == "a line comment", support.nth(found, 2).text)
  assert(support.nth(found, 3).text == "lisp", support.nth(found, 3).text)
end

local function test_todo_outside_a_comment_of_its_own_is_not_one()
  local found = todo_scan.scan(text({
    "Leave `TODO:` comments as the work goes.",
    "x = 1 -- TODO: after code",
    "s = \"-- TODO: in a string\"",
    "--TODO: no space after the marker",
    "-- a TODO: not at the start",
    "-> TODO: not a marker",
  }))
  assert(#found == 0, "found " .. tostring(#found))
end

--- A comment that opens with a near miss of `TODO:` is found apart, as written: a tag in parentheses, `FIXME`, and a bare
--- `TODO` on a comment's first line, never one that carries on a paragraph, where it is a word of prose that wrapped.
local function test_a_near_miss_of_the_spelling_is_found_apart()
  local source = text({
    "-- TODO(perf): count without gmatch",
    "  # FIXME: the second",
    "-- TODO fix the third",
    "-- what the",
    "-- TODO there says, which is prose",
    "--- TODOs are listed by `cosmic todos`",
    "x = 1 -- TODO(after): code",
    "-- TODO: indexed, and no near miss",
    "// TODO()",
    "/* a block whose",
    " * TODO there is prose */",
    "-- Does a thing.",
    "-- TODO handle more",
    "y = 2 -- TODO: after code",
    "s = \"x -- TODO: in a string\"",
    "t = [[ -- TODO: in a long string",
    "  -- TODO: indexed, a comment of its own",
    "z = f(\"a\") -- TODO: after a closed string",
    "w(); /* TODO: after C code */",
  })
  local found = todo_scan.misses(source)
  local said: mut {string} = {}
  for _, miss in ipairs(found) do
    said[#said + 1] = tostring(miss.line) .. " " .. miss.spelling
  end
  assert(table.concat(said, "|") == "1 TODO(perf):|2 FIXME:|3 TODO|9 TODO()|13 TODO|14 TODO: after code|18 TODO: after code|19 TODO: after code",
    table.concat(said, "|"))
  assert(#todo_scan.scan(source) == 2)
end

--- `cosmic todos` says in its summary how many comments open with a near miss, where the first is, and how to spell it
--- to be indexed; a word read as a path that lists nothing is said to be one, with the spellings that search for it.
local function test_todos_names_what_it_did_not_index_and_a_word_read_as_a_path(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root .. "/data"))
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: data: listed", "-- TODO(perf): not listed", "local x = 1",
    "-- TODO(perf): nor this", "-- FIXME: nor this" })))
  -- a Markdown heading or list item that opens with the word is no comment
  assert(Fs.write(root .. "/notes.md", text({ "# TODO list", "", "* TODO the second" })))
  local env = { COSMIC_BUILD_CACHE = "0", COSMIC_BUILD_HOME = assert(Env.get("COSMIC_BUILD_HOME")) }
  local result = invoke.run({ "todos", "list" }, { cwd = root, env = env })
  assert(result.code == 0 and result.stdout:find("a.tl:1: ", 1, true) ~= nil, result.stdout .. result.stderr)
  assert(result.stderr:find("; 2 comments open with `TODO(perf):` and are not indexed (a.tl:2 and 1 more): " ..
      "write `TODO: perf: ...`; 1 comment opens with `FIXME:` and is not indexed (a.tl:5): write `TODO: ...`\n", 1, true),
    result.stderr)
  assert(result.stderr:find("with no colon", 1, true) == nil, result.stderr)
  -- tags that differ are named as a tag, not the first one's
  assert(Fs.write(root .. "/b.tl", text({ "-- TODO(speed): another" })))
  local tags = invoke.run({ "todos", "list" }, { cwd = root, env = env })
  assert(tags.stderr:find("3 comments open with `TODO(perf):` or the like and are not indexed (a.tl:2 and 2 more): " ..
      "write `TODO: <tag>: ...`", 1, true), tags.stderr)
  -- a TODO after code is named, with where to put it
  assert(Fs.write(root .. "/c.tl", text({ "local y = 2 -- TODO: after code" })))
  local after = invoke.run({ "todos", "list" }, { cwd = root, env = env })
  assert(after.stderr:find("1 comment opens with `TODO:` after code and is not indexed (c.tl:1): " ..
      "write the TODO on a line of its own", 1, true), after.stderr)
  assert(Fs.remove(root .. "/c.tl"))
  -- `data` names a directory, so it narrows to one that holds none
  local narrowed = invoke.run({ "todos", "list", "data" }, { cwd = root, env = env })
  assert(narrowed.code == 0 and narrowed.stdout == "", narrowed.stdout .. narrowed.stderr)
  assert(narrowed.stderr:find("'data' was read as a path, which holds no TODO: to search the TODOs for the word, " ..
      "write `data:`, or `^data` for those that open with it", 1, true), narrowed.stderr)
  assert(narrowed.stderr:find("not indexed", 1, true) == nil, narrowed.stderr)
  for _, word in ipairs({ "data:", "^data" }) do
    local searched = invoke.run({ "todos", "list", word }, { cwd = root, env = env })
    assert(searched.code == 0 and searched.stdout:find("a.tl:1: ", 1, true) ~= nil, word .. ": " .. searched.stdout .. searched.stderr)
  end
end

local function test_crlf_and_a_missing_final_newline()
  local found = todo_scan.scan("-- TODO: one\r\n-- two\r\nx")
  assert(#found == 1 and found[1].text == "one two", found[1] and support.nth(found, 1).text)
  found = todo_scan.scan("# TODO: last line")
  assert(#found == 1 and found[1].text == "last line")
end

local function test_parse_blame_reads_line_porcelain()
  local a = string.rep("a", 40)
  local zero = string.rep("0", 40)
  local found = todos.parse_blame(text({
    a .. " 10 12 1",
    "author A",
    "author-time 1700000000",
    "summary fix: something",
    "boundary",
    "filename x.tl",
    "\t-- TODO: one",
    zero .. " 30 31 1",
    "author Not Committed Yet",
    "author-time 1800000000",
    "summary Version of x.tl from x.tl",
    "filename x.tl",
    "\t-- TODO: two",
  }))
  local one = found[12]
  assert(one ~= nil and one.commit == a and one.author_time == 1700000000)
  assert(one.summary == "fix: something" and one.boundary)
  local two = found[31]
  assert(two ~= nil and two.commit == zero and not two.boundary)
  assert(found[10] == nil and found[30] == nil)
end

local function test_date_is_utc()
  assert(todos.date(0) == "1970-01-01")
  assert(todos.date(951782400) == "2000-02-29", todos.date(951782400))
  assert(todos.date(1700000000) == "2023-11-14", todos.date(1700000000))
  assert(todos.date(4107542400 - 1) == "2100-02-28", todos.date(4107542400 - 1))
  assert(todos.date(-9223372036) == "1677-09-21", todos.date(-9223372036))
  assert(todos.date(9223372036) == "2262-04-11", todos.date(9223372036))
  assert(todos.date(-9223372037) == "??????????")
  assert(todos.date(9223372037) == "??????????")
  assert(todos.date(253402300800) == "??????????") -- year 10000
end

local function test_render_marks_unblamed_and_boundary_rows()
  local row: todos.Todo = {
    id = 1, file = "a.tl", line = 3, last = 3, text = "do it", commit = "",
    author_time = 0, summary = "", boundary = false,
  }
  assert(todos.render(row) == "a.tl:3: ---------- ------- do it", todos.render(row))
  row.commit = "0123456789abcdef0123456789abcdef01234567"
  row.author_time = 1700000000
  row.boundary = true
  assert(todos.render(row) == "a.tl:3: unknown    ^0123456 do it", todos.render(row))
end

--- A tree in no repository is listed unblamed without git: none is
--- looked for on PATH, which is where a start of it would find it, and
--- none is asked after anywhere else.
local function test_a_tree_in_no_repository_starts_no_git(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: unblamed" })))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  -- What [`cosmic.sys`]'s shared table is asked while the listing runs,
  -- each call's first argument: every lookup of a variable (`Env`) and
  -- of a path ([`Proc.find`], [`Fs.status`]) goes through it.
  local asked: mut {string} = {}
  local calls = sys as mut {string:any} -- checked: cast_refused
  local stood: mut {string:any} = {}
  for _, name in ipairs({ "getenv", "stat", "lstat", "access", "open" }) do
    local was = calls[name] as function(...: any): any... -- checked: cast_refused
    Untyped.put(stood, name, was)
    Untyped.put(calls, name, function(...: any): any...
      local given: any = ...
      if given is string then asked[#asked + 1] = name .. " " .. given end
      return was(...)
    end)
  end
  local ok, listing = pcall(todos.list, handle.db, root)
  for name, was in pairs(stood) do
    calls[name] = was
  end
  assert(ok, tostring(listing))
  assert(work.close(handle))
  local listed = listing as todos.Listing -- checked: cast_refused
  assert(listed.blamed == 0, "blamed " .. tostring(listed.blamed))
  assert(#listed.todos == 1 and support.nth(listed.todos, 1).commit == "", support.nth(listed.todos, 1).commit)
  local asked_after_git = false
  for _, call in ipairs(asked) do
    assert(call ~= "getenv PATH", "PATH was read")
    assert(call:match("/git$") == nil, "git was looked for: " .. call)
    if call:match("/%.git$") ~= nil then asked_after_git = true end
  end
  assert(asked_after_git, "no .git was looked for")
end

local function test_staging_indexes_what_it_reads_and_forgets_what_goes()
  local root = assert(Fs.mkdtemp("cosmic-todos-test-"))
  assert(Fs.mkdirs(root .. "/src"))
  assert(Fs.write(root .. "/src/a.tl", text({ "-- TODO: first", "local x = 1" })))
  assert(Fs.write(root .. "/src/b.tl", text({ "local y = 2" })))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local listed = assert(todos.list(handle.db, root)).todos
  assert(#listed == 1, "found " .. tostring(#listed))
  assert(support.nth(listed, 1).file == "src/a.tl" and support.nth(listed, 1).line == 1)
  assert(support.nth(listed, 1).text == "first" and support.nth(listed, 1).commit == "")

  -- Bytes already indexed are not scanned again, so their rows stand.
  assert(handle.db:run("UPDATE todos SET text = 'from the index'"))
  assert(work.stage(handle, { own = false }))
  listed = assert(todos.list(handle.db, root)).todos
  assert(support.nth(listed, 1).text == "from the index", support.nth(listed, 1).text)

  -- A file whose bytes changed is read again, and bytes no file holds
  -- are dropped.
  assert(Fs.write(root .. "/src/b.tl", text({ "local y = 2", "  -- TODO: second" })))
  assert(Fs.write(root .. "/src/a.tl", text({ "local x = 1" })))
  assert(work.stage(handle, { own = false }))
  listed = assert(todos.list(handle.db, root)).todos
  assert(#listed == 1 and listed[1].file == "src/b.tl" and listed[1].line == 2)
  local rows = assert(handle.db:rows("SELECT count(*) FROM todos"))
  assert(support.nth(rows, 1):integer(1) == 1, tostring(support.nth(rows, 1):integer(1)))
  assert(work.close(handle))
  assert(Fs.remove_tree(root))
end

local function test_a_file_the_build_does_not_consume_is_scanned_all_the_same()
  local root = assert(Fs.mkdtemp("cosmic-todos-test-"))
  assert(Fs.mkdirs(root .. "/scripts"))
  assert(Fs.write(root .. "/scripts/release.sh",
    text({ "#!/bin/sh", "# TODO: sign the archive" })))
  assert(Fs.write(root .. "/big.txt",
    "# TODO: too big to be text\n" .. string.rep("x", 2 * 1024 * 1024)))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local listed = assert(todos.list(handle.db, root)).todos
  assert(#listed == 1, "found " .. tostring(#listed))
  assert(support.nth(listed, 1).file == "scripts/release.sh" and support.nth(listed, 1).line == 2)
  assert(support.nth(listed, 1).text == "sign the archive", support.nth(listed, 1).text)
  -- Scanned, not staged: nothing the build compiles or runs sees it.
  local rows = assert(handle.db:rows(
    "SELECT count(*) FROM files WHERE path = 'scripts/release.sh'"))
  assert(support.nth(rows, 1):integer(1) == 0, tostring(support.nth(rows, 1):integer(1)))

  assert(Fs.remove(root .. "/scripts/release.sh"))
  assert(work.stage(handle, { own = false }))
  listed = assert(todos.list(handle.db, root)).todos
  assert(#listed == 0, "found " .. tostring(#listed))
  rows = assert(handle.db:rows("SELECT count(*) FROM scanned"))
  assert(support.nth(rows, 1):integer(1) == 0, tostring(support.nth(rows, 1):integer(1)))
  assert(work.close(handle))
  assert(Fs.remove_tree(root))
end

--- In cosmic's own tree `.github/` is walked for its TODOs -- a
--- workflow's, an action's -- though its name is hidden, and never
--- staged as an input, even a Teal file there. Elsewhere it stays
--- hidden, and a hidden name under it is skipped as any other.
local function test_own_tree_scans_github_for_todos()
  local root = assert(Fs.mkdtemp("cosmic-todos-test-"))
  assert(Fs.mkdirs(root .. "/.github/workflows"))
  assert(Fs.mkdirs(root .. "/.github/actions/driver"))
  assert(Fs.mkdirs(root .. "/.github/.cache"))
  assert(Fs.write(root .. "/.github/workflows/ci.yml",
    text({ "# TODO: pin the runner", "{name: \"ci\"}" })))
  assert(Fs.write(root .. "/.github/actions/driver/action.yml",
    text({ "{", "  # TODO: lint these steps", "  name: \"driver\",", "}" })))
  assert(Fs.write(root .. "/.github/check.tl", text({ "-- TODO: not an input" })))
  assert(Fs.write(root .. "/.github/.cache/x.yml", text({ "# TODO: hidden" })))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local listed = assert(todos.list(handle.db, root)).todos
  local seen: mut {string} = {}
  for _, todo in ipairs(listed) do
    seen[#seen + 1] = todo.file .. ":" .. tostring(todo.line) .. ": " .. todo.text
  end
  assert(table.concat(seen, "|") == ".github/actions/driver/action.yml:2: lint these steps|" ..
      ".github/check.tl:1: not an input|.github/workflows/ci.yml:1: pin the runner", table.concat(seen, "|"))
  local rows = assert(handle.db:rows(
    "SELECT count(*) FROM files WHERE path LIKE '.github/%'"))
  assert(support.nth(rows, 1):integer(1) == 0, tostring(support.nth(rows, 1):integer(1)))
  assert(work.close(handle))

  -- Staged again as another project's tree, it is hidden, and what the
  -- first stage scanned there is forgotten.
  local other = assert(work.open(root))
  assert(work.stage(other, { own = false }))
  listed = assert(todos.list(other.db, root)).todos
  assert(#listed == 0, "found " .. tostring(#listed))
  rows = assert(other.db:rows("SELECT count(*) FROM scanned"))
  assert(support.nth(rows, 1):integer(1) == 0, tostring(support.nth(rows, 1):integer(1)))
  assert(work.close(other))
  assert(Fs.remove_tree(root))
end

--- A patch record, its replace block carrying a TODO its find block
--- holds (upstream's) beside one of its own.
local record_text = text({
  "file: tl.tl",
  "note: why. TODO: drop this once upstream takes it",
  "--- find",
  "   -- TODO: upstream's own",
  "   local x = 1",
  "--- replace",
  "   -- TODO: upstream's own",
  "   local x = 2",
  "   -- TODO: ours, once internal/ci/cosmic-driver.pin names",
  "   -- a release carrying it",
  "--- end",
})

local function test_a_patch_record_s_todos_are_its_note_s_and_replace_block_s()
  local found = assert(TodoRecord.scan(record_text))
  assert(#found == 2, "found " .. tostring(#found))
  assert(support.nth(found, 1).line == 2 and support.nth(found, 1).last == 2, support.nth(found, 1).line)
  assert(support.nth(found, 1).text == "drop this once upstream takes it", support.nth(found, 1).text)
  assert(support.nth(found, 2).line == 9 and support.nth(found, 2).last == 10, tostring(support.nth(found, 2).line) .. "-" .. tostring(support.nth(found, 2).last))
  assert(support.nth(found, 2).text == "ours, once internal/ci/cosmic-driver.pin names a release carrying it",
    support.nth(found, 2).text)

  -- A fence of its own; a note opening with the TODO; a TODO only
  -- the find block holds, and one in prose, are none.
  found = assert(TodoRecord.scan(text({
    "fence: ===",
    "file: src/a.h",
    "note: TODO: the whole note",
    "=== find",
    "/* TODO: upstream's */",
    "=== replace",
    "/* a TODO: in prose */",
    "=== end",
  })))
  assert(#found == 1 and found[1].line == 3 and found[1].text == "the whole note",
    found[1] and support.nth(found, 1).text)
  found = assert(TodoRecord.scan(text({ "file: a", "note: a TODO: mid-sentence",
    "--- find", "x", "--- replace", "y", "--- end" })))
  assert(#found == 0, "found " .. tostring(#found))
  -- Text that is no record is none, nor is a record Patch.parse refuses.
  assert(TodoRecord.scan(text({ "-- TODO: not a record" })) == nil)
  assert(TodoRecord.scan((record_text:gsub("\n", "\r\n"))) == nil)
end

--- A note's TODO may open any of its lines' sentences and runs to the
--- note's end, and a replace block's TODO is upstream's while each of its
--- lines is one of the find block's.
local function test_a_record_s_note_spans_lines_and_upstream_lines_stay_upstream_s()
  local found = assert(TodoRecord.scan(text({
    "file: a.tl",
    "note: why it is so, as upstream says",
    "  TODO: drop once",
    "  upstream takes it",
    "--- find",
    "-- TODO: up",
    "-- stream",
    "-- TODO: moved",
    "x",
    "--- replace",
    "x",
    "-- TODO: moved",
    "-- TODO: up",
    "-- TODO: up",
    "-- stream",
    "-- and ours",
    "--- end",
  })))
  local seen: mut {string} = {}
  for _, each in ipairs(found) do
    seen[#seen + 1] = tostring(each.line) .. "-" .. tostring(each.last) .. " " .. each.text
  end
  assert(table.concat(seen, "|") == "3-4 drop once upstream takes it|" ..
      "14-16 up stream and ours", table.concat(seen, "|"))

  -- A fence line with a `\r` is no fence, so a TODO after it is in the
  -- replace block still, as Patch.parse reads it.
  found = assert(TodoRecord.scan(text({ "file: a", "note: n",
    "--- find", "x", "--- replace", "--- end\r", "-- TODO: ours", "--- end" })))
  assert(#found == 1 and found[1].line == 7, "found " .. tostring(#found))
end

--- In cosmic's own tree a patch record is listed with its own TODOs,
--- and found by searching their text, as `cosmic todos
--- '"cosmic-driver.pin"'` looks for the ones a pin bump unblocks; a
--- file under `patch/` that is no record, and the vendored tree, are not.
local function test_own_tree_lists_a_patch_record_s_own_todos()
  local root = assert(Fs.mkdtemp("cosmic-todos-test-"))
  assert(Fs.mkdirs(root .. "/patch/lua"))
  assert(Fs.mkdirs(root .. "/vendor/lua"))
  assert(Fs.write(root .. "/patch/lua/01-x.txt", record_text))
  -- The same bytes elsewhere, staged first, are scanned as the record is:
  -- a file's TODOs are kept by its bytes alone.
  assert(Fs.mkdirs(root .. "/aaa"))
  assert(Fs.write(root .. "/aaa/copy.txt", record_text))
  assert(Fs.write(root .. "/patch/lua/notes.md", text({ "# TODO: not a record" })))
  assert(Fs.write(root .. "/vendor/lua/PIN", text({ "# TODO: upstream's pin" })))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local listed = assert(todos.list(handle.db, root)).todos
  local seen: mut {string} = {}
  local id_of: mut {integer:string} = {}
  for _, todo in ipairs(listed) do
    seen[#seen + 1] = todo.file .. ":" .. tostring(todo.line) .. ": " .. todo.text
    if todo.file:sub(1, 6) == "patch/" then
      id_of[todo.id] = todo.file .. ":" .. tostring(todo.line)
    end
  end
  table.sort(seen)
  assert(table.concat(seen, "|") == "aaa/copy.txt:2: drop this once upstream takes it|" ..
      "aaa/copy.txt:9: ours, once internal/ci/cosmic-driver.pin names a release carrying it|" ..
      "patch/lua/01-x.txt:2: drop this once upstream takes it|" ..
      "patch/lua/01-x.txt:9: ours, once internal/ci/cosmic-driver.pin names a release carrying it",
    table.concat(seen, "|"))
  local hits: mut {string} = {}
  for id in pairs((assert(todos.search(handle.db, "\"cosmic-driver.pin\"")))) do
    local where = id_of[id]
    assert(where, "a hit is a todo listed above")
    hits[#hits + 1] = where
  end
  assert(#hits == 1 and hits[1] == "patch/lua/01-x.txt:9", table.concat(hits, " "))
  assert(work.close(handle))
  assert(Fs.remove_tree(root))
end

local function test_search_takes_fts5_syntax_and_falls_back_to_words()
  local root = assert(Fs.mkdtemp("cosmic-todos-test-"))
  assert(Fs.write(root .. "/a.tl", text({
    "-- TODO: drop this cap once cosmic.sys carries ftruncate",
    "local a = 1",
    "-- TODO: read the JSON form once cosmic carries a decoder",
  })))
  assert(Fs.write(root .. "/b.sh", text({ "# TODO: replace with a Teal script" })))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local all = assert(todos.list(handle.db, root)).todos
  local line_of: mut {integer:string} = {}
  for _, todo in ipairs(all) do
    line_of[todo.id] = todo.file .. ":" .. tostring(todo.line)
  end
  local function found(query: string): {string}
    local ranks = assert(todos.search(handle.db, query))
    -- The ranks run 1 to the count, so the lines come in rank order.
    local ids: mut {integer} = {}
    for id in pairs(ranks) do
      ids[#ids + 1] = id
    end
    table.sort(ids, function(a: integer, b: integer): boolean
      return assert(ranks[a]) < assert(ranks[b])
    end)
    local out: mut {string} = {}
    for _, id in ipairs(ids) do
      out[#out + 1] = assert(line_of[id])
    end
    return out
  end
  local hits = found("ftruncate")
  assert(#hits == 1 and hits[1] == "a.tl:1", table.concat(hits, " "))
  hits = found("ftrunc*")
  assert(#hits == 1 and hits[1] == "a.tl:1", table.concat(hits, " "))
  hits = found("\"cosmic carries\"")
  assert(#hits == 1 and hits[1] == "a.tl:3", table.concat(hits, " "))
  hits = found("decoder OR teal")
  assert(#hits == 2, table.concat(hits, " "))
  -- Not FTS5 syntax: its words, every one required.
  hits = found("cosmic.sys")
  assert(#hits == 1 and hits[1] == "a.tl:1", table.concat(hits, " "))
  assert(#found("nowhere") == 0)

  -- The index follows the rows it is built over.
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: something else" })))
  assert(work.stage(handle, { own = false }))
  local function count(query: string): integer
    local n = 0
    for _ in pairs((assert(todos.search(handle.db, query)))) do
      n = n + 1
    end
    return n
  end
  assert(count("ftruncate") == 0)
  assert(count("else") == 1)
  assert(handle.db:exec("INSERT INTO todos_fts (todos_fts) VALUES ('integrity-check')"))
  assert(work.close(handle))
  assert(Fs.remove_tree(root))
end

local function test_a_path_naming_the_tree_or_a_directory_in_it_is_a_path()
  local made = assert(Fs.mkdtemp("cosmic-todos-test-"))
  local root = assert(Fs.absolute(made))
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/core"))
  assert(Fs.write(root .. "/internal/build/a.tl", ""))
  -- Which of internal/build/a.tl and core/b.tl the paths hold, then the words.
  local function split(argv: {string}): string
    local split_up = todos.arguments(root, argv)
    local held: mut {string} = {}
    for _, file in ipairs({ "internal/build/a.tl", "core/b.tl" }) do
      if narrow.holds(split_up.paths, file) then
        held[#held + 1] = file
      end
    end
    return table.concat(held, ",") .. "|" .. table.concat(split_up.words, ",")
  end
  local both = "internal/build/a.tl,core/b.tl"
  local record Split
    held: string
    argv: {string}
  end
  local cases: {Split} = {
    -- The tree itself, however written, holds everything.
    { held = both .. "|", argv = { "." } },
    { held = both .. "|", argv = { "./" } },
    { held = both .. "|", argv = { root } },
    { held = both .. "|", argv = { ".", "internal" } },
    { held = both .. "|ftruncate", argv = { ".", "ftruncate" } },
    -- A directory or file in it, however written, holds what is under it.
    { held = "internal/build/a.tl|", argv = { "internal/build" } },
    { held = "internal/build/a.tl|", argv = { "./internal/build/" } },
    { held = "core/b.tl|", argv = { "internal/build/../../core" } },
    { held = "core/b.tl|", argv = { root .. "/core" } },
    { held = "internal/build/a.tl|", argv = { "internal/build/a.tl" } },
    -- A name nothing has is words; so is the empty word.
    { held = both .. "|ftruncate,cosmic.sys", argv = { "ftruncate", "cosmic.sys" } },
    { held = both .. "|", argv = { "" } },
    -- A place outside the tree is a path all the same, holding nothing.
    { held = "|", argv = { ".." } },
  }
  for _, case in ipairs(cases) do
    local got = split(case.argv)
    assert(got == case.held, table.concat(case.argv, " ") .. ": " .. got)
  end
  assert(#todos.arguments(root, { "" }).words == 1)
  assert(Fs.remove_tree(root))
end

--- `cosmic todos` in a tree whose working database is of another
--- schema, which no run holds, makes it again as a build does and lists
--- the tree's TODOs, rather than refusing it as one another run may be
--- using.
local function test_todos_makes_a_free_database_of_another_schema_again(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: listed all the same" })))
  local made = assert(work.open(root))
  assert(made.db:run("UPDATE meta SET value = 'another' WHERE key = 'schema'"))
  assert(work.close(made))
  local result = invoke.run({ "todos", "list" }, { cwd = root,
    env = { COSMIC_BUILD_CACHE = "0", COSMIC_BUILD_HOME = assert(Env.get("COSMIC_BUILD_HOME")) } })
  assert(result.code == 0, result.stdout .. result.stderr)
  assert(result.stdout:find("a.tl:1: ", 1, true), result.stdout .. result.stderr)
end

--- `cosmic todos` of an older tool than the one that made the working
--- database lists no TODO and leaves the file, and `todos add` still logs
--- the item.
local function test_todos_leaves_a_database_of_a_newer_schema(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root))
  assert(Fs.mkdirs(tmp .. "/overlay"))
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: never listed" })))
  local made = assert(work.open(root))
  assert(made.db:run("UPDATE meta SET value = '99999' WHERE key = 'schema'"))
  local path = made.dir .. "/build.db"
  assert(work.close(made))
  local env = { COSMIC_BUILD_CACHE = "0", COSMIC_BUILD_HOME = assert(Env.get("COSMIC_BUILD_HOME")) }
  local listed = invoke.run({ "todos", "list" }, { cwd = root, env = env })
  assert(listed.code == 5, tostring(listed.code) .. ": " .. listed.stdout .. listed.stderr)
  assert(listed.stderr:find("a newer tool wrote it", 1, true), listed.stderr)
  assert(not listed.stdout:find("a.tl", 1, true), listed.stdout)
  local added = invoke.run({ "todos", "--overlay", tmp .. "/overlay", "add", "--title", "json-skip-bom", "--area", "json",
    "--source", "a test", "--what", "Decode skips a UTF-8 BOM at the start.",
    "--why", "Files from Windows tools start with one.", "--check", "cosmic/json_test.tl decodes a BOM file" },
    { cwd = root, env = env })
  assert(added.code == 0, added.stdout .. added.stderr)
  local db = assert(Sqlite.open(path))
  local schema = assert(db:rows("SELECT value FROM meta WHERE key = 'schema'"))
  assert(db:close())
  assert(assert(schema[1]):text(1) == "99999", "a database of a newer schema was made again")
end

--- `cosmic todos` in a tree whose working database is of another schema
--- and held by another run refuses it, reading none of it: it may be
--- another tool's rows, and what that run commits is not this tool's to
--- read.
local function test_todos_refuses_a_held_database_of_another_schema(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: never listed" })))
  local made = assert(work.open(root))
  assert(made.db:run("UPDATE meta SET value = 'another' WHERE key = 'schema'"))
  local path = made.dir .. "/build.db"
  assert(work.close(made))
  local held = assert(Sqlite.open(path, { writable = true }))
  assert(held:exec("BEGIN IMMEDIATE"))
  local result = invoke.run({ "todos", "list" }, { cwd = root,
    env = { COSMIC_BUILD_CACHE = "0", COSMIC_BUILD_HOME = assert(Env.get("COSMIC_BUILD_HOME")) } })
  assert(held:exec("ROLLBACK"))
  assert(held:close())
  assert(result.code == 5, tostring(result.code) .. ": " .. result.stdout .. result.stderr)
  assert(result.stderr:find("another tool's", 1, true), result.stderr)
  assert(not result.stdout:find("a.tl", 1, true), result.stdout)
end

--- `cosmic todos` in a tree whose working database another run holds
--- reads what that run last committed where this tool's code staged it,
--- and lists none of it where another tool's code did
--- ([`work.other_code`]), saying so: the lock is no reason not to read,
--- the other code is.
local function test_todos_reads_a_held_database_only_where_its_own_code_staged_it(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: listed while held" })))
  local env = { COSMIC_BUILD_CACHE = "0", COSMIC_BUILD_HOME = assert(Env.get("COSMIC_BUILD_HOME")) }
  local staged = invoke.run({ "todos", "list" }, { cwd = root, env = env })
  assert(staged.code == 0, staged.stdout .. staged.stderr)
  local made = assert(work.open(root))
  local path = made.dir .. "/build.db"
  assert(work.close(made))
  local held = assert(Sqlite.open(path, { writable = true }))
  assert(held:exec("BEGIN IMMEDIATE"))
  local own = invoke.run({ "todos", "list" }, { cwd = root, env = env })
  assert(held:exec("ROLLBACK"))
  assert(own.code == 0, tostring(own.code) .. ": " .. own.stdout .. own.stderr)
  assert(own.stdout:find("a.tl:1: ", 1, true), own.stdout .. own.stderr)
  assert(held:exec("UPDATE meta SET value = 'another tool' WHERE key = 'staged_by'"))
  assert(held:exec("BEGIN IMMEDIATE"))
  local other = invoke.run({ "todos", "list" }, { cwd = root, env = env })
  assert(held:exec("ROLLBACK"))
  assert(held:close())
  assert(other.code == 5, tostring(other.code) .. ": " .. other.stdout .. other.stderr)
  assert(other.stderr:find("was staged by the tool of boot hash another tool", 1, true), other.stderr)
  assert(not other.stdout:find("a.tl", 1, true), other.stdout)
end

--- `cosmic todos` names a command, and `--overlay DIR` brings a folder of JSON items beside the tree's TODOs: `add` writes
--- there, `list` shows them after the TODOs, and `$TODO_DIR` is the folder where none is given.
local function test_todos_takes_a_command_and_an_overlay_of_items(tmp: string)
  local root = tmp .. "/tree"
  local overlay = tmp .. "/overlay"
  assert(Fs.mkdirs(root))
  assert(Fs.mkdirs(overlay))
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: tidy the data reader once the pin moves" })))
  local env = { COSMIC_BUILD_CACHE = "0", COSMIC_BUILD_HOME = assert(Env.get("COSMIC_BUILD_HOME")) }
  local bare = invoke.run({ "todos" }, { cwd = root, env = env })
  local alone = invoke.run({ "todos", "list" }, { cwd = root, env = env })
  assert(alone.code == 0 and alone.stdout:find("a.tl:1: ", 1, true) ~= nil, alone.stdout .. alone.stderr)
  assert(bare.code == 0 and bare.stdout == alone.stdout, bare.stdout .. bare.stderr)
  local oldest = invoke.run({ "todos", "--oldest" }, { cwd = root, env = env })
  assert(oldest.code == 0 and oldest.stdout == alone.stdout, oldest.stdout .. oldest.stderr)
  local json = invoke.run({ "todos", "--json" }, { cwd = root, env = env })
  assert(json.code == 0 and json.stdout:find('^{"last":1,"line":1,"path":"a.tl","text":"[^\n]+"}\n$') ~= nil,
    json.stdout .. json.stderr)
  for _, word in ipairs({ "list", "a.tl" }) do
    local late = invoke.run({ "todos", "--oldest", word }, { cwd = root, env = env })
    assert(late.code == 2 and late.stdout == "" and late.stderr:find("name the command first", 1, true) ~= nil, late.stderr)
  end
  local mistyped = invoke.run({ "todos", "--oldset" }, { cwd = root, env = env })
  assert(mistyped.code == 2 and mistyped.stderr:find("no such option: --oldset; did you mean --oldest?", 1, true) ~= nil,
    mistyped.stderr)
  local added = invoke.run({ "todos", "--overlay", overlay, "add", "--title", "json-skip-bom", "--area", "json",
    "--source", "a test", "--what", "Decode skips a UTF-8 BOM at the start.",
    "--why", "Files from Windows tools start with one.", "--check", "cosmic/json_test.tl decodes a BOM file" },
    { cwd = root, env = env })
  assert(added.code == 0, added.stdout .. added.stderr)
  local listed = invoke.run({ "todos", "--overlay", overlay, "list" }, { cwd = root, env = env })
  assert(listed.code == 0 and listed.stdout:find("a.tl:1: ", 1, true) ~= nil and
      listed.stdout:find("json-skip-bom", 1, true) ~= nil, listed.stdout .. listed.stderr)
  -- A check that names a file the tree lacks is listed with where the file is; one that names a file it has is not.
  assert(Fs.mkdirs(root .. "/cosmic/json"))
  assert(Fs.write(root .. "/cosmic/json/json_test.tl", ""))
  local kept = invoke.run({ "todos", "--overlay", overlay, "add", "--title", "sandbox-hold-ports", "--area", "sandbox",
    "--source", "a test", "--what", "Hold every listening socket until its worker ends.",
    "--why", "Another process may take one meanwhile.", "--check", "cosmic/json/json_test.tl passes" },
    { cwd = root, env = env })
  assert(kept.code == 0, kept.stdout .. kept.stderr)
  local stale = invoke.run({ "todos", "--overlay", overlay, "items", "--stale-check" }, { cwd = root, env = env })
  assert(stale.code == 0 and stale.stdout:find("json-skip-bom", 1, true) ~= nil and
      stale.stdout:find("cosmic/json_test.tl; the tree has cosmic/json/json_test.tl", 1, true) ~= nil and
      stale.stdout:find("sandbox-hold-ports", 1, true) == nil, stale.stdout .. stale.stderr)
  -- With `--json` the items are left out, so a search that finds no TODO finds nothing.
  local lines = invoke.run({ "todos", "--overlay", overlay, "list", "--json" }, { cwd = root, env = env })
  assert(lines.code == 0 and lines.stdout == json.stdout, lines.stdout .. lines.stderr)
  local nothing = invoke.run({ "todos", "--overlay", overlay, "list", "--json", "windows" }, { cwd = root, env = env })
  assert(nothing.code == 1 and nothing.stdout == "", nothing.stdout .. nothing.stderr)
  -- With no overlay, the TODOs alone are listed.
  assert(alone.stdout:find("json-skip-bom", 1, true) == nil, alone.stdout)
  local through_env = invoke.run({ "todos", "list" }, { cwd = root,
    env = { COSMIC_BUILD_CACHE = "0", COSMIC_BUILD_HOME = assert(Env.get("COSMIC_BUILD_HOME")), TODO_DIR = overlay } })
  assert(through_env.stdout:find("json-skip-bom", 1, true) ~= nil, through_env.stdout .. through_env.stderr)
end

--- A command's own `--help` is its text, not the top-level one; a
--- recorded git output under testdata/todos_git/ is not listed.
local function test_a_command_has_its_own_help_and_fixtures_are_not_listed(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root .. "/testdata/todos_git"))
  assert(Fs.write(root .. "/a.tl", text({ "-- TODO: tidy the data reader once the pin moves" })))
  assert(Fs.write(root .. "/testdata/todos_git/b.tl", text({ "-- TODO: a recorded line, not a real one" })))
  local env = { COSMIC_BUILD_CACHE = "0", COSMIC_BUILD_HOME = assert(Env.get("COSMIC_BUILD_HOME")) }
  local listed = invoke.run({ "todos", "list" }, { cwd = root, env = env })
  assert(listed.code == 0 and listed.stdout:find("a.tl:1: ", 1, true) ~= nil and
      listed.stdout:find("recorded line", 1, true) == nil, listed.stdout .. listed.stderr)
  local topic = invoke.run({ "todos", "--overlay", tmp, "help", "finding" }, { cwd = root, env = env })
  assert(topic.code == 0 and topic.stdout:find("finding", 1, true) ~= nil, topic.stdout .. topic.stderr)
  local code = invoke.run({ "todos", "code", "--help" }, { cwd = root, env = env })
  assert(code.code == 0 and code.stdout:find("usage: cosmic todos code", 1, true) ~= nil, code.stdout .. code.stderr)
end
