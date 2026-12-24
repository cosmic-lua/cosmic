--- [`Child.start`]'s `policy` on macOS (cosmic/child/init.tl), which holds a
--- child by Seatbelt: a process of this program applies the compiled
--- profile (cosmic/sandbox/seatbelt.tl) to itself and executes the child's program
--- last (core/sandbox_rules.c's trampoline). macOS alone has Seatbelt, and no
--- `requires` name stands for it, so every test here calls [`Test.skip`] on any
--- other host, where Landlock and seccomp hold a child
--- (cosmic/child_policy_test.tl). The one that holds on every host --
--- spawn's `seatbelt` is no argument where there is none -- runs on all of
--- them.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local PolicyJson = require("cosmic.policy")
local Sandbox = require("cosmic.sandbox")
local Seatbelt = require("cosmic.sandbox.seatbelt")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local SeatbeltFixture = require("internal.build.seatbelt_fixture")
local testing = require("internal.cosmic.testing")
-- The main of the fake a case starts, in this test's closure.
local _ = require("internal.build.seatbelt_fake")

--- The system's own paths, which the child's program, its loader and its
--- libraries are read and run from, and the temporary directory.
Test.policy{ env = { "TMPDIR" }, profiles = { "system" } }

--- A program Seatbelt's "system" profile runs.
local CAT <const> = "/bin/cat"
local SH <const> = "/bin/sh"

--- What Seatbelt denied lately, as the system's log names it: the
--- operation and path of each refusal, which says what a profile lacks.
--- Bounded to 4 s, well under the test's 10 s.
local function denials(): string
  local result, _ = Child.run({ "/usr/bin/log", "show", "--last", "1m", "--style", "compact",
    "--predicate", "eventMessage CONTAINS \"Sandbox: cat(\" OR eventMessage CONTAINS \"Sandbox: sh(\" " ..
      "OR eventMessage CONTAINS \"Sandbox: cosmic\" OR eventMessage CONTAINS \"Sandbox: bash(\" " ..
      "OR eventMessage CONTAINS \"Sandbox: test(\" OR process == \"cat\" OR process == \"sh\"" }, { stdout = "capture", stderr = "capture",
        stdin = "null", timeout_ns = Clock.seconds(4) })
  if result == nil or result.timed_out then return "\nlog: unread (`log show` took over 4 s)" end
  local lines: mut {string} = {}
  for line in (result.stdout or ""):gmatch("[^\n]+") do
    lines[#lines + 1] = line
  end
  local first = math.max(1, #lines - 60)
  return "\nlog: " .. table.concat(lines, "\n", first, #lines) .. "\nlog stderr: " ..
    (result.stderr or ""):sub(1, 300)
end

--- How a run ended, for the message of a failed assertion.
local function describe(result: Child.Result): string
  return "code " .. tostring(result.code) .. ", signal " .. tostring(result.signal) ..
    ", stdout " .. string.format("%q", result.stdout or "") ..
    ", stderr " .. string.format("%q", result.stderr or "") ..
    (if result.ok then "" else denials() end)
end

--- `held`, or a failure that says how `result` ended and what was denied.
local function expect(held: boolean, result: Child.Result)
  if held then assert(held) else assert(held, describe(result)) end
end

--- `argv` run to its end under `policy`, its output captured.
local function run(argv: {string}, policy: Sandbox.Policy): Child.Result
  local result, why = Child.run(argv, { policy = policy, stdout = "capture", stderr = "capture",
    stdin = "null", timeout_ns = Clock.seconds(30) })
  return (assert(result, why))
end

--- Two files in `tmp`, one of which a policy grants.
local function files(tmp: string): string, string
  local granted, other = tmp .. "/granted", tmp .. "/other"
  assert(Fs.write(granted, "granted-bytes"))
  assert(Fs.write(other, "other-bytes"))
  return granted, other
end

local function test_another_user_or_group_is_refused_naming_what_differs()
  local function unmet(policy: Sandbox.Policy, user: integer, group: integer): string
    return Seatbelt.credentials_unmet(assert(Sandbox.union(policy)), user, group)
  end
  local why = unmet({ setup = { user = 6, group = 7 } }, 5, 7)
  assert(why:find("^user 6:") ~= nil and not why:find("group 7", 1, true) and not why:find("nil", 1, true), why)
  why = unmet({ setup = { user = 5, group = 8 } }, 5, 7)
  assert(why:find("^group 8") ~= nil and not why:find("user 5", 1, true) and not why:find("nil", 1, true), why)
  why = unmet({ setup = { user = 6, group = 8 } }, 5, 7)
  assert(why:find("user 6, group 8", 1, true), why)
  assert(unmet({ setup = { user = 5, group = 7 } }, 5, 7) == "" and unmet({}, 5, 7) == "")
end

local function test_a_root_caller_is_refused_whatever_the_policy_names()
  assert(Seatbelt.credentials_unmet({}, 0, 0):find("never runs as root", 1, true))
  assert(Seatbelt.credentials_unmet({ setup = { user = 5 } }, 0, 0):find("never runs as root", 1, true))
end

local function test_the_callers_own_user_and_group_run_the_child()
  SeatbeltFixture.macos_only()
  if sys.getuid() == 0 then Test.skip("root is refused") end
  local result = run({ "/usr/bin/id", "-u" }, { grants = { { profile = "system" } },
    setup = { user = sys.getuid(), group = sys.getgid() } })
  expect(result.ok and result.stdout == tostring(sys.getuid()) .. "\n", result)
end

local function test_another_user_is_refused_before_a_child_starts()
  SeatbeltFixture.macos_only()
  if sys.getuid() == 0 then Test.skip("root is refused") end
  local handle, why = Child.start({ "/bin/true" }, { timeout_ns = Child.FOREVER, policy = { grants = { { profile = "system" } },
    setup = { user = sys.getuid() + 1 } }, stdin = "null", stdout = "null", stderr = "null" })
  assert(handle == nil and why.message:find("cannot change them", 1, true) ~= nil, why)
end

--- The "system" profile means one thing whether the policy is started
--- as given, merged first, or merged and read back from JSON: a program
--- of /sbin and one that loads the system frameworks (sw_vers reads
--- /System/Library) run under each.
local function test_the_system_profile_is_the_same_raw_merged_and_through_json()
  SeatbeltFixture.macos_only()
  local raw: Sandbox.Policy = { grants = { { profile = "system" } } }
  local merged = assert(Sandbox.union(raw))
  local decoded = assert(PolicyJson.decode(PolicyJson.encode(merged)))
  for _, policy in ipairs({ raw, merged, decoded }) do
    local versions = run({ "/usr/bin/sw_vers", "-productVersion" }, policy)
    expect(versions.ok and (versions.stdout or ""):find("%d") ~= nil, versions)
    local digest = run({ "/sbin/md5", "-s", "abc" }, policy)
    expect(digest.ok and (digest.stdout or ""):find("900150983cd24fb0d6963f7d28e17f72", 1, true) ~= nil, digest)
  end
end

--- macOS's curl starts its TLS under the "system" profile: it goes on to
--- the connection, which no grant allows (its exit 7), where one that may
--- not read the library's configuration ends with 1 before that. The
--- certificates it and git trust are read too.
local function test_the_systems_curl_starts_its_tls()
  SeatbeltFixture.macos_only()
  local system: Sandbox.Policy = { grants = { { profile = "system" } } }
  local result = run({ "/usr/bin/curl", "-sS", "https://127.0.0.1:1/" }, system)
  expect(result.code == 7, result)
  local trusted = run({ "/usr/bin/head", "-c", "1", "/etc/ssl/cert.pem" }, system)
  expect(trusted.code == 0, trusted)
end

local function test_a_granted_file_is_read(tmp: string)
  SeatbeltFixture.macos_only()
  local granted = files(tmp)
  local result = run({ CAT, granted }, {
    grants = { { profile = "system" }, { path = granted, letters = "r" } } })
  expect(result.ok and result.stdout == "granted-bytes", result)
end

local function test_another_file_is_refused_as_not_permitted(tmp: string)
  SeatbeltFixture.macos_only()
  local granted, other = files(tmp)
  local result = run({ CAT, other }, {
    grants = { { profile = "system" }, { path = granted, letters = "r" } } })
  expect(not result.ok and (result.stderr or ""):find("Operation not permitted", 1, true) ~= nil, result)
  expect(not (result.stdout or ""):find("other-bytes", 1, true), result)
end

local function test_no_file_is_written_without_a_grant_to_write(tmp: string)
  SeatbeltFixture.macos_only()
  local granted = files(tmp)
  local created = tmp .. "/created"
  local policy: Sandbox.Policy = { grants = { { profile = "system" }, { path = granted, letters = "r" } } }
  -- Over the granted file, which is read-only, and as a new one.
  local over = run({ SH, "-c", "echo changed > \"$1\"", "sh", granted }, policy)
  expect(not over.ok, over)
  assert(assert(Fs.read(granted)) == "granted-bytes", "the granted file was written")
  local made = run({ SH, "-c", "echo made > \"$1\"", "sh", created }, policy)
  expect(not made.ok, made)
  assert(sys.stat(created) == nil, "a file was created without a grant to")
  -- A grant to write is what changes it, so the refusals above are Seatbelt's.
  local allowed = run({ SH, "-c", "echo changed > \"$1\"", "sh", granted }, {
    grants = { { profile = "system" }, { path = granted, letters = "rwc" } } })
  expect(allowed.ok, allowed)
  assert(assert(Fs.read(granted)) == "changed\n", "the granted file was not written")
end

--- A cap ([`Sandbox.Cap`]) takes back beneath a grant what the grant
--- gives: under a tree granted `rwxc`, with `fattr`, a `.git` capped to `r`
--- is read and nothing more. Seatbelt lets a rule that names an operation
--- win over a wildcard that covers it, so a cap that denied only
--- file-write* let `.git/config` be written here.
local function test_a_cap_holds_its_path_read_only_beneath_a_grant_that_gives_more(tmp: string)
  SeatbeltFixture.macos_only()
  local work = assert(sys.realpath(tmp)) .. "/work"
  assert(Fs.mkdirs(work .. "/.git/hooks"))
  assert(Fs.write(work .. "/.git/config", "[core]\n"))
  assert(Fs.write(work .. "/.git/hooks/run", "#!/bin/sh\necho ran\n"))
  assert(Fs.chmod(work .. "/.git/hooks/run", 0x1ed)) -- rwxr-xr-x
  assert(Fs.write(work .. "/a", "alpha\n"))
  local policy: Sandbox.Policy = { grants = { { profile = "system" }, { profile = "programs" }, { calls = "fork" },
    { calls = "fattr" },
    { path = work, letters = "rwxc" }, { at_most = work .. "/.git", letters = "r" } } }
  local function sh(script: string): Child.Result
    return run({ SH, "-c", "cd \"$1\" && " .. script, "sh", work }, policy)
  end
  local read = sh("cat .git/config")
  expect(read.ok and read.stdout == "[core]\n", read)
  -- The grant above still gives what the cap does not reach.
  local wrote = sh("echo beta >> a && echo b > b && cat b")
  expect(wrote.ok and wrote.stdout == "b\n", wrote)
  for _, script in ipairs({
      "echo x >> .git/config", "echo x > .git/config", "echo x > .git/hooks/pre-commit",
      "rm .git/config", "mv .git/config c", "mv a .git/a", "mv .git g", "mkdir .git/d",
      "chmod 777 .git/config", "touch -t 200001010000 .git/config", "ln .git/config l && echo x >> l",
      "ln b .git/b", "ln -s /etc .git/s", "./.git/hooks/run",
      "chflags nodump .git/config", "chown \"$(id -u)\" .git/config" }) do
    local refused = sh(script)
    local held = not refused.ok and not (refused.stdout or ""):find("ran", 1, true)
    -- Described only where it is not held: a refusal held is a failed
    -- run, and describing it reads the system's log, up to 4 s each.
    if not held then assert(held, script .. ": " .. describe(refused)) end
  end
  assert(assert(Fs.read(work .. "/.git/config")) == "[core]\n", "a capped file was written")
  local mode = assert(sys.stat(work .. "/.git/config")).mode & 0x1ff
  assert(mode ~= 0x1ff, "a capped file's mode was changed")
  for _, name in ipairs({ "/.git/hooks/pre-commit", "/.git/a", "/.git/d", "/.git/b", "/.git/s", "/g" }) do
    assert(sys.stat(work .. name) == nil, name .. " was made beneath a cap")
  end
end

--- What a policy grants `c` on is not the program's to take away: a
--- program makes and removes what is in a granted directory, and neither
--- that directory, nor the policy's own `tmp`, nor a file granted
--- alone is removed, moved or replaced. Were one, the program could leave a link at
--- its name, which the next start of the policy would resolve, and grant
--- what the link names. Every script that was let is reported.
local function test_what_is_granted_is_not_removed_moved_or_replaced(tmp: string)
  SeatbeltFixture.macos_only()
  local real = assert(sys.realpath(tmp))
  -- $1 is what is granted, $2 another granted directory, $3 one that is not.
  local scripts: {string:{string}} = {
    dir = {
      'rmdir "$1"',
      'mv "$1" "$2/moved"',
      'mv "$1" "$1.aside"',
      'rmdir "$1"; ln -s "$3" "$1"; test -L "$1"',
      'mv "$1" "$2/moved"; ln -s "$3" "$1"; test -L "$1"',
      'mkdir "$2/new" "$2/new/in"; rmdir "$1"; mv "$2/new" "$1"; test -d "$1/in"',
    },
    file = {
      'rm -f "$1"',
      'mv "$1" "$2/moved"',
      'rm -f "$1"; ln -s "$3" "$1"; test -L "$1"',
      'echo new > "$2/new"; mv -f "$2/new" "$1"',
      'ln -s "$3" "$2/link"; mv -f "$2/link" "$1"; test -L "$1"',
    },
  }
  -- What each grant is for, so that a refusal after it is of the name itself.
  local uses: {string:string} = {
    dir = 'mkdir -p "$1" && mkdir "$1/d" && mv "$1/d" "$2/d" && mv "$2/d" "$1/d" && rmdir "$1/d" && ' ..
      'ln -s x "$1/l" && rm "$1/l"',
    file = 'echo written > "$1" && cat "$1" > "$2/copy"',
  }
  local let: mut {string} = {}
  for _, what in ipairs({ "dir", "nested", "tmp", "file" }) do
    local kind = if what == "file" then "file" else "dir" end
    for i, script in ipairs(scripts[kind]!) do
      local place = real .. "/" .. what .. "-" .. tostring(i)
      local work, secret = place .. "/work", real .. "/secret"
      -- Beneath another grant of `c`, "$1.aside" is granted as well.
      local second = if what == "nested" then place else place .. "/second" end
      assert(Fs.mkdirs(second))
      assert(Fs.mkdirs(secret))
      if kind == "file" then assert(Fs.write(work, "kept\n")) else assert(Fs.mkdirs(work)) end
      local result = run({ SH, "-c", (if what == "tmp" then 'set -- "$TMPDIR" "$2" "$3"; ' else "" end) ..
          "cd /; " .. uses[kind]! .. " || exit 9; echo ready; " .. script, "sh", work, second, secret },
        { grants = { { profile = "system" }, { profile = "programs" }, { calls = "fork" },
          { path = work, letters = "rwc" }, { path = second, letters = "rwc" } }, setup = { tmp = what == "tmp" } })
      expect(result.stdout == "ready\n" and result.signal == nil, result)
      local left = sys.lstat(work)
      if result.ok or left == nil or left.kind ~= kind then
        let[#let + 1] = what .. ": " .. script .. " (" .. (if left == nil then "gone" else left.kind end) .. ")"
      end
    end
  end
  assert(#let == 0, "a program was let:\n" .. table.concat(let, "\n"))
end

--- What `policy` is refused for, in [`Child.start`]'s words.
local function refusal(policy: Sandbox.Policy): string
  local child, why = Child.start({ CAT }, { timeout_ns = Child.FOREVER, policy = policy })
  assert(child == nil, "the start was not refused")
  return tostring(why)
end

local function test_what_seatbelt_cannot_hold_fails_the_start_with_its_own_refusal(tmp: string)
  SeatbeltFixture.macos_only()
  local granted = files(tmp)
  local function says(field: Sandbox.Policy, expected: string)
    local grants: mut {Sandbox.Grant} = { { profile = "system" }, { path = granted, letters = "r" } }
    for _, grant in ipairs(field.grants or {}) do
      grants[#grants + 1] = grant
    end
    local why = refusal({ ...field, grants = grants })
    assert(why:find("^child: start: sandbox: seatbelt: ") and why:find(expected, 1, true), why)
  end
  says({ isolate = { "proc" } }, "isolate needs namespaces")
  says({ isolate = { "file" } }, "isolate needs namespaces")
  says({ grants = { { loopback = "127.0.0.1" } } }, "loopback needs a network namespace")
  says({ grants = { { calls = "nest" } } }, "nest cannot be held by Seatbelt")
  says({ limits = { processes = 8 } }, "limits.processes needs a user namespace")
  says({ setup = { set_env_digests = { X = string.rep("0", 64) } } }, "set_env_digests holds a digest")
end

--- A database is the program a core runs on, so a program that is not this one
--- has none to run on it.
local function test_a_database_is_refused_for_a_program_that_is_not_this_one(tmp: string)
  SeatbeltFixture.macos_only()
  local sealed = tmp .. "/sealed.db"
  assert(Fs.write(sealed, "not a database, but a regular file"))
  local why = refusal({ grants = { { profile = "system" } }, setup = { database = { path = sealed } } })
  assert(why:find("^child: start: sandbox: database ") and why:find("is not this program", 1, true), why)
end

local function test_a_grant_from_another_path_is_refused(tmp: string)
  SeatbeltFixture.macos_only()
  local granted = files(tmp)
  local why = refusal({
    grants = { { profile = "system" }, { path = granted, letters = "r", from = "/granted" } } })
  assert(why:find("^child: start: sandbox: ") and why:find("from", 1, true), why)
end

--- A start takes thousands of grants, more than argv once held (512), in
--- a few seconds. The files share patterns (cosmic/sandbox/seatbelt.tl's
--- `patterns`), which match a name whole and take its "." and "+" for
--- themselves. A name no pattern takes keeps a rule of its own, and a
--- capped file is not written beside files that are.
local function test_a_start_takes_thousands_of_grants_and_holds_each(tmp: string)
  SeatbeltFixture.macos_only()
  local real = assert(sys.realpath(tmp))
  local function file(name: string, text: string): string
    assert(Fs.write(real .. "/" .. name, text))
    return real .. "/" .. name
  end
  local grants: mut {Sandbox.Grant} = { { profile = "system" } }
  local first, last = "", ""
  for i = 1, 4000 do
    last = file("many-" .. tostring(i) .. ".txt", "bytes-" .. tostring(i))
    if i == 1 then first = last end
    grants[#grants + 1] = { path = last, letters = "r" }
  end
  local plus = file("plus+@~ .txt", "plus")
  grants[#grants + 1] = { path = plus, letters = "r" }
  local odd = file("od(d) |caf\u{e9}", "odd")
  grants[#grants + 1] = { path = odd, letters = "r" }
  local started = Clock.monotonic_ns()
  local result = run({ CAT, first, last, plus, odd }, { grants = grants })
  local took = Clock.monotonic_ns() - started
  expect(result.ok and result.stdout == "bytes-1bytes-4000plusodd", result)
  assert(took < Clock.seconds(5), "a start under 4000 grants took " .. tostring(took // 1000000) .. " ms")
  -- A pattern that took "." for any byte, "+" for a repeat, or "@" or "~"
  -- for more than itself, that was not anchored, or whose end matched
  -- before a last newline, would match these.
  for _, name in ipairs({ "many-1xtxt", "many-1.txt2", "many-1.txt\n", "pluss@~ .txt", "plus@~ .txt",
      "plus+XX .txt", "plus+@x .txt", "many-4001.txt" }) do
    local refused = run({ CAT, file(name, "secret") }, { grants = grants })
    expect(not refused.ok and refused.stdout == "" and
        (refused.stderr or ""):find("Operation not permitted", 1, true) ~= nil, refused)
  end
  local writable: mut {Sandbox.Grant} = { { profile = "system" }, { at_most = first, letters = "r" } }
  for i = 1, 40 do
    writable[#writable + 1] = { path = real .. "/many-" .. tostring(i) .. ".txt", letters = "rw" }
  end
  local wrote = run({ SH, "-c", 'echo new > "$2"; echo new > "$1"', "sh", first, real .. "/many-2.txt" },
    { grants = writable })
  assert(not wrote.ok and Fs.read(first) == "bytes-1" and Fs.read(real .. "/many-2.txt") == "new\n", describe(wrote))
end

local function test_a_grant_that_is_not_there_fails_the_start_naming_it(tmp: string)
  SeatbeltFixture.macos_only()
  local why = refusal({ grants = { { profile = "system" }, { path = tmp .. "/absent", letters = "r" } } })
  assert(why:find("^child: start: sandbox: seatbelt: grant ") and why:find("absent", 1, true), why)
end

--- The start grants a host program `rx`, as its own need, unless a grant
--- lets the program be written: then it needs an `x` grant of its own,
--- and the start is refused naming it.
local function test_a_program_the_policy_lets_be_written_fails_the_start_naming_the_grant(tmp: string)
  SeatbeltFixture.macos_only()
  local granted = files(tmp)
  local started = assert(Child.run({ CAT, granted }, { timeout_ns = Child.FOREVER, stdout = "capture",
    policy = { grants = { { profile = "system" }, { path = granted, letters = "r" } } } }))
  assert(started.ok and started.stdout == "granted-bytes", started.stdout)
  assert(Fs.mkdirs(tmp .. "/w"))
  local copy = tmp .. "/w/cat"
  assert(Fs.write(copy, assert(Fs.read(CAT))))
  assert(Fs.chmod(copy, 493))
  local child, why = Child.start({ copy, granted }, { timeout_ns = Child.FOREVER,
    policy = { grants = { { profile = "system" }, { path = granted, letters = "r" }, { path = tmp .. "/w", letters = "rwc" } } } })
  assert(child == nil)
  assert(why.message:find("^child: start: sandbox: ") and why.message:find("is not granted x", 1, true), why)
end

local function test_the_environment_the_policy_gives_is_the_whole_environment(tmp: string)
  SeatbeltFixture.macos_only()
  local granted = files(tmp)
  local result = run({ SH, "-c", "echo \"[$KEPT][$OTHER][$HOME]\"" }, {
    grants = { { profile = "system" }, { path = granted, letters = "r" } }, setup = { set_env = { KEPT = "kept" } } })
  expect(result.ok and result.stdout == "[kept][][]\n", result)
end

--- A shell started in a directory the policy grants nothing of finds it by PWD, which the start sets: no
--- "shell-init: error retrieving current directory". A PWD the policy sets is not replaced.
local function test_a_shell_in_an_ungranted_directory_finds_it_by_pwd(tmp: string)
  SeatbeltFixture.macos_only()
  assert(Fs.mkdirs(tmp .. "/here"))
  local here = assert(sys.realpath(tmp .. "/here"))
  local result, why = Child.run({ SH, "-c", "pwd; echo \"[$PWD]\"" }, { policy = { grants = { { profile = "system" } } },
    cwd = tmp .. "/here", stdout = "capture", stderr = "capture", stdin = "null", timeout_ns = Clock.seconds(30) })
  local ran = assert(result, why)
  expect(ran.ok and ran.stdout == here .. "\n[" .. here .. "]\n" and (ran.stderr or "") == "", ran)
  -- A PWD the policy sets is its own.
  local named = run({ SH, "-c", "echo \"[$PWD]\"" }, { grants = { { profile = "system" } }, setup = { set_env = { PWD = "/" } } })
  expect(named.ok and (named.stdout or ""):find("[/]", 1, true) ~= nil, named)
end

local function test_the_limits_the_profile_carries_are_the_childs(tmp: string)
  SeatbeltFixture.macos_only()
  local granted = files(tmp)
  local result = run({ SH, "-c", "ulimit -n; ulimit -c" }, {
    grants = { { profile = "system" }, { path = granted, letters = "r" } }, limits = { open_files = 128 } })
  -- No subshell: forking is a promise this policy does not make.
  expect(result.ok and result.stdout == "128\n0\n", result)
end

--- The profile a child is started under is whatever the binding is given,
--- so a refusal of it is the system's own, and the program must not run.
local function test_a_profile_the_system_refuses_fails_the_start_and_never_runs_the_program(tmp: string)
  SeatbeltFixture.macos_only()
  local marker = tmp .. "/ran"
  local process = require("internal.cosmic.process")
  local argv = { SH, "-c", "echo ran > \"$1\"", "sh", marker }
  local pid, why, errno = process.spawn({ path = SH, argv = argv,
    sandbox = { seatbelt = { profile = "(version 1)\n(allow default\n", parameters = {} } } })
  assert(pid == nil, "a malformed profile was applied")
  assert(why:find("sandbox_init_with_parameters", 1, true), why)
  assert(errno ~= nil and errno > 0) -- checked: compare_disjoint
  assert(sys.stat(marker) == nil, "the program ran with no profile applied")
end

local function test_a_profile_the_system_accepts_holds_the_program_by_its_parameters(tmp: string)
  SeatbeltFixture.macos_only()
  local process = require("internal.cosmic.process")
  local marker = tmp .. "/marker"
  local profile = "(version 1)\n(allow default)\n(deny file-write* (literal (param \"MARKER\")))\n"
  local real_tmp = assert(sys.realpath(tmp))
  local denied = real_tmp .. "/marker"
  local pid = assert(process.spawn({ path = SH, argv = { SH, "-c", "echo ran > \"$1\"", "sh", marker },
    sandbox = { seatbelt = { profile = profile, parameters = { MARKER = denied } } } }))
  local status = assert(process.waitpid(pid, false))
  assert(status.code ~= 0 and sys.stat(marker) == nil, "the profile's rule did not hold the program")
  local other = tmp .. "/other-marker"
  local ran = assert(process.spawn({ path = SH, argv = { SH, "-c", "echo ran > \"$1\"", "sh", other },
    sandbox = { seatbelt = { profile = profile, parameters = { MARKER = denied } } } }))
  assert(assert(process.waitpid(ran, false)).code == 0 and sys.stat(other) ~= nil)
end

--- The profile and its parameters reach the trampoline over a pipe, not
--- its argv, which macOS bounds with the environment at 1 MiB: parameters
--- past that hold the program as a few do. The program runs, writing what
--- the profile allows, and is handed no descriptor of the start's: the
--- status pipe is 3 and the profile's 4 in the trampoline.
local function test_parameters_past_the_room_of_argv_hold_the_program(tmp: string)
  SeatbeltFixture.macos_only()
  local process = require("internal.cosmic.process")
  local marker, allowed = tmp .. "/marker", tmp .. "/allowed"
  local denied = assert(sys.realpath(tmp)) .. "/marker"
  local parameters: mut {string:string} = { MARKER = denied }
  local filler = "/" .. ("x"):rep(400)
  for i = 1, 3000 do
    parameters["FILL_" .. tostring(i)] = filler .. tostring(i)
  end
  local profile = "(version 1)\n(allow default)\n(deny file-write* (literal (param \"MARKER\")))\n"
  local script = '{ echo ran; for fd in 3 4; do [ -e /dev/fd/$fd ] && echo "leaked $fd"; done; } > "$2"; ' ..
    'echo ran > "$1"'
  local pid = assert(process.spawn({ path = SH, argv = { SH, "-c", script, "sh", marker, allowed },
    sandbox = { seatbelt = { profile = profile, parameters = parameters } } }))
  local status = assert(process.waitpid(pid, false))
  local wrote, _ = Fs.read(allowed)
  assert(wrote == "ran\n", "the program did not run, or was handed the start's descriptors: " .. tostring(wrote))
  assert(status.code ~= 0 and sys.stat(marker) == nil, "the profile's rule did not hold the program")
end

--- A policy's child has no terminal to open, by name or otherwise: the
--- profile grants no /dev/tty, and the start gives the child a session of
--- its own, which the caller's terminal is not.
local function test_a_policy_child_leads_a_session_and_opens_no_terminal(tmp: string)
  SeatbeltFixture.macos_only()
  local granted = files(tmp)
  local policy: Sandbox.Policy = {
    grants = { { profile = "system" }, { path = granted, letters = "r" } } }
  local shut = run({ SH, "-c", ": </dev/tty" }, policy)
  expect(not shut.ok, shut)
  -- Granted by hand, the open still finds no controlling terminal.
  local granting: Sandbox.Policy = { grants = {
    { profile = "system" },
    { path = granted, letters = "r" }, { path = "/dev/tty", letters = "rw" } } }
  local none = run({ SH, "-c", ": </dev/tty" }, granting)
  expect(not none.ok, none)
  local child = assert(Child.start({ "/bin/sleep", "30" }, { timeout_ns = Child.FOREVER, policy = policy }))
  local pid = child.pid
  local group = sys.getpgid(pid)
  local _, _ = child:stop(sys.SIGKILL)
  local _, _ = child:wait()
  assert(group == pid, "the child leads no group of its own: " .. tostring(group))
end

--- A policy's child is a group of its own whatever the caller asks, so a
--- caller that asks for its own group is refused.
local function test_a_policy_start_that_keeps_the_callers_group_is_refused(tmp: string)
  SeatbeltFixture.macos_only()
  local granted = files(tmp)
  local child, why = Child.start({ CAT, granted }, { timeout_ns = Child.FOREVER, process_group = false,
    policy = { grants = { { profile = "system" }, { path = granted, letters = "r" } } } })
  assert(child == nil, "a start that keeps the caller's group ran")
  assert(why.message:find("process_group = false is refused", 1, true), why)
end

--- The process table a test starts a child through hands its twelfth
--- argument on: a terminal asked of a path that is none starts nothing.
local function test_a_terminal_asked_of_no_terminal_starts_nothing()
  local process = require("internal.cosmic.process")
  local pid, why = process.spawn({ path = SH, argv = { SH, "-c", "exit 0" }, process_group = true,
    terminal = "/dev/null" })
  if pid ~= nil then local _, _ = process.waitpid(pid, false) end
  assert(pid == nil, "a terminal start of a descriptor that is none ran: " .. tostring(why))
  if assert(sys.uname()).sysname == "Darwin" then
    assert(tostring(why):find("terminal", 1, true), tostring(why))
  end
end

--- The terminal a trampoline acquires is the one descriptor 0 holds: another
--- terminal's path, or a path that is none, fails the start at the step
--- "terminal" rather than giving the program a terminal that is not its stdin.
local function test_a_terminal_that_is_not_stdins_fails_the_start_at_the_terminal_step()
  SeatbeltFixture.macos_only()
  local process = require("internal.cosmic.process")
  local mine = assert(sys.openpty())
  local other = assert(sys.openpty())
  local other_name = assert(sys.ttyname(other.slave))
  local function start(terminal: string): (integer) | (nil, string)
    local pid, why = process.spawn({ path = SH, argv = { SH, "-c", "exit 0" }, stdin = mine.slave, stdout = mine.slave,
      stderr = mine.slave, process_group = true, terminal = terminal })
    if pid == nil then return nil, why end
    return pid
  end
  local pid, why = start(other_name)
  if pid ~= nil then local _, _ = process.waitpid(pid, false) end
  assert(pid == nil, "a start whose terminal is not its stdin ran")
  assert(tostring(why):find("terminal", 1, true), tostring(why))
  pid, why = start("/dev/null")
  if pid ~= nil then local _, _ = process.waitpid(pid, false) end
  assert(pid == nil and tostring(why):find("terminal", 1, true) ~= nil, tostring(why))
  for _, pty in ipairs({ mine, other }) do
    assert(sys.close(pty.slave))
    assert(sys.close(pty.master))
  end
end

--- An xcrun shim of /usr/bin (git here) needs more than a start grants, so a
--- start runs the tool it would run in its place, argv as given: the
--- host's git, of the developer directory xcode-select chose, runs under
--- the "system" profile and a grant to read that directory. A DEVELOPER_DIR of the caller's own steers no
--- start: its git is not root's, and the shim is refused as before.
local function test_an_xcrun_shim_starts_the_tool_it_runs(tmp: string)
  if not Sandbox.on_macos() then Test.skip("xcrun shims are macOS's alone") end
  if sys.stat("/usr/bin/git") == nil then Test.skip("this host has no /usr/bin/git") end
  local developer = tmp .. "/dev"
  assert(Fs.mkdirs(developer .. "/usr/bin"))
  assert(Fs.write(developer .. "/usr/bin/git", "#!/bin/sh\necho planted\n", 493))
  local planted, why = Child.run({ "/usr/bin/git", "--version" }, { stdout = "capture", stdin = "null", timeout_ns = Clock.seconds(30),
    policy = { grants = { { profile = "system" } }, setup = { set_env = { DEVELOPER_DIR = developer } } } })
  assert(planted == nil and tostring(why):find("/usr/bin/git is an xcrun shim", 1, true) ~= nil,
    tostring(why) .. " " .. tostring(planted and planted.stdout))
  local chosen, _ = sys.realpath("/var/db/xcode_select_link")
  local host = Sandbox.xcrun_start("/usr/bin/git")
  if host == nil then
    assert(chosen == nil, "the chosen developer directory " .. tostring(chosen) .. " gave no git")
    Test.skip("this host's developer directory holds no git")
    return
  end
  -- git reads its system gitconfig from the developer directory, which the
  -- policy grants: the start grants the tool alone.
  local developer_root = chosen or "/Library/Developer/CommandLineTools"
  local result = run({ "/usr/bin/git", "--version" },
    { grants = { { profile = "system" }, { path = developer_root, letters = "r" } } })
  expect(result.ok and (result.stdout or ""):find("^git version") ~= nil, result)
end

--- A program that leaves its group and session (setsid after a fork)
--- outlives its run, as nothing on macOS ends it; the run's mark finds and
--- ends it, and no process the mark's policies do not hold: one held by
--- another policy or mark, or by none. A policy that reads every file hides
--- none.
local function test_a_mark_ends_what_left_the_run_and_nothing_else(tmp: string)
  SeatbeltFixture.macos_only()
  local mark = assert(Sandbox.mark())
  local work = tmp .. "/work"
  assert(Fs.mkdirs(work))
  local real = assert(Fs.absolute(work))
  local pidfile = real .. "/escapee.pid"
  local program = assert(sys.realpath(assert(Fake.build(tmp .. "/fake", "internal.build.seatbelt_fake"))))
  local policy: Sandbox.Policy = { grants = { { profile = "system" }, { profile = "programs" }, { calls = "fork" },
    { path = "/", letters = "r" }, { path = real, letters = "rwc" }, { path = program, letters = "rx" } },
    setup = { mark = mark } }
  -- The run's end kills its group, so the parent waits for the child to
  -- leave it (the pid file is renamed in place after setsid).
  local result = run({ program, "leave", program, pidfile }, policy)
  expect(result.ok, result)
  local escapee: integer? = nil
  local deadline = Clock.monotonic_ns() + Clock.seconds(10)
  while escapee == nil and Clock.monotonic_ns() < deadline do
    local text, _ = Fs.read(pidfile)
    if text ~= nil then escapee = math.tointeger(tonumber(text)) end
    if escapee == nil then assert(Clock.sleep(Clock.ms(20))) end
  end
  local left = assert(escapee, "the escapee wrote no pid")
  assert(sys.getpgid(left) == left, "the escapee leads a group and session of its own")
  local other = assert(Child.start({ "/bin/sleep", "60" }, { timeout_ns = Child.FOREVER,
    policy = { grants = { { profile = "system" } }, setup = { mark = assert(Sandbox.mark()) } } }))
  local plain = assert(Child.start({ "/bin/sleep", "60" }, { timeout_ns = Child.FOREVER }))
  local ended = assert(Sandbox.end_marked(mark))
  assert(ended >= 1, "ended " .. tostring(ended))
  local gone, gone_why = SeatbeltFixture.goes(left)
  assert(gone, gone_why)
  local other_alive, _ = sys.kill(other.pid, 0)
  local plain_alive, _ = sys.kill(plain.pid, 0)
  for _, child in ipairs({ other, plain }) do
    local _, _ = child:stop(sys.SIGKILL)
    local _, _ = child:wait()
  end
  assert(other_alive and plain_alive, "the mark ended a process of another policy, or of none")
  assert(Sandbox.end_marked(mark) == 0, "a second search finds none")
end

--- A held program starts no setuid program, whatever its policy lets it
--- run: Seatbelt refuses the exec (`forbidden-exec-sugid`). One would run
--- as another user, whose processes [`Sandbox.end_marked`] does not find
--- (sudo), or leave work to cron, which holds it to no policy. Nor does it
--- hand launchd a job.
local function test_a_held_program_starts_no_setuid_program_and_no_job(tmp: string)
  SeatbeltFixture.macos_only()
  local work = tmp .. "/work"
  assert(Fs.mkdirs(work))
  local real = assert(Fs.absolute(work))
  local policy: Sandbox.Policy = { grants = { { profile = "system" }, { profile = "programs" }, { calls = "fork" },
    { path = real, letters = "rwc" } } }
  local checked = 0
  for _, argv in ipairs({ { "/usr/bin/crontab", "-l" }, { "/usr/bin/at", "-l" }, { "/usr/bin/sudo", "-n", "-V" } }) do
    local program = argv[1]!
    local status = sys.stat(program)
    if status ~= nil and (status.mode & 0x800) ~= 0 then
      checked = checked + 1
      local result = run({ SH, "-c", '"$@"; echo "exit $?"', "sh", table.unpack(argv) }, policy)
      expect((result.stdout or "") == "exit 126\n" and
          (result.stderr or ""):find("Operation not permitted", 1, true) ~= nil, result)
    end
  end
  assert(checked > 0, "none of crontab, at and sudo is setuid here")
  local label, made = "cosmic-seatbelt-test-" .. tostring(sys.getpid()), real .. "/made"
  local function removed()
    local _, _ = Child.run({ "/bin/launchctl", "remove", label }, { stdout = "capture", stderr = "capture",
      stdin = "null", timeout_ns = Clock.seconds(5) })
  end
  local submit: {string} = { "/bin/launchctl", "submit", "-l", label, "--", "/usr/bin/touch", made }
  -- launchctl itself runs there, and is refused what it asks of launchd.
  local asks = run({ "/bin/launchctl", "version" }, policy)
  expect((asks.stderr or ""):find("Operation not permitted", 1, true) ~= nil, asks)
  local result = run(submit, policy)
  assert(Clock.sleep(Clock.seconds(1)))
  removed()
  expect(not result.ok and not (assert(Fs.status(made))).exists, result)
  -- The same job is taken from a program held to nothing.
  local plain = assert(Child.run(submit, { stdout = "capture", stderr = "capture", stdin = "null",
    timeout_ns = Clock.seconds(5) }))
  removed()
  expect(plain.ok, plain)
end

--- What the fake's "sysv" case said it made, removed: how many of the three
--- kinds of System V object there were.
local function removed_sysv(said: string): integer
  local count = 0
  for kind, id in said:gmatch("(%a+)=made (%d+)") do
    assert(testing.sysv_remove(kind, assert(math.tointeger(tonumber(id)))))
    count = count + 1
  end
  return count
end

--- A held program makes no System V shared memory, semaphore or message
--- queue: nothing removes one when the program ends, and the host has few to
--- give (32 segments of shared memory), so it could leave none for others.
local function test_a_held_program_makes_no_system_v_object(tmp: string)
  SeatbeltFixture.macos_only()
  local program = assert(sys.realpath(assert(Fake.build(tmp .. "/fake", "internal.build.seatbelt_fake"))))
  local held = run({ program, "sysv" }, { grants = { { profile = "system" }, { profile = "programs" },
    { path = program, letters = "rx" } } })
  local said = held.stdout or ""
  expect(removed_sysv(said) == 0, held)
  for _, kind in ipairs({ "shm", "sem", "msg" }) do
    expect(held.ok and said:find(kind .. "=fail errno=" .. tostring(sys.EPERM) .. " ", 1, true) ~= nil, held)
  end
  -- A program held to nothing makes each.
  local plain = assert(Child.run({ program, "sysv" }, { stdout = "capture", stderr = "capture", stdin = "null",
    timeout_ns = Clock.seconds(5) }))
  expect(removed_sysv(plain.stdout or "") == 3, plain)
end

--- Elsewhere a mark is made, and ending what it finds is refused: a run's
--- sandbox ends with it there.
local function test_a_mark_ends_nothing_off_macos()
  if Sandbox.on_macos() then
    Test.skip("macOS ends what a mark finds: the test above checks it")
  end
  local mark = assert(Sandbox.mark())
  local ended, why = Sandbox.end_marked(mark)
  assert(ended == nil and why.errno == sys.ENOSYS, tostring(why))
end

--- A script whose `#!` line names a shim (/usr/bin/make) and words, or
--- names /usr/bin/env and python3, starts the tool the shim runs with the
--- words, the script and its arguments, as the kernel and env would have
--- run the shim. The start grants the script `rx`, as it does a script the
--- kernel runs; one the policy lets be written and not run is refused.
--- make shows its words plainly: the CLT python3 drops some of its flags.
local function test_a_script_of_an_xcrun_shim_starts_the_tool_it_runs(tmp: string)
  if not Sandbox.on_macos() then Test.skip("xcrun shims are macOS's alone") end
  for _, shim in ipairs({ "/usr/bin/make", "/usr/bin/python3" }) do
    if sys.stat(shim) == nil then Test.skip("this host has no " .. shim) end
  end
  local chosen, _ = sys.realpath("/var/db/xcode_select_link")
  if Sandbox.xcrun_start("/usr/bin/make") == nil or Sandbox.xcrun_start("/usr/bin/python3") == nil then
    assert(chosen == nil, "the chosen developer directory " .. tostring(chosen) .. " gave no make or python3")
    Test.skip("this host's developer directory holds no make or python3")
  end
  local developer_root = chosen or "/Library/Developer/CommandLineTools"
  local scripts = tmp .. "/scripts"
  assert(Fs.mkdirs(scripts))
  -- Each target says its name and whether -s reached make; without -f make
  -- reads no makefile. $(info) runs nothing, and make starts in `scripts`,
  -- whose path it reads.
  assert(Fs.write(scripts .. "/direct.mk", "#!/usr/bin/make -s -f\n" ..
      "one two: ; $(info made $@ $(findstring s,$(firstword $(MAKEFLAGS))))\n", 493))
  assert(Fs.write(scripts .. "/through-env.py", "#!/usr/bin/env python3\nimport sys\nprint('args', sys.argv[1:])\n", 493))
  local grants: {Sandbox.Grant} = { { profile = "system" }, { path = developer_root, letters = "rx" },
    { path = scripts, letters = "r" } }
  for name, want in pairs({ ["direct.mk"] = "made one s\nmade two s\n", ["through-env.py"] = "args ['one', 'two']\n" }) do
    local result = assert(Child.run({ scripts .. "/" .. name, "one", "two" }, { cwd = scripts,
      policy = { grants = grants }, stdout = "capture", stderr = "capture", stdin = "null",
      timeout_ns = Clock.seconds(30) }))
    expect(result.ok and result.stdout == want, result)
  end
  local written, why = Child.run({ scripts .. "/direct.mk" }, { stdout = "capture", stdin = "null",
    timeout_ns = Clock.seconds(30), policy = { grants = { { profile = "system" },
      { path = developer_root, letters = "rx" }, { path = scripts, letters = "rwc" } } } })
  assert(written == nil and tostring(why):find("direct.mk", 1, true) ~= nil,
    tostring(why) .. " " .. tostring(written and written.stdout))
end

--- A shim that a granted program runs in turn runs as itself, where the
--- policy grants what [`Sandbox.xcrun_start`] says it needs: git, python3
--- and make of a shell, and the cc that make runs.
local function test_a_shell_runs_xcrun_shims_the_policy_grants(tmp: string)
  if not Sandbox.on_macos() then Test.skip("xcrun shims are macOS's alone") end
  local chosen, _ = sys.realpath("/var/db/xcode_select_link")
  local developer = chosen or "/Library/Developer/CommandLineTools"
  for _, name in ipairs({ "git", "python3", "make", "cc" }) do
    if Sandbox.xcrun_start("/usr/bin/" .. name) == nil then
      assert(chosen == nil, "the chosen developer directory " .. developer .. " gave no " .. name)
      Test.skip("this host's developer directory holds no " .. name)
    end
  end
  local work = tmp .. "/work"
  assert(Fs.mkdirs(work))
  assert(Fs.write(work .. "/a.c", "int main(void) { return 0; }\n"))
  assert(Fs.write(work .. "/Makefile", "all:\n\t@cc -o a a.c && ./a && echo built\n"))
  local grants: mut {Sandbox.Grant} = { { profile = "system" }, { profile = "programs" }, { calls = "fork" },
    { path = developer:match("^(.*%.app)/") or developer, letters = "rx" }, { path = work, letters = "rwxc" } }
  local agreed <const> = "/Library/Preferences/com.apple.dt.Xcode.plist"
  if sys.stat(agreed) ~= nil then grants[#grants + 1] = { path = agreed, letters = "r" } end
  local result = assert(Child.run({ SH, "-c", "git --version && python3 -c 'print(1)' && make" }, { cwd = work,
    policy = { grants = grants, setup = { set_env = { PATH = "/usr/bin:/bin", HOME = work }, tmp = true } },
    stdout = "capture", stderr = "capture", stdin = "null", timeout_ns = Clock.seconds(25) }))
  expect(result.ok and (result.stdout or ""):find("^git version [^\n]*\n1\nbuilt\n$") ~= nil, result)
end

--- A profile is macOS's: where Landlock and seccomp hold a child there is
--- none to give, and a call that does is wrong rather than refused.
local function test_a_seatbelt_profile_is_no_argument_where_there_is_no_seatbelt()
  if assert(sys.uname()).sysname == "Darwin" then
    Test.skip("macOS takes a profile: the tests above start a child under one")
  end
  local process = require("internal.cosmic.process")
  local ok, why = pcall(process.spawn, { path = "/nowhere", argv = { "/nowhere" },
    sandbox = { seatbelt = { profile = "(version 1)\n", parameters = {} } } })
  assert(not ok and tostring(why):find("seatbelt is macOS's", 1, true) ~= nil, tostring(why))
end
