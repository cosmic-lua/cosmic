--- `check-islands` type-checks each file internal/ci/bootstrap-files.txt lists alone, names the ones the
--- running driver's Teal refuses, and refuses a list that is stale or a run of the pinned binary nothing names.
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Islands = require("internal.ci.islands")
local Test = require("cosmic.test")

-- The check starts the running driver again, as build_paths_test does.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- A checkout at `tmp` holding the files `files` (path to text), with a pin.
local function checkout(tmp: string, given: {string:string}): string
  local root = tmp .. "/checkout"
  assert(Fs.mkdirs(root .. "/internal/ci"))
  local files: mut {string:string} = {}
  for path, text in pairs(given) do
    files[path] = text
  end
  files["internal/ci/cosmic-driver.pin"] = "0123456789abcdef0123456789abcdef01234567\nurl\ndigest\n"
  for path, text in pairs(files) do
    assert(Fs.mkdirs(root .. "/" .. (path:match("^(.*)/[^/]*$") or "")))
    assert(Fs.write(root .. "/" .. path, text))
  end
  return root
end

--- The list is one path a line: comments, a CR, white space and blank lines are not paths.
local function test_the_list_is_one_path_a_line_without_comments_or_white_space()
  local paths = Islands.paths("# why\n\ninternal/build/a.tl  # trailing\r\n  internal/build/b.tl \n\t\ninternal/ci/\n# internal/build/c.tl\n")
  assert(#paths == 3 and paths[1] == "internal/build/a.tl" and paths[2] == "internal/build/b.tl" and paths[3] == "internal/ci/",
    table.concat(paths, ","))
end

--- internal/build/paths.tl is run by the driver's own path (the build directory's resolver), so the list must name it.
local function test_the_resolver_of_the_build_directory_must_be_listed(tmp: string)
  local root = checkout(tmp, { ["internal/ci/bootstrap-files.txt"] = "internal/build/zig.tl\n", ["internal/build/zig.tl"] = "return 1\n", ["internal/build/paths.tl"] = "return 1\n" })
  local files, why = Islands.files(root)
  assert(files == nil and why:find("internal/build/paths.tl is run on the pinned release's binary", 1, true) == 1, tostring(why))
  assert(Fs.write(root .. "/internal/ci/bootstrap-files.txt", "internal/build/zig.tl\ninternal/build/paths.tl\n"))
  assert(Islands.files(root) ~= nil)
end

--- A clean script passes and a script the grammar refuses fails by name, with the compiler's complaint: a syntax
--- error and a type error. A script is checked, not run, however it behaves when run.
local function test_a_script_is_checked_and_not_run(tmp: string)
  local marker = tmp .. "/ran"
  local root = checkout(tmp, {
    ["internal/build/ok.tl"] = 'local Fs = require("cosmic.fs")\nassert(Fs.write("' .. marker .. '", "ran"))\nreturn function(_: {string}): integer return 0 end\n',
    ["internal/build/syntax.tl"] = "local x: integer =\n",
    ["internal/build/typed.tl"] = 'local x: integer = "a"\nprint(x)\n',
    ["internal/build/crash.tl"] = 'error("no such module")\n',
    ["internal/build/exits.tl"] = "return function(_: {string}): integer return 7 end\n",
  })
  local report = Islands.check(root, { "internal/build/ok.tl", "internal/build/syntax.tl", "internal/build/typed.tl", "internal/build/crash.tl", "internal/build/exits.tl" }, Env.all())
  local complaints, checked = report.complaints, report.checked
  assert(checked == 5, tostring(checked))
  assert(#complaints == 2, table.concat(complaints, "\n"))
  local syntax, typed = assert(complaints[1]), assert(complaints[2])
  assert(syntax:find("internal/build/syntax.tl (listed in internal/ci/bootstrap-files.txt): ", 1, true) == 1, syntax)
  assert(syntax:find("internal/build/syntax.tl:2:", 1, true) ~= nil, syntax)
  assert(typed:find("internal/build/typed.tl (listed in internal/ci/bootstrap-files.txt): ", 1, true) == 1, typed)
  assert(typed:find("(not_assignable)", 1, true) ~= nil, typed)
  assert(typed:find("use only APIs of the pinned release, or move the pin", 1, true) ~= nil, typed)
  assert(assert(Fs.status(marker)).exists == false, "a script was run")
end

--- A script the grammar's checker refuses and the fork's would let by is the point of the check: a write to a
--- view.
local function test_a_write_to_a_view_is_a_complaint(tmp: string)
  local root = checkout(tmp, {
    ["internal/build/view.tl"] = 'local lines: {string} = {}\nlines[#lines + 1] = "x"\nprint(#lines)\n',
  })
  local report = Islands.check(root, { "internal/build/view.tl" }, Env.all())
  assert(#report.complaints == 1 and assert(report.complaints[1]):find("(view_written)", 1, true) ~= nil,
    table.concat(report.complaints, "\n"))
end

--- The list is read, and an entry whose file is gone is refused, so that the list cannot rot.
local function test_a_stale_entry_is_refused(tmp: string)
  local root = checkout(tmp, {
    ["internal/ci/bootstrap-files.txt"] = "# why\ninternal/build/zig.tl\ninternal/build/paths.tl\ninternal/build/gone.tl\n",
    ["internal/build/zig.tl"] = "return 1\n", ["internal/build/paths.tl"] = "return 1\n",
  })
  local files, why = Islands.files(root)
  assert(files == nil, "a stale entry was accepted")
  assert(why:find("internal/ci/bootstrap-files.txt lists internal/build/gone.tl, which is not in the checkout: remove the stale entry", 1, true) == 1, why)
  assert(Fs.write(root .. "/internal/ci/bootstrap-files.txt", "internal/build/zig.tl\ninternal/build/paths.tl\n"))
  local listed = assert(Islands.files(root))
  assert(#listed == 2 and listed[1] == "internal/build/zig.tl")
end

--- B1: a `standalone(` call of internal/build/zig.tl runs a file on the pinned binary, which the list must hold; one whose file is
--- not a string literal on its line (the name on the next line, or in a variable) is refused, every call site being
--- counted, and a comment is no call.
local function test_the_calls_of_zig_are_listed_and_all_read(tmp: string)
  local root = checkout(tmp, {
    ["internal/ci/bootstrap-files.txt"] = "internal/build/zig.tl\ninternal/build/paths.tl\n",
    ["internal/build/paths.tl"] = "return 1\n",
    ["internal/build/zig.tl"] = "-- standalone(root, \"internal/build/x.tl\", words)\nlocal function standalone(a: string)\nend\nstandalone(root, \"internal/build/fetch.tl\", w)\n",
  })
  local files, why = Islands.files(root)
  assert(files == nil, "a run not listed was accepted")
  assert(why:find("internal/build/fetch.tl is run on the pinned release's binary", 1, true) == 1, why)
  local forms = {
    'local r = standalone(root,\n  "internal/build/fetch.tl", words)\n',
    'local script = "internal/build/fetch.tl"\nlocal r = standalone(root, script, words)\n',
  }
  for _, form in ipairs(forms) do
    assert(Fs.write(root .. "/internal/build/zig.tl", form))
    files, why = Islands.files(root)
    assert(files == nil, "a call that is not read was accepted: " .. form)
    assert(why:find("^internal/build/zig.tl:%d+: calls standalone%( with a file that is not a string literal") ~= nil, why)
  end
end

--- A project of `internal/ci/` the release's check refuses is named, with its findings, and a listed file that is not
--- clean is named by `check`.
local function test_the_release_checks_all_of_ci(tmp: string)
  local root = checkout(tmp, { ["internal/ci/run_local.tl"] = "this is not Teal (", ["internal/ci/fine.tl"] = "local record Fine\nend\nreturn Fine\n" })
  local report = Islands.check(root, { "internal/ci/run_local.tl" }, Env.all())
  assert(report.checked == 1 and #report.complaints == 1, table.concat(report.complaints, "\n"))
  assert(Islands.project(root, Env.all()) ~= nil, "a internal/ci/ the release refuses was accepted")
  assert(Fs.write(root .. "/internal/ci/run_local.tl", "local record Local\nend\nreturn Local\n"))
  local clean = Islands.project(root, Env.all())
  assert(clean == nil, tostring(clean))
  assert(Fs.write(root .. "/internal/ci/unrequired.tl", "local x: integer = \"a\"\nreturn x\n"))
  local refused = assert(Islands.project(root, Env.all()))
  assert(refused:find("unrequired.tl:1:", 1, true) ~= nil, refused)
end

--- The release compiles the standard library's files of the seed, and no other: one it cannot read is named, and one
--- with a type error alone is not refused, as a boot does not refuse it.
local function test_the_release_compiles_the_library_a_boot_starts_from(tmp: string)
  local root = checkout(tmp, {
    ["internal/build/seed.txt"] = "cosmic/one.tl\ninternal/cosmic/two.tl\nlang/three.tl\n",
    ["cosmic/one.tl"] = "local one: integer = \"a\"\nreturn one\n", ["internal/cosmic/two.tl"] = "return 2\n",
    ["lang/three.tl"] = "local three =\n",
  })
  local clean = Islands.library(root, Env.all())
  assert(clean == nil, tostring(clean))
  assert(Fs.write(root .. "/internal/cosmic/two.tl", "local two =\n"))
  local refused = assert(Islands.library(root, Env.all()))
  assert(refused:find("internal/cosmic/two.tl:", 1, true) ~= nil, refused)
end

--- A script that type-checks.
local function clean(): string
  return 'print("usage")\nreturn function(_: {string}): integer\n  return 0\nend\n'
end

--- A listed file that is not there is no clean file: the check says why it stopped, though it said no finding.
local function test_a_listed_file_that_is_missing_is_a_complaint(tmp: string)
  local root = checkout(tmp, {})
  local report = Islands.check(root, { "internal/build/missing.tl" }, Env.all())
  assert(#report.complaints == 1, table.concat(report.complaints, "\n"))
  local missing = assert(report.complaints[1])
  assert(missing:find("internal/build/missing.tl (listed in internal/ci/bootstrap-files.txt): its check exited 5, not 0: ", 1, true) == 1, missing)
  assert(missing:find("No such file or directory", 1, true) ~= nil, missing)
end

--- Each refusal and the pass, through the command.
local function test_the_command_fails_for_a_refused_script_a_stale_entry_and_a_missing_list(tmp: string)
  local root = checkout(tmp, {
    ["internal/ci/bootstrap-files.txt"] = "internal/build/zig.tl\ninternal/build/patch.tl\neval/result.tl\ninternal/build/paths.tl\n",
    ["internal/build/paths.tl"] = clean(),
    ["internal/build/zig.tl"] = 'local note = \'standalone(root, "internal/build/patch.tl", args)\'\nprint(note)\n' .. clean(),
    ["internal/build/patch.tl"] = clean(),
    ["eval/result.tl"] = clean(),
  })
  assert(Islands.verdict(root) == 0)
  assert(Fs.write(root .. "/internal/build/zig.tl", "return\n  =\n"))
  assert(Islands.verdict(root) == 1)
  assert(Fs.write(root .. "/internal/build/zig.tl", clean()))
  assert(Fs.write(root .. "/internal/ci/bootstrap-files.txt", "internal/build/zig.tl\ninternal/build/paths.tl\ninternal/build/gone.tl\n"))
  assert(Islands.verdict(root) == 1)
  assert(Fs.remove(root .. "/internal/ci/bootstrap-files.txt"))
  assert(Islands.verdict(root) == 1)
  assert(Fs.write(root .. "/internal/ci/bootstrap-files.txt", "internal/build/zig.tl\ninternal/build/paths.tl\n"))
  assert(Fs.remove(root .. "/internal/ci/cosmic-driver.pin"))
  assert(Islands.verdict(root) == 2)
end

--- A binary whose sha256 is not the pin's is named as not the pinned release, with how to fetch it; the pinned one,
--- a pin with no digest, and a binary that cannot be read say nothing.
local function test_a_driver_that_is_not_the_pinned_release_is_named(tmp: string)
  local binary = tmp .. "/cosmic"
  assert(Fs.write(binary, "stale bytes"))
  local digest = "0b1d6b5f7c8a1f3d2e4a5b6c7d8e9f00112233445566778899aabbccddeeff00"
  local pin = "d1ed75d8\nhttps://example.test/cosmic\n" .. digest .. "\n"
  local said = Islands.unpinned(binary, pin)
  assert(said:find("is not the pinned release (sha256 0b1d6b5f7c8a)", 1, true) ~= nil, said)
  assert(said:find("bin/cosmic-bootstrap", 1, true) ~= nil, said)
  local own = "d1ed75d8\nurl\n" .. Hash.hex_sha256("stale bytes") .. "\n"
  assert(Islands.unpinned(binary, own) == "")
  assert(Islands.unpinned(binary, "d1ed75d8\nurl\n") == "")
  assert(Islands.unpinned(tmp .. "/missing", pin) == "")
end
