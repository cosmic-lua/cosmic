--- bin/cosmic, the checkout's entrypoint, run in a checkout of its own
--- whose bootstrap, resolver, bin/zig and tool are shell stand-ins, so
--- what is held is the entrypoint's own part: the tool it runs is the one
--- the resolver names, in the caller's directory, with the arguments and
--- exit status passed through, and a boot where there is none.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

--- The two scripts under test, and the host's programs they run: the
--- shell and the commands they call, each granted where a host has it,
--- under /bin or /usr/bin (a grant of a path a host lacks gives nothing).
Test.policy{
  grants = {
    { path = "/bin/sh", letters = "r" }, { path = "/usr/bin/sh", letters = "r" },
    { path = "/bin/dirname", letters = "r" }, { path = "/usr/bin/dirname", letters = "r" },
    { path = "/bin/basename", letters = "r" }, { path = "/usr/bin/basename", letters = "r" },
    { path = "/bin/grep", letters = "r" }, { path = "/usr/bin/grep", letters = "r" },
    { path = "/bin/sed", letters = "r" }, { path = "/usr/bin/sed", letters = "r" },
    { path = "/bin/chmod", letters = "r" }, { path = "/usr/bin/chmod", letters = "r" },
    { path = "/bin/mkdir", letters = "r" }, { path = "/usr/bin/mkdir", letters = "r" },
    { path = "/bin/cat", letters = "r" }, { path = "/usr/bin/cat", letters = "r" },
    { path = "/bin/stat", letters = "r" }, { path = "/usr/bin/stat", letters = "r" },
    { path = "/bin/mv", letters = "r" }, { path = "/usr/bin/mv", letters = "r" },

    { path = "bin/cosmic", letters = "r" },
    { path = "bin/cosmic-bootstrap", letters = "r" },
  },
  env = { "PATH" },
  requires = { "path:/bin/sh" },
}

--- A checkout at `tmp/a tree` (a space in its path, so a word split
--- anywhere shows), holding the entrypoint and the bootstrap script, and
--- a stand-in for the bootstrap cosmic that prints for the resolver's
--- question as internal/build/paths.tl does today: `<root>/o`. Its bin/zig
--- records how it was called and, unless `BOOT_FAILS` is set, writes the
--- tool; the tool prints its directory and arguments and exits with
--- `TOOL_STATUS`.
local function checkout(tmp: string): string, string
  -- Physical, as the stand-ins' `pwd -P` print it.
  local root = assert(Fs.absolute(tmp)) .. "/a tree"
  assert(Fs.mkdirs(root .. "/bin"))
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/sub/dir"))
  assert(Fs.mkdirs(root .. "/ci"))
  for _, name in ipairs({ "cosmic", "cosmic-bootstrap" }) do
    assert(Fs.write(root .. "/bin/" .. name, (assert(Fs.read("bin/" .. name))), 0x1ed))
  end
  assert(Fs.write(root .. "/internal/build/paths.tl", "-- read by the stand-in, never run\n"))
  -- bin/cosmic-bootstrap runs internal/build/paths.tl standalone only where the checkout lists it.
  assert(Fs.write(root .. "/ci/bootstrap-files.txt", "internal/build/paths.tl\ninternal/build/zig.tl\n"))
  assert(Fs.write(root .. "/internal/build/zig.tl", "-- checked by the stand-in, never run\n"))
  local bootstrap = tmp .. "/bootstrap cosmic"
  assert(Fs.write(bootstrap, [[#!/bin/sh
if [ "$1" = check ] && [ "$2" = --standalone ] && [ "$#" -eq 3 ]; then
  [ -z "${ZIG_TL_REFUSED:-}" ] || { echo "check: FAIL  $3:1:2: refused"; echo "check: 1 of 1 file refused, 1 ms" >&2; exit 1; }
  exit 0
fi
[ "$1" = --standalone ] && [ "$2" = "$3/internal/build/paths.tl" ] && [ "$#" -eq 3 ] || exit 64
printf '%s/o\n' "$3"
]], 0x1ed))
  assert(Fs.write(root .. "/bin/zig", [[#!/bin/sh
printf '%s|%s\n' "$(pwd -P)" "$*" >> "$ZIG_CALLS"
echo 'boot: what zig says'
[ -z "${BOOT_FAILS:-}" ] || exit "$BOOT_FAILS"
mkdir -p o/bin
cat > o/bin/cosmic <<'EOF'
#!/bin/sh
printf 'tool in %s:' "$(pwd -P)"
for word in "$@"; do printf ' [%s]' "$word"; done
echo
exit "${TOOL_STATUS:-0}"
EOF
chmod +x o/bin/cosmic
]], 0x1ed))
  return root, bootstrap
end

--- Runs `root`'s bin/cosmic with `args` in `cwd`, with `extra` in its
--- environment.
local function run(tmp: string, root: string, bootstrap: string, cwd: string,
                   args: {string}, extra?: {string:string}): Child.Result
  local env: mut {string:string} = {
    PATH = assert(Env.get("PATH")), COSMIC_BOOTSTRAP = bootstrap, ZIG_CALLS = tmp .. "/zig calls",
  }
  for name, value in pairs(extra or {}) do
    env[name] = value
  end
  local argv = { root .. "/bin/cosmic" }
  for _, word in ipairs(args) do
    argv[#argv + 1] = word
  end
  local result, trouble = Child.run(argv, { cwd = cwd, env = env, stdout = "capture",
    stderr = "capture", timeout_ns = Clock.seconds(20) })
  return (assert(result, trouble))
end

local function zig_calls(tmp: string): string
  local got, _ = Fs.read(tmp .. "/zig calls")
  return got or ""
end

--- With no tool, it boots from the tree's root, the boot's output on
--- stderr alone, then runs the tool in the caller's directory with the
--- arguments as given and exits with its status; with the tool there,
--- it boots no more.
local function test_it_boots_once_then_runs_the_tool_where_it_was_called(tmp: string)
  local root, bootstrap = checkout(tmp)
  local cwd = root .. "/sub/dir"
  local result = run(tmp, root, bootstrap, cwd, { "fix", "two words", "" }, { TOOL_STATUS = "7" })
  assert(result.code == 7, tostring(result.stderr))
  assert(result.stdout == "tool in " .. cwd .. ": [fix] [two words] []\n", tostring(result.stdout))
  assert(tostring(result.stderr):find("boot: what zig says", 1, true), tostring(result.stderr))
  assert(zig_calls(tmp) == root .. "|build boot\n", zig_calls(tmp))
  local again = run(tmp, root, bootstrap, root, { "test" })
  assert(again.code == 0 and again.stdout == "tool in " .. root .. ": [test]\n", tostring(again.stdout))
  assert(again.stderr == "", tostring(again.stderr))
  assert(zig_calls(tmp) == root .. "|build boot\n", zig_calls(tmp))
end

--- COSMIC_AUTO_BOOT=0 refuses to boot, exiting 3 and saying how to.
local function test_it_refuses_to_boot_under_cosmic_auto_boot_0(tmp: string)
  local root, bootstrap = checkout(tmp)
  local result = run(tmp, root, bootstrap, root, { "test" }, { COSMIC_AUTO_BOOT = "0" })
  assert(result.code == 3, tostring(result.stderr))
  assert(result.stdout == "", tostring(result.stdout))
  assert(tostring(result.stderr):find("COSMIC_AUTO_BOOT=0", 1, true) and
      tostring(result.stderr):find("bin/zig build boot", 1, true), tostring(result.stderr))
  assert(zig_calls(tmp) == "", zig_calls(tmp))
end

--- With no tool where COSMIC_BUILD_HOME moved the build directory, the line that says a boot starts, or is refused,
--- names the variable; it does not where that is unset or empty.
local function test_no_tool_names_the_build_home_that_moved_it(tmp: string)
  local root, bootstrap = checkout(tmp)
  local note = "/o/bin/cosmic (under COSMIC_BUILD_HOME; unset it to use this checkout's default build directory)"
  local refused = run(tmp, root, bootstrap, root, { "test" },
    { COSMIC_AUTO_BOOT = "0", COSMIC_BUILD_HOME = tmp .. "/builds" })
  assert(refused.code == 3 and tostring(refused.stderr):find(note .. ", and", 1, true) ~= nil, tostring(refused.stderr))
  local empty = run(tmp, root, bootstrap, root, { "test" }, { COSMIC_AUTO_BOOT = "0", COSMIC_BUILD_HOME = "" })
  assert(empty.code == 3 and not tostring(empty.stderr):find("COSMIC_BUILD_HOME", 1, true), tostring(empty.stderr))
  local booted = run(tmp, root, bootstrap, root, { "test" }, { COSMIC_BUILD_HOME = tmp .. "/builds" })
  assert(booted.code == 0 and tostring(booted.stderr):find(note .. "; running", 1, true) ~= nil, tostring(booted.stderr))
end

--- After a boot that fails no tool runs, and it exits 3, the table's code for no tool ([`cmd.cosmic.help`]),
--- whatever number the boot failed with; the status of one a signal ended is kept.
local function test_a_failed_boot_answers_no_tool(tmp: string)
  local root, bootstrap = checkout(tmp)
  for status, code in pairs({ ["1"] = 3, ["4"] = 3, ["5"] = 3, ["130"] = 130 }) do
    local result = run(tmp, root, bootstrap, root, { "test" }, { BOOT_FAILS = status })
    assert(result.code == code, status .. ": " .. tostring(result.code) .. "\n" .. tostring(result.stderr))
    assert(result.stdout == "", tostring(result.stdout))
    assert(tostring(result.stderr):find("bin/zig build boot failed (status " .. status .. ")", 1, true),
      tostring(result.stderr))
  end
  -- Nor is there a tool where the release that finds it cannot be run.
  local unfound = run(tmp, root, tmp .. "/absent", root, { "test" }, {})
  assert(unfound.code == 3, tostring(unfound.code) .. "\n" .. tostring(unfound.stderr))
end

--- A failed boot whose internal/build/zig.tl the pinned release's checker refuses says that the file runs on the pinned
--- release, not on the tree; one that failed with the file accepted says nothing more. Either exits as any failed boot does.
local function test_a_boot_the_pinned_release_refuses_names_the_pin(tmp: string)
  local root, bootstrap = checkout(tmp)
  local note = "bin/cosmic: internal/build/zig.tl is in ci/bootstrap-files.txt, so it runs on the release " ..
    "ci/cosmic-driver.pin names, not on the tree"
  local refused = run(tmp, root, bootstrap, root, { "test" }, { BOOT_FAILS = "4", ZIG_TL_REFUSED = "1" })
  assert(refused.code == 3, tostring(refused.stderr))
  assert(tostring(refused.stderr):find(note, 1, true), tostring(refused.stderr))
  local other = run(tmp, root, bootstrap, root .. "/sub/dir", { "test" }, { BOOT_FAILS = "1" })
  assert(other.code == 3, tostring(other.stderr))
  assert(not tostring(other.stderr):find(note, 1, true), tostring(other.stderr))
end

--- The bootstrap refuses the entrypoint as its stand-in, which would ask
--- itself where the tool is without end.
local function test_the_entrypoint_is_no_bootstrap_stand_in(tmp: string)
  local root, _ = checkout(tmp)
  local result = run(tmp, root, root .. "/bin/cosmic", root, { "test" })
  assert(result.code == 3, tostring(result.stderr))
  assert(tostring(result.stderr):find("is this checkout's entrypoint", 1, true), tostring(result.stderr))
  assert(zig_calls(tmp) == "", zig_calls(tmp))
end

--- A pin of the release `digest` in the checkout `root`.
local function pin(root: string, digest: string)
  assert(Fs.write(root .. "/ci/cosmic-driver.pin", "commit\nurl\n" .. digest .. "\n"))
end

--- A checkout whose bin/cosmic-bootstrap is a stand-in that appends a line to `$CALLS` and answers `$BASE/tree`, the
--- build directory [`asked`] makes there, and whose resolver is older than any record of its answer.
local function kept_checkout(tmp: string): string
  local root, _ = checkout(tmp)
  assert(Fs.write(root .. "/bin/cosmic-bootstrap",
    "#!/bin/sh\necho asked >> \"$CALLS\"\nprintf '%s/tree\\n' \"$BASE\"\n", 0x1ed))
  pin(root, "one")
  assert(Fs.set_mtime(root .. "/internal/build/paths.tl", 1000000000))
  return root
end

--- Runs `root`'s bin/cosmic with the cache in `tmp`/xdg and `base`, whose build directory holds a tool that prints its
--- own path, as the base the stand-in answers; `extra` is added to the environment. How many times it asked the
--- stand-in where the build directory is.
local function asked(tmp: string, root: string, base: string, extra?: {string:string}): integer
  local real = assert(Fs.absolute(tmp))
  local calls = real .. "/calls"
  assert(Fs.write(calls, ""))
  for _, dir in ipairs({ real .. "/xdg", real .. "/xdg/cosmic", real .. "/xdg/cosmic/bootstrap", base, base .. "/tree",
      base .. "/tree/bin" }) do
    if not assert(Fs.status(dir)).exists then
      assert(Fs.mkdirs(dir))
      assert(Fs.chmod(dir, 0x1c0))
    end
  end
  assert(Fs.write(base .. "/tree/bin/cosmic", "#!/bin/sh\necho \"$0\"\n", 0x1ed))
  local env: mut {string:string} = { PATH = assert(Env.get("PATH")), XDG_CACHE_HOME = real .. "/xdg", CALLS = calls,
    BASE = base }
  for name, value in pairs(extra or {}) do
    env[name] = value
  end
  local result = assert(Child.run({ root .. "/bin/cosmic" }, { cwd = tmp, env = env, stdout = "capture",
    stderr = "capture", timeout_ns = Clock.seconds(20) }))
  assert(result.ok and result.stdout == base .. "/tree/bin/cosmic\n", tostring(result.stdout) .. tostring(result.stderr))
  return #assert(Fs.read(calls)) // #"asked\n"
end

--- The record of where the build directory of `root` is, under the cache in `tmp`/xdg.
local function record_of(tmp: string, root: string): string
  return assert(Fs.absolute(tmp)) .. "/xdg/cosmic/bootstrap/outputs" .. root .. "/.cosmic-output"
end

--- The resolver's answer is kept, so the next run starts no release to ask it again, and is asked for again where what
--- it is a function of moved: the pin, the resolver's file or the base.
local function test_the_build_directory_is_asked_for_once(tmp: string)
  local root = kept_checkout(tmp)
  local base = assert(Fs.absolute(tmp)) .. "/xdg/cosmic/trees"
  assert(asked(tmp, root, base) == 1, "the first run asked nothing")
  assert(asked(tmp, root, base) == 0, "the answer was asked for again")
  pin(root, "two")
  assert(asked(tmp, root, base) == 1, "a moved pin kept the answer of the one before it")
  assert(asked(tmp, root, base) == 0, "the answer under the moved pin was not kept")
  assert(Fs.set_mtime(root .. "/internal/build/paths.tl", Clock.now_ns() // Clock.seconds(1) + 60))
  assert(asked(tmp, root, base) == 1, "a resolver written since kept the answer of the one before it")
  assert(Fs.set_mtime(root .. "/internal/build/paths.tl", 1000000000))
  assert(asked(tmp, root, base) == 0)
  local other = assert(Fs.absolute(tmp)) .. "/other base"
  assert(asked(tmp, root, other, { COSMIC_BUILD_HOME = other }) == 1, "another base was given this one's answer")
  assert(asked(tmp, root, other, { COSMIC_BUILD_HOME = other }) == 0, "the answer in the named base was not kept")
end

--- The release is asked on every run where the caller names a stand-in for it or has it hashed every time.
local function test_a_named_or_verified_release_is_always_asked(tmp: string)
  local root = kept_checkout(tmp)
  local base = assert(Fs.absolute(tmp)) .. "/xdg/cosmic/trees"
  assert(asked(tmp, root, base) == 1 and asked(tmp, root, base) == 0)
  for _, name in ipairs({ "COSMIC_BOOTSTRAP", "COSMIC_BOOTSTRAP_VERIFY" }) do
    assert(asked(tmp, root, base, { [name] = "1" }) == 1, name .. " ran on the kept answer")
  end
end

--- The record answers only for a directory no one else can write, as the resolver itself holds: where the base, the
--- build directory, a cache directory above them or the record itself is opened to others, the resolver is asked, which refuses it. So it is
--- where the record is a link, or names a directory that is not straight under the base.
local function test_a_kept_answer_is_not_taken_where_others_could_have_written(tmp: string)
  local root = kept_checkout(tmp)
  local real = assert(Fs.absolute(tmp))
  local base = real .. "/xdg/cosmic/trees"
  assert(asked(tmp, root, base) == 1 and asked(tmp, root, base) == 0)
  local record = record_of(tmp, root)
  for _, dir in ipairs({ real .. "/xdg", real .. "/xdg/cosmic", base, base .. "/tree", record }) do
    for _, mode in ipairs({ 0x1d0, 0x1c2 }) do
      assert(Fs.chmod(dir, mode))
      assert(asked(tmp, root, base) == 1, dir .. " is open to others, and the kept answer was taken")
      assert(Fs.chmod(dir, 0x1c0))
      assert(asked(tmp, root, base) == 0)
    end
  end
  local text = assert(Fs.read(record))
  assert(text == "one\n" .. base .. "/tree\n" .. root .. "\n", text)
  for _, elsewhere in ipairs({ real .. "/tree", base .. "/deep/tree", "", base .. "/tree/.." }) do
    assert(Fs.write(record, "one\n" .. elsewhere .. "\n" .. root .. "\n"))
    assert(asked(tmp, root, base) == 1, "a record that names " .. elsewhere .. " was taken")
  end
  -- One of another checkout, as two whose paths differ only in case share on a disk that tells no case apart.
  assert(Fs.write(record, "one\n" .. base .. "/tree\n" .. real .. "/A tree\n"))
  assert(asked(tmp, root, base) == 1, "another checkout's record was taken")
  assert(Fs.rename(record, real .. "/moved"))
  assert(Fs.symlink(real .. "/moved", record))
  assert(asked(tmp, root, base) == 1, "a linked record was taken")
  assert(asked(tmp, root, base) == 0, "the linked record was not replaced")
end

--- The kept answer is taken only where this user owns the record and each directory the tool is reached through: given
--- to another user in turn, each has the resolver asked. Only root may give a file away, and no sandboxed worker is
--- root: .github/scripts/root-tests.sh runs it.
local function test_a_kept_answer_another_user_owns_is_not_taken(tmp: string)
  local root = kept_checkout(tmp)
  local real = assert(Fs.absolute(tmp))
  local base = real .. "/xdg/cosmic/trees"
  assert(asked(tmp, root, base) == 1 and asked(tmp, root, base) == 0)
  local function gave(path: string, uid: integer): boolean
    local _, _, refused = sys.lchown(path, uid, sys.getegid())
    return refused == nil
  end
  local record = record_of(tmp, root)
  for _, path in ipairs({ record, base, base .. "/tree", real .. "/xdg", real .. "/xdg/cosmic" }) do
    if not gave(path, sys.geteuid() + 1) then
      Test.skip("this user cannot give a file to another", "root")
    end
    assert(asked(tmp, root, base) == 1, "the kept answer was taken though another user owns " .. path)
    assert(path == record or gave(path, sys.geteuid()))
    assert(asked(tmp, root, base) == 0, path)
  end
end
