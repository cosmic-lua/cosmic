local Code = require("internal.build.todo_code")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Items = require("internal.build.todo_items_cli").run
local Test = require("cosmic.test")

--- Nothing beyond its closure: the tests write only to their own temp folders.
Test.policy{}

local ADD = {
  "add", "--title", "json-skip-bom", "--area", "json", "--source", "a test",
  "--what", "Decode skips a UTF-8 BOM at the start.",
  "--why", "Files from Windows tools start with one.",
  "--check", "cosmic/json_test.tl decodes a BOM file",
}

local function with_dir(dir: string, words: {string}): {string}
  local argv: mut {string} = { "add", "--overlay", dir }
  for index = 2, #words do
    argv[#argv + 1] = words[index]
  end
  return argv
end

local function test_items_add_list_show_and_done()
  local dir = assert(Fs.mkdtemp("items-cli-"))
  assert(Items(with_dir(dir, ADD)) == 0)
  assert(Items({ "items", "--overlay", dir }) == 0)
  assert(Items({ "show", "--overlay", dir, "json-skip-bom" }) == 0)
  assert(Items({ "search", "--overlay", dir, "BOM" }) == 0)
  assert(Items({ "done", "--overlay", dir, "--ref", "#1", "json-skip-bom" }) == 0)
  -- A second stamp is refused, not repeated.
  assert(Items({ "done", "--overlay", dir, "--ref", "#1", "json-skip-bom" }) ~= 0)
end

local function test_unpick_lets_a_pick_go_and_says_why()
  local dir = assert(Fs.mkdtemp("items-cli-"))
  assert(Items(with_dir(dir, ADD)) == 0)
  assert(Items({ "unpick", "--overlay", dir, "--why", "the thread ended", "json-skip-bom" }) ~= 0)
  assert(Items({ "pick", "--overlay", dir, "--by", "a thread", "json-skip-bom" }) == 0)
  assert(Items({ "unpick", "--overlay", dir, "--why", "short", "json-skip-bom" }) ~= 0)
  assert(Items({ "unpick", "--overlay", dir, "--why", "two\nlines here", "json-skip-bom" }) ~= 0)
  assert(Items({ "unpick", "--overlay", dir, "--why", "the thread ended", "json-skip-bom" }) == 0)
  local body = assert(Fs.read(dir .. "/items/json-skip-bom.json"))
  assert(body:find("picked_at", 1, true) == nil and body:find("picked_by", 1, true) == nil, body)
  assert(body:find("held by a thread): the thread ended", 1, true) ~= nil, body)
  -- It can be picked again.
  assert(Items({ "pick", "--overlay", dir, "--by", "another thread", "json-skip-bom" }) == 0)
  -- A done item keeps its pick; so does a missing title.
  assert(Items({ "done", "--overlay", dir, "--ref", "#1", "json-skip-bom" }) == 0)
  assert(Items({ "unpick", "--overlay", dir, "--why", "the thread ended", "json-skip-bom" }) == Flags.FAILED)
  assert(Items({ "unpick", "--overlay", dir, "--why", "the thread ended", "no-such-item" }) == Flags.FAILED)
end

local function test_items_refuses_a_near_duplicate_and_an_unknown_command()
  local dir = assert(Fs.mkdtemp("items-cli-"))
  assert(Items(with_dir(dir, ADD)) == 0)
  assert(Items(with_dir(dir, ADD)) ~= 0)
  assert(Items({ "nope" }) ~= 0)
  -- A bare add is refused by the field checks, not one missing flag at a time.
  assert(Items({ "add", "--overlay", dir }) == Flags.REFUSED)
end

local function a_tree(): function(): ({Code.Row}) | (nil, string)
  return function(): ({Code.Row}) | (nil, string)
    return Code.rows({
      { path = "internal/build/x.tl", line = 4, text = "split the boot once the pin moves to a release", date = "2026-01-01", commit = "abc" },
      { path = "internal/build/y.tl", line = 9, text = "tidy the other thing", date = "2026-02-01", commit = "def" },
    })
  end
end

local function test_items_promote_tracks_a_code_todo_and_check_follows_it()
  local dir = assert(Fs.mkdtemp("items-cli-"))
  local rows = a_tree()()
  assert(rows ~= nil and rows[1] ~= nil)
  local key = rows[1].key
  local tree = a_tree()
  assert(Items({ "promote", "--overlay", dir, "--title", "build-split-boot", "--area", "build", key }, tree) == 0)
  -- A second promote of the same TODO is refused.
  assert(Items({ "promote", "--overlay", dir, "--title", "build-split-boot-again", "--area", "build", key }, tree) ~= 0)
  assert(Items({ "code", "--overlay", dir, "--unlogged" }, tree) == 0)
  assert(Items({ "code", "--overlay", dir, "--pin" }, tree) == 0)
  assert(Items({ "code", "--overlay", dir, "--logged" }, tree) == 0)
  assert(Items({ "code", "--overlay", dir, "internal/build/x.tl:5" }, tree) == 0)
  assert(Items({ "show", "--overlay", dir, "build-split-boot" }, tree) == 0)
  assert(Items({ "search", "--overlay", dir, "boot" }, tree) == 0)
  -- Nothing drifted yet.
  assert(Items({ "code", "--overlay", dir, "--check" }, tree) == 0)
  -- The TODO goes from the tree while its item is open: that is drift.
  local gone = function(): ({Code.Row}) | (nil, string)
    return Code.rows({ { path = "internal/build/y.tl", line = 9, text = "tidy the other thing", date = "2026-02-01", commit = "def" } })
  end
  assert(Items({ "code", "--overlay", dir, "--check" }, gone) ~= 0)
end

local function test_relink_follows_a_changed_todo_and_triage_unblocks()
  local dir = assert(Fs.mkdtemp("items-cli-"))
  local rows = a_tree()()
  assert(rows ~= nil and rows[1] ~= nil)
  local tree = a_tree()
  assert(Items({ "promote", "--overlay", dir, "--title", "build-split-boot", "--area", "build", rows[1]!.key }, tree) == 0)
  local edited = function(): ({Code.Row}) | (nil, string)
    return Code.rows({ { path = "internal/build/x.tl", line = 4, text = "split the boot once the pin moves to a newer release", date = "2026-01-01", commit = "abc" } })
  end
  assert(Items({ "code", "--overlay", dir, "--check" }, edited) ~= 0)
  -- A key the tree does not have is refused; no key means the changed TODO.
  assert(Items({ "relink", "--overlay", dir, "--to", "internal/build/x.tl#0000000000", "build-split-boot" }, edited) ~= 0)
  assert(Items({ "relink", "--overlay", dir, "build-split-boot" }, edited) == 0)
  assert(Items({ "code", "--overlay", dir, "--check" }, edited) == 0)
  -- --relink does the same inside the check, and needs --check.
  assert(Items({ "code", "--overlay", dir, "--relink" }, edited) ~= 0)
  -- Blockers: set, list, clear.
  assert(Items({ "triage", "--overlay", dir, "--group", "tooling-meta", "--impact", "2", "--effort", "S", "--blocked-by", "#9", "build-split-boot" }) == 0)
  assert(Items({ "items", "--overlay", dir, "--blocked" }) == 0)
  assert(Items({ "triage", "--overlay", dir, "--unblock", "--blocked-by", "#9", "build-split-boot" }) ~= 0)
  assert(Items({ "triage", "--overlay", dir, "--unblock", "build-split-boot" }) == 0)
  assert(Items({ "triage", "--overlay", dir, "--unblock", "build-split-boot" }) == Flags.FAILED)
end

local function test_relink_follows_a_todo_to_another_file()
  local dir = assert(Fs.mkdtemp("items-cli-"))
  local first = a_tree()()
  assert(first ~= nil and first[1] ~= nil and first[2] ~= nil)
  local tree = a_tree()
  assert(Items({ "promote", "--overlay", dir, "--title", "build-split-boot", "--area", "build", first[1]!.key }, tree) == 0)
  assert(Items({ "promote", "--overlay", dir, "--title", "build-tidy-other", "--area", "build", "--distinct", "another TODO", first[2]!.key }, tree) == 0)
  -- Both files moved; the text stayed.
  local moved = function(): ({Code.Row}) | (nil, string)
    return Code.rows({
      { path = "cmd/cosmic/x.tl", line = 4, text = first[1]!.text, date = "2026-01-01", commit = "abc" },
      { path = "internal/ci/y.tl", line = 9, text = first[2]!.text, date = "2026-02-01", commit = "def" },
    })
  end
  assert(Items({ "code", "--overlay", dir, "--check" }, moved) ~= 0)
  assert(Items({ "relink", "--overlay", dir, "build-split-boot" }, moved) == 0)
  assert(Items({ "code", "--overlay", dir, "--check", "--relink" }, moved) == 0)
  assert(Items({ "code", "--overlay", dir, "--check" }, moved) == 0)
end

local function test_two_items_never_follow_one_todo()
  local dir = assert(Fs.mkdtemp("items-cli-"))
  local first = a_tree()()
  assert(first ~= nil and first[1] ~= nil and first[2] ~= nil)
  local tree = a_tree()
  assert(Items({ "promote", "--overlay", dir, "--title", "build-split-boot", "--area", "build", first[1]!.key }, tree) == 0)
  assert(Items({ "promote", "--overlay", dir, "--title", "build-tidy-other", "--area", "build", "--distinct", "another TODO", first[2]!.key }, tree) == 0)
  -- The first TODO is edited to read like the second's neighbor; the second item's TODO stays.
  local edited = function(): ({Code.Row}) | (nil, string)
    return Code.rows({
      { path = "internal/build/x.tl", line = 4, text = "split the boot once the pin moves to a newer release", date = "2026-01-01", commit = "abc" },
      { path = "internal/build/y.tl", line = 9, text = "tidy the other thing", date = "2026-02-01", commit = "def" },
    })
  end
  assert(Items({ "code", "--overlay", dir, "--check", "--relink" }, edited) == 0)
  assert(Items({ "code", "--overlay", dir, "--check" }, edited) == 0)
end

local function test_items_code_needs_a_tree()
  local dir = assert(Fs.mkdtemp("items-cli-"))
  assert(Items({ "code", "--overlay", dir }) ~= 0)
end

--- `promote --file` promotes each row's TODO, triages a row that names a group, merges one that names an item, and
--- refuses a file with a row that is not one before it logs anything; a rerun finishes a row whose promote went
--- through.
local function test_promote_file_promotes_triages_and_merges_rows()
  local dir = assert(Fs.mkdtemp("items-cli-"))
  local rows = a_tree()()
  assert(rows ~= nil and rows[1] ~= nil and rows[2] ~= nil)
  local tree = a_tree()
  local function file(name: string, lines: {string}): string
    local path = dir .. "/" .. name
    assert(Fs.write(path, table.concat(lines, "\n") .. "\n"))
    return path
  end
  local boot = rows[1]!.key .. "\tbuild-split-boot\t"
  local other = rows[2]!.key .. "\tbuild-tidy-other\t\t\t\t\tbuild-split-boot"
  -- Any bad row refuses the whole file, and nothing is logged.
  for _, bad in ipairs({
      rows[1]!.key,
      rows[1]!.key .. "\tsplit-boot",
      boot .. "tooling-meta\t2",
      boot .. "tooling-meta\t9\tS",
      boot .. "tooling-meta\t2\tXL",
      boot .. "\t\t\tboot-split",
      rows[2]!.key .. "\tbuild-tidy-other\t\t\t\t\tbuild-no-such-item",
      rows[2]!.key .. "\tbuild-tidy-other\ttooling-meta\t2\tS\t\tbuild-split-boot",
  }) do
    local path = file("bad.tsv", { boot .. "tooling-meta\t2\tS\tboot-split\t", bad })
    assert(Items({ "promote", "--overlay", dir, "--file", path }, tree) == Flags.REFUSED, bad)
    assert(Fs.read(dir .. "/items/build-split-boot.json") == nil, bad)
  end
  -- A group the log does not know fails the triage after the promote went through.
  local wrong = file("wrong.tsv", {
    "key\ttitle\tgroup\timpact\teffort\tcluster\tinto",
    "  # the boot one is triaged; the other folds into it",
    boot .. "no-such-group\t2\tS\tboot-split\t",
    "",
    other,
  })
  assert(Items({ "promote", "--overlay", dir, "--file", wrong }, tree) ~= 0)
  local first = assert(Fs.read(dir .. "/items/build-split-boot.json"))
  assert(first:find("\"group_name\": *\"tooling%-meta\"") == nil, first)
  -- Fixed, the file runs again: the promoted row goes on to its triage.
  local right = file("right.tsv", { boot .. "tooling-meta\t2\tS\tboot-split\t", other })
  assert(Items({ "promote", "--overlay", dir, "--file", right }, tree) == 0)
  local kept = assert(Fs.read(dir .. "/items/build-split-boot.json"))
  assert(kept:find("\"group_name\": *\"tooling%-meta\"") ~= nil and kept:find("\"part_of\": *\"boot%-split\"") ~= nil and
      kept:find("\"effort\": *\"S\"") ~= nil, kept)
  local folded = assert(Fs.read(dir .. "/items/build-tidy-other.json"))
  assert(folded:find("dropped_at", 1, true) ~= nil, folded)
  -- --file goes alone: no key, --title or --area with it; without it, a key needs both.
  assert(Items({ "promote", "--overlay", dir, "--file", right, rows[1]!.key }, tree) == Flags.REFUSED)
  assert(Items({ "promote", "--overlay", dir, rows[1]!.key }, tree) == Flags.REFUSED)
end

--- Logs two items in a new folder, unlike enough that neither repeats the other.
local function two_items(): string
  local dir = assert(Fs.mkdtemp("items-cli-"))
  assert(Items(with_dir(dir, ADD)) == 0)
  assert(Items({ "add", "--overlay", dir, "--title", "sandbox-hold-ports", "--area", "sandbox", "--source", "a test",
    "--what", "Hold every listening socket until its worker ends.", "--why", "Another process may take one meanwhile.",
    "--check", "cosmic/gone_test.tl passes" }) == 0)
  return dir
end

local function body_of(dir: string, title: string): string
  return assert(Fs.read(dir .. "/items/" .. title .. ".json"))
end

local function test_triage_keeps_what_it_is_not_given()
  local dir = two_items()
  -- A first triage needs all three; a label does not.
  assert(Items({ "triage", "--overlay", dir, "--impact", "3", "json-skip-bom" }) == Flags.REFUSED)
  assert(Items({ "triage", "--overlay", dir, "--part-of", "g-one", "json-skip-bom", "sandbox-hold-ports" }) == 0)
  assert(body_of(dir, "sandbox-hold-ports"):find("g-one", 1, true) ~= nil)
  assert(body_of(dir, "json-skip-bom"):find("triaged_at", 1, true) == nil)
  assert(Items({ "triage", "--overlay", dir, "--group", "tooling-meta", "--impact", "3", "--effort", "S", "--note",
    "every reader meets it", "json-skip-bom" }) == 0)
  assert(Items({ "triage", "--overlay", dir, "--part-of", "g-two", "json-skip-bom" }) == 0)
  local body = body_of(dir, "json-skip-bom")
  for _, kept in ipairs({ "g-two", "tooling-meta", "\"impact\": 3", "\"effort\": \"S\"", "every reader meets it" }) do
    assert(body:find(kept, 1, true) ~= nil, kept .. " missing from " .. body)
  end
  -- "" clears.
  assert(Items({ "triage", "--overlay", dir, "--note", "", "json-skip-bom" }) == 0)
  assert(body_of(dir, "json-skip-bom"):find("triage_note", 1, true) == nil)
  -- One title that is no item leaves the others alone.
  assert(Items({ "triage", "--overlay", dir, "--part-of", "g-three", "json-skip-bom", "json-no-such" }) == Flags.FAILED)
  assert(body_of(dir, "json-skip-bom"):find("g-three", 1, true) == nil)
end

local function test_from_changes_many_or_none()
  local dir = two_items()
  local function rows(lines: {string}): string
    local path = dir .. "/rows.jsonl"
    assert(Fs.write(path, table.concat(lines, "\n") .. "\n"))
    return path
  end
  local good = "{\"title\": \"json-skip-bom\", \"group\": \"tooling-meta\", \"impact\": 2, \"effort\": \"S\", \"part_of\": \"g-one\"}"
  for _, bad in ipairs({
      "not json", "{\"part_of\": \"x\"}", "{\"title\": \"sandbox-hold-ports\"}",
      "{\"title\": \"sandbox-hold-ports\", \"label\": \"x\"}", "{\"title\": \"sandbox-hold-ports\", \"impact\": 9}",
      "{\"title\": \"sandbox-hold-ports\", \"impact\": 2}", "{\"title\": \"sandbox-hold-ports\", \"part_of\": [1]}",
      "{\"title\": \"sandbox-hold-ports\", \"part_of\": \"x\", \"blocked_by\": null}",
      "{\"title\": \"json-skip-bom\", \"note\": \"named twice\"}",
  }) do
    assert(Items({ "triage", "--overlay", dir, "--from", rows({ good, bad }) }) == Flags.REFUSED, bad)
    assert(body_of(dir, "json-skip-bom"):find("g-one", 1, true) == nil, bad)
  end
  assert(Items({ "triage", "--overlay", dir, "--from", rows({}) }) == Flags.REFUSED)
  assert(Items({ "triage", "--overlay", dir, "--from", rows({ good }), "json-skip-bom" }) == Flags.REFUSED)
  assert(Items({ "triage", "--overlay", dir, "--from", rows({ good, "", "{\"title\": \"sandbox-hold-ports\", \"part_of\": \"g-one\"}" }) }) == 0)
  assert(body_of(dir, "json-skip-bom"):find("g-one", 1, true) ~= nil and
      body_of(dir, "sandbox-hold-ports"):find("g-one", 1, true) ~= nil)
  local checked = "{\"title\": \"json-skip-bom\", \"as\": \"open\", \"evidence\": \"cosmic/json.tl:1 refuses it\"}"
  assert(Items({ "verify", "--overlay", dir, "--from", rows({ checked, "{\"title\": \"sandbox-hold-ports\", \"as\": \"maybe\", \"evidence\": \"cosmic/x.tl:1\"}" }) }) ==
      Flags.REFUSED)
  assert(body_of(dir, "json-skip-bom"):find("verified_as", 1, true) == nil)
  assert(Items({ "verify", "--overlay", dir, "--from", rows({ checked }) }) == 0)
  assert(body_of(dir, "json-skip-bom"):find("verified_as", 1, true) ~= nil)
  assert(Items({ "verify", "--overlay", dir, "json-skip-bom" }) == Flags.REFUSED)
end

local function test_stale_check_needs_the_items_tree()
  local dir = two_items()
  local root = assert(Fs.mkdtemp("items-tree-"))
  assert(Fs.mkdirs(root .. "/cosmic"))
  assert(Items({ "items", "--overlay", dir, "--stale-check" }) == Flags.UNDONE)
  -- A folder with none of the files the checks name is not the items' tree.
  assert(Items({ "items", "--overlay", dir, "--stale-check" }, nil, root) == Flags.UNDONE)
  assert(Fs.write(root .. "/cosmic/json_test.tl", ""))
  -- The one item asked for names a file that is gone; another shows that the tree is theirs.
  assert(Items({ "items", "--overlay", dir, "--stale-check", "--area", "sandbox" }, nil, root) == 0)
  assert(Items({ "items", "--overlay", dir, "--stale-check" }, nil, root) == 0)
end
