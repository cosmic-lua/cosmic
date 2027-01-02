--- `cosmic sandbox` (cmd/cosmic/sandbox.tl), run in this process with the start
--- stood in for: what its command line asks of [`Child.run`], what it
--- refuses before starting anything, how it reports the program's end,
--- and that every field of a policy has a flag.
--- cmd/cosmic/sandbox_tool_test.tl starts programs in a sandbox.

local bare_fixture = require("internal.build.bare_fixture")
local bare = require("internal.build.bare")
local Child = require("cosmic.child")
local Verb = require("cmd.cosmic.help.sandbox")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Sandbox = require("cosmic.sandbox")
local Shape = require("cosmic.shape")
local type Stream = require("cosmic.stream")
local type sandbox_node = require("cmd.cosmic.sandbox_node")
local type TsNode = require("cosmic.tailscale.node")
local sys = require("cosmic.sys")
local sandbox = require("cmd.cosmic.sandbox")
local searchable = require("internal.build.searchable")
local support = require("internal.build.test_support_fixture")
local ShapeFixture = require("internal.build.shape_fixture")

local record Ran
  mut code: integer
  mut err: string
  --- What it wrote to standard output (`--explain`).
  mut out: string
  --- What it asked to start: nil when it started nothing, and then `opts` is empty.
  mut argv?: {string}
  mut opts: Child.Options
end

--- What a stood-in start returns: a result, or nil and why.
local record Answer
  result?: Child.Result
  why?: string
  --- What standard input holds, for `--database -`; a read that fails when nil.
  stdin?: string
  --- What looks at the start while it runs, before the run cleans up.
  started?: function(opts: Child.Options)
end

local function finished(code: integer?, signal?: integer, timed_out?: boolean): Child.Result
  return { code = code, signal = signal, ok = code == 0, timed_out = timed_out == true,
    captured = {}, truncated = false }
end

--- Runs the verb on `words`, its start returning `answer` (the program
--- exits 0 when none is given), and says what it asked to start.
local function run(words: {string}, answer?: Answer): Ran
  local ran: Ran = { code = -1, err = "", out = "", opts = { timeout_ns = Child.FOREVER } }
  local given = answer or { result = finished(0) }
  local got = bare_fixture.capture(function(io: bare_fixture.Writers): integer
    return sandbox.run(bare_fixture.argv("sandbox", words), {
      err = io.err,
      out = io.out,
      run = function(command: {string}, opts: Child.Options): Child.Result?, string
        ran.argv, ran.opts = command, opts
        local started = given.started
        if started ~= nil then started(opts) end
        local result = given.result
        if result == nil then
          return nil, (assert(given.why, "a run that gives no result says why"))
        end
        return result, ""
      end,
      stdin = bare.stdin_of(given.stdin),
    })
  end)
  ran.code, ran.out, ran.err = got.code, got.out, got.err
  return ran
end

local function refused(words: {string}): Ran
  local ran = run(words)
  assert(ran.code == 2, table.concat(words, " ") .. ": " .. tostring(ran.code) .. " " .. ran.err)
  assert(ran.argv == nil, "nothing starts")
  assert(ran.err:find("^cosmic: sandbox: "), ran.err)
  return ran
end

--- The letters `policy` grants `path`, or "".
local function letters(policy: Sandbox.Policy, path: string): string
  for _, grant in ipairs(Sandbox.paths(policy)) do
    if grant.path == path then return grant.letters end
  end
  return ""
end

local function same(got: {string}?, want: {string})
  assert(table.concat(got or {}, "|") == table.concat(want, "|"),
    table.concat(got or {}, "|") .. " is not " .. table.concat(want, "|"))
end

local function test_each_option_sets_its_field()
  local ran = run({ "--grant", "a", "--grant", "b:rx", "--grant", "c:rwc", "--grant", "d:rwxc", "--", "prog" })
  assert(ran.code == 0 and ran.err == "", ran.err)
  local policy = assert(ran.opts.policy)
  assert(letters(policy, "a") == "r" and letters(policy, "b") == "rx", letters(policy, "b"))
  assert(letters(policy, "c") == "rwc" and letters(policy, "d") == "rwxc")
  same(ran.argv, { "prog" })

  ran = run({ "--system", "--programs", "--isolate", "file", "--isolate", "proc", "--promise", "nest",
    "--network", "--connect", "github.com:443", "--loopback", "127.0.0.2", "--env", "HOME",
    "--env", "TERM", "--set-env", "LANG=C", "--set-env", "EMPTY=", "--tmp", "prog" })
  policy = assert(ran.opts.policy)
  same(Sandbox.profiles(policy), { "system", "programs" })
  same(policy.isolate, { "file", "proc" })
  same(Sandbox.calls(policy), { "fork", "nest" }) -- fork is of --programs
  same(Sandbox.connects(policy), { "*:*", "github.com:443" })
  same(Sandbox.loopback(policy), { "127.0.0.2" })
  same(Sandbox.env(policy), { "HOME", "TERM" })
  assert(assert(assert(policy.setup).set_env)["LANG"] == "C" and assert(assert(policy.setup).set_env)["EMPTY"] == "" and assert(policy.setup).tmp == true)

  ran = run({ "--open-files", "64", "--file-bytes", "0", "--cpu-seconds", "9", "--processes", "5",
    "--fd", "3", "--fd", "7", "--timeout", "30", "prog" })
  local limits = assert(assert(ran.opts.policy).limits)
  assert(limits.open_files == 64 and limits.file_bytes == 0 and limits.cpu_seconds == 9 and
      limits.processes == 5)
  assert(assert(ran.opts.fds)[3] == 3 and assert(ran.opts.fds)[7] == 7 and assert(ran.opts.fds)[4] == nil)
  assert(ran.opts.timeout_ns == 30000000000, tostring(ran.opts.timeout_ns))
  assert(run({ "--timeout", "0.2", "prog" }).opts.timeout_ns == 200000000)
  assert(ran.opts.env == nil, "the policy's environment alone")
  assert(ran.opts.cwd == nil, "this process's own directory")

  ran = run({ "--cwd", "work", "--grant", ".", "prog" })
  assert(ran.code == 0 and ran.opts.cwd == "work" and letters(assert(ran.opts.policy), ".") == "r", ran.err)
end

local function test_network_grants_every_host_and_port()
  local ran = run({ "--network", "prog" })
  assert(ran.code == 0, ran.err)
  same(Sandbox.connects(assert(ran.opts.policy)), { "*:*" })
end

local function test_a_credential_names_a_variable_and_its_one_host()
  local ran = run({ "--credential", "TOKEN@api.github.com", "--credential", "TOKEN@uploads.github.com", "prog" })
  assert(ran.code == 0, ran.err)
  local held = Sandbox.credentials(assert(ran.opts.policy))
  assert(#held == 2 and held[1]!.credential == "TOKEN" and held[1]!.host == "api.github.com" and
      held[2]!.host == "uploads.github.com")
  same(Sandbox.connects(assert(ran.opts.policy)), {})
  for _, text in ipairs({ "TOKEN", "TOKEN@", "@h.test", "TOKEN@h.test:443", "TOKEN@*", "TOKEN@*.test", "TOKEN@10.0.0.1", "TOKEN@h.test/x" }) do
    refused({ "--credential", text, "prog" })
  end
end

local function test_cwd_is_given_once()
  local ran = refused({ "--cwd", "a", "--cwd", "b", "prog" })
  assert(ran.err:find("--cwd is given more than once", 1, true), ran.err)
end

local function test_a_policy_with_no_option_is_the_empty_one()
  local ran = run({ "prog" })
  assert(ran.code == 0)
  local policy = assert(ran.opts.policy)
  assert(#(policy.grants or {}) == 0 and #Sandbox.profiles(policy) == 0 and (policy.setup or {}).tmp ~= true)
  assert(ran.opts.timeout_ns == Child.FOREVER and next(assert(ran.opts.fds)) == nil)
end

local function test_a_value_is_the_next_word_or_follows_an_equals_sign()
  local ran = run({ "--grant=a b", "--set-env=PATH=/x=y", "--timeout=5", "--grant=c:d:r", "--cap=e", "prog" })
  local policy = assert(ran.opts.policy)
  assert(letters(policy, "a b") == "r" and letters(policy, "c:d") == "r", "a path may hold a colon")
  local cap = assert(Sandbox.caps(policy)[1])
  assert(cap.at_most == "e" and cap.letters == "r", "a cap with no letters holds to r")
  assert(assert(assert(policy.setup).set_env)["PATH"] == "/x=y" and ran.opts.timeout_ns == 5000000000)
end

local function test_the_program_is_the_first_word_no_option_claims()
  local function slot(words: {string}): integer?
    return sandbox.program_slot(bare_fixture.argv("sandbox", words))
  end
  assert(slot({ "ls", "-l" }) == 2)
  assert(slot({ "--grant", "/a", "--tmp", "ls", "--help" }) == 5)
  assert(slot({ "--grant=/a", "ls" }) == 3)
  assert(slot({ "--", "--odd-name" }) == 3)
  assert(slot({ "--grant", "--", "ls" }) == 4, "an option's value is the next word")
  assert(slot({ "--tmp" }) == nil)
  assert(slot({ "--grant", "/a", "--" }) == nil)
  assert(slot({}) == nil)
end

local function test_words_after_the_program_are_the_programs()
  local ran = run({ "--system", "ls", "--grant", "x", "-l", "--", "--tmp" })
  same(ran.argv, { "ls", "--grant", "x", "-l", "--", "--tmp" })
  assert(#Sandbox.paths(assert(ran.opts.policy)) == 0 and (assert(ran.opts.policy).setup or {}).tmp ~= true)
  ran = run({ "--", "--grant", "x" })
  same(ran.argv, { "--grant", "x" })
  ran = run({ "--grant", "a", "--", "prog", "--", "b" })
  same(ran.argv, { "prog", "--", "b" })
  assert(letters(assert(ran.opts.policy), "a") == "r")
  ran = run({ "prog", "" })
  same(ran.argv, { "prog", "" })
end

local function test_a_line_without_a_program_or_with_an_unknown_option_is_refused()
  for _, words in ipairs({ {}, { "--tmp" }, { "--grant", "a" }, { "--grant", "a", "--" }, { "--" } }) do -- checked: literal_needs_type
    assert(refused(words).err:find("give a program", 1, true))
  end
  assert(refused({ "--no-such", "ls" }).err:find("--no-such", 1, true))
  assert(refused({ "-x", "ls" }).err:find("-x", 1, true))
  assert(refused({ "--grant" }).err:find("--grant needs a value", 1, true))
  assert(refused({ "--tmp=1", "ls" }).err:find("--tmp takes no value", 1, true))
  assert(refused({ "--grant", "--tmp", "ls" }).err:find("--grant needs a value", 1, true))
end

local function test_user_names_the_user_and_group_by_number()
  local ran = run({ "--user", "1000", "prog" })
  assert(ran.code == 0 and assert(assert(ran.opts.policy).setup).user == 1000 and assert(assert(ran.opts.policy).setup).group == nil, ran.err)
  ran = run({ "--user=1000:100", "prog" })
  assert(assert(assert(ran.opts.policy).setup).user == 1000 and assert(assert(ran.opts.policy).setup).group == 100, ran.err)
  for _, given in ipairs({ "0", "me", "1000:", ":100", "1000:0", "4294967295", "1:2:3" }) do
    local why = refused({ "--user", given, "prog" }).err
    assert(why:find("--user takes UID or UID:GID", 1, true), given .. ": " .. why)
  end
  assert(refused({ "--user", "1", "--user", "2", "prog" }).err:find("more than once", 1, true))
end

local function test_a_number_is_a_whole_one_in_range()
  for _, case in ipairs({
      { "--open-files", "0" }, { "--open-files", "ten" }, { "--open-files", "1.5" },
      { "--open-files", "-1" }, { "--file-bytes", "-1" }, { "--cpu-seconds", "0" },
      { "--processes", "0" }, { "--processes", "99999999999999999999" },
      { "--open-files", "1", "--open-files", "2" },
      { "--fd", "2" }, { "--fd", "256" }, { "--fd", "x" },
      { "--timeout", "0" }, { "--timeout", "x" }, { "--timeout", "99999999999" },
      { "--timeout", "1", "--timeout", "2" },
  }) do
    local words: mut {string} = {}
    for _, word in ipairs(case) do
      words[#words + 1] = word
    end
    words[#words + 1] = "prog"
    local ran = refused(words)
    assert(ran.err:find(support.nth(case, 1), 1, true), ran.err)
  end
end

local function test_a_grant_names_its_letters_and_the_decoder_judges_them()
  local ran = refused({ "--grant", ".:xr", "prog" })
  assert(ran.err:find("rwxcu", 1, true) and ran.err:find("$.grants[0].letters", 1, true), ran.err)
  assert(not ran.err:find("sandbox: sandbox:", 1, true), ran.err)
  assert(refused({ "--grant", ".:rz", "prog" }).err:find("--grant .:rz: `z` is not a grant letter", 1, true))
  assert(refused({ "--cap", ".git:rw", "prog" }).err:find("--cap .git:rw: a cap leaves r or rx", 1, true))
  assert(refused({ "--grant", "", "prog" }).err:find("$.grants[0].path", 1, true))
  assert(refused({ "--grant", "../x", "prog" }).err:find("..", 1, true))
end

local function test_the_other_values_are_the_decoders_too()
  assert(refused({ "--isolate", "net", "prog" }).err:find("$.isolate[0]", 1, true))
  assert(refused({ "--promise", "all", "prog" }).err:find("$.grants[0].calls", 1, true))
  assert(refused({ "--connect", "nohost", "prog" }).err:find("$.grants[0].connect", 1, true))
  assert(refused({ "--loopback", "10.0.0.1", "prog" }).err:find("$.grants[0].loopback", 1, true))
  assert(refused({ "--set-env", "NOVALUE", "prog" }).err:find("NAME=VALUE", 1, true))
  assert(refused({ "--set-env", "A=1", "--set-env", "A=2", "prog" }).err:find("two values", 1, true))
  local valued = refused({ "--env", "A=secret", "prog" }).err
  assert(valued:find("to give A a value, write --set-env NAME=VALUE", 1, true) ~= nil, valued)
  assert(valued:find("secret", 1, true) == nil, valued)
end

local function test_a_connect_is_the_starts_to_serve_and_its_failure_is_the_starts(tmp: string)
  assert(Fs.write(tmp .. "/there", "x"))
  assert(sys.chmod(tmp .. "/there", 493))
  local ran = run({ "--connect", "github.com:443", tmp .. "/there" },
    { why = "child: start: sandbox: relay: the relay ended (status 1) before it served" })
  assert(ran.code == 125, tostring(ran.code) .. ran.err)
  assert(ran.err:find("relay: the relay ended", 1, true), ran.err)
  same(Sandbox.connects(assert(ran.opts.policy)), { "github.com:443" })
end

--- Runs the verb on `words` with the relay's client stood in for: the words
--- it was given, or nil when it was not run, and the verb's status.
local function client_of(words: {string}): {string}?, integer
  local argv = bare_fixture.argv("sandbox", words)
  local given: support.Cell<{string}> = {}
  local started: support.Cell<boolean> = { value = false }
  local code = sandbox.run(argv, {
    err = function(_: string) end,
    run = function(_: {string}, _: Child.Options): Child.Result?, string
      started.value = true
      return finished(0), ""
    end,
    connect = function(args: {string}): integer
      given.value = args
      return 42
    end,
  })
  assert(started.value ~= true or given.value == nil, "the client and a program are not both run")
  return given.value, code
end

local function test_a_connect_right_after_the_verb_is_the_relays_client()
  local given, code = client_of({ "connect", "github.com", "22" })
  same(given, { "github.com", "22" })
  assert(code == 42, "its status is the verb's: " .. tostring(code))
  same(client_of({ "connect" }), {})
  -- Only the bare word after the verb: every other place is a program's.
  assert(client_of({ "--system", "connect", "github.com", "22" }) == nil, "after an option it is a program")
  assert(client_of({ "--", "connect", "github.com", "22" }) == nil, "after -- it is a program")
  assert(client_of({ "prog", "connect", "github.com", "22" }) == nil, "after a program it is an argument")
  assert(assert(run({ "--", "connect" }).argv)[1] == "connect",
    "a program of that name is still run")
  same(run({ "--", "connect", "a", "b" }).argv, { "connect", "a", "b" })
  same(run({ "--system", "connect" }).argv, { "connect" })
end

--- A node that is only handed on.
local class NoNode is TsNode.Dialer
  function status(self): (TsNode.Status) | (nil, Failure)
    return nil, Failure.new("asked")
  end

  function dial_duplex(self, _host: string, _port: integer, _timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
    return nil, Failure.new("asked")
  end
end

--- A run with `--tailnet-node` starts the program through the node it
--- joined, in place of the machine's, and one with no node starts nothing.
local function test_a_tailnet_node_takes_the_place_of_the_machines()
  local node: NoNode = {}
  local failed: sandbox_node.Failed = function(_: string, _: integer, _: Failure) end
  local dir, granted, seen = "", "", 0
  local function runs(joins: boolean): integer, string
    local got = bare_fixture.capture(function(io: bare_fixture.Writers): integer
      return sandbox.run(bare_fixture.argv("sandbox", { "--tailnet-node", "keys", "--cwd", "/w", "--grant", "a:rw",
        "--grant", "/b", "--system", "--connect", "tag:db:5432", "prog" }), {
          err = io.err,
          run = function(_: {string}, opts: Child.Options): Child.Result?, string
            assert(opts.tailnet == node and opts.tailscale == nil, "the node was not handed on")
            assert(opts.route_failed == failed, "what is told of a connection not made was not handed on")
            seen = seen + 1
            return finished(3), ""
          end,
          join = function(opts: sandbox_node.Options): Child.Result?, string
            dir, granted = opts.state, " " .. table.concat(opts.granted, " ") .. " "
            if not joins then return nil, "the tailnet node: no" end
            return opts.run(node, failed)
          end,
        })
    end)
    return got.code, got.err
  end
  assert(runs(true) == 3 and seen == 1)
  assert(dir == "/w/keys", dir)
  -- A profile's own paths too: they may hold the directory as a grant's do.
  local system = Sandbox.paths(assert(Sandbox.profile("system")))
  assert(#system > 0)
  for _, path in ipairs({ "/w/a", "/b", system[1]!.path }) do
    assert(granted:find(" " .. path .. " ", 1, true) ~= nil, path .. " is not in" .. granted)
  end
  local code, err = runs(false)
  assert(code == 125 and seen == 1 and err:find("^cosmic: sandbox: the tailnet node: no") ~= nil, err)
  assert(run({ "--connect", "tag:db:5432", "prog" }).opts.tailnet == nil)
end

local function test_a_tailnet_node_is_refused_where_it_has_no_use()
  assert(refused({ "--tailnet-node", "d", "prog" }).err:find("give one, as --connect tag:db:5432", 1, true) ~= nil)
  assert(refused({ "--tailnet-node", "d", "--network", "prog" }).err:find("--connect", 1, true) ~= nil)
  assert(refused({ "--tailnet-node", "", "--connect", "a:1", "prog" }).err:find("takes a directory", 1, true) ~= nil)
  assert(refused({ "--tailnet-node", "d", "--tailnet-node", "e", "--connect", "a:1", "prog" }).err:find("more than once", 1, true) ~= nil)
  assert(refused({ "--tailnet-node", "d", "--connect", "a:1", "--explain", "prog" }).err:find("--explain", 1, true) ~= nil)
end

local function test_the_relays_decision_lines_go_to_the_verbs_standard_error()
  assert(run({ "--connect", "github.com:443", "prog" }).opts.relay_log == "inherit")
end

local function test_the_programs_end_is_the_exit_status()
  assert(run({ "p" }, { result = finished(0) }).code == 0)
  assert(run({ "p" }, { result = finished(3) }).code == 3)
  assert(run({ "p" }, { result = finished(255) }).code == 255)
  local killed = run({ "p" }, { result = finished(nil, 9) })
  assert(killed.code == 137 and killed.err == "", killed.err)
  assert(run({ "p" }, { result = finished(nil, 15) }).code == 143)
  local late = run({ "--timeout", "2", "p" }, { result = finished(nil, 15, true) })
  assert(late.code == 124 and late.err:find("timed out after 2 s", 1, true) ~= nil, late.err)
  local quiet = run({ "p" }, { result = finished(0) })
  assert(quiet.err == "", "nothing is said when the program starts")
  -- A program ended for its relay's death exits as the SIGKILL it was, and the verb says whose it was.
  local lost: Child.Result = { signal = 9, ok = false, timed_out = false, captured = {}, truncated = false,
    relay_died = true }
  local orphaned = run({ "p" }, { result = lost })
  assert(orphaned.code == 137 and orphaned.err == "cosmic: sandbox: the network relay died, so the program was ended\n",
    orphaned.err)
end

--- A loader that is not granted a library says only that the file is not there, and exits 127.
local function test_a_program_that_exits_127_without_the_systems_files_gets_a_hint(tmp: string)
  local loaded, plain = tmp .. "/loaded", tmp .. "/plain"
  assert(Fs.write(loaded, "#!/bin/sh\n"))
  assert(Fs.write(plain, "x"))
  local ran = run({ loaded }, { result = finished(127) })
  assert(ran.code == 127 and ran.err:find("--system grants the system's", 1, true) ~= nil, ran.err)
  if Proc.find("sh") ~= nil and Sandbox.interpreter(assert(Proc.find("sh"))) ~= nil then
    assert(run({ "sh" }, { result = finished(127) }).err:find("--system", 1, true) ~= nil, "a name of the PATH")
  end
  for _, words in ipairs({ { "--system", loaded }, { plain } }) do
    ran = run(words, { result = finished(127) })
    assert(ran.code == 127 and ran.err == "", ran.err)
  end
  assert(run({ loaded }, { result = finished(1) }).err == "")
end

local function test_a_start_that_fails_exits_125_with_the_reason(tmp: string)
  assert(Fs.write(tmp .. "/there", "x"))
  assert(sys.chmod(tmp .. "/there", 493))
  local ran = run({ tmp .. "/there" }, { why = "child: start: Landlock is not available" })
  assert(ran.code == 125 and ran.err == "cosmic: sandbox: child: start: Landlock is not available\n",
    tostring(ran.code) .. ran.err)
  same(ran.argv, { tmp .. "/there" })
end

local function test_a_program_that_is_not_there_exits_127(tmp: string)
  local ran = run({ tmp .. "/absent" },
    { why = "child: start: sandbox: " .. tmp .. "/absent: No such file or directory" })
  assert(ran.code == 127, tostring(ran.code) .. ran.err)
  assert(ran.err:find("No such file", 1, true))
  ran = run({ "zzqqx-no-such-program" }, { why = "child: start: zzqqx-no-such-program: No such file or directory" })
  assert(ran.code == 127, tostring(ran.code) .. ran.err)
end

local function test_127_is_only_for_a_failure_that_is_the_program_not_found(tmp: string)
  local ran = run({ "zzqqx-no-such-program" }, { why = "child: start: cwd \"/x\" does not exist" })
  assert(ran.code == 125 and ran.err:find("cwd", 1, true) ~= nil, tostring(ran.code) .. ran.err)
  ran = run({ tmp .. "/absent" }, { why = "child: start: grant /y: No such file or directory" })
  assert(ran.code == 125, tostring(ran.code) .. ran.err)
end

local function test_a_program_that_cannot_be_run_exits_126(tmp: string)
  assert(Fs.write(tmp .. "/plain", "x"))
  assert(sys.chmod(tmp .. "/plain", 420))
  local ran = run({ tmp .. "/plain" }, { why = "child: start: Permission denied" })
  assert(ran.code == 126 and ran.err:find("Permission denied", 1, true) ~= nil, tostring(ran.code) .. ran.err)
  -- Where it can run, a failure is the start's.
  assert(Fs.write(tmp .. "/runs", "x"))
  assert(sys.chmod(tmp .. "/runs", 493))
  assert(run({ tmp .. "/runs" }, { why = "child: start: sandbox: not granted" }).code == 125)
end

local function test_a_relative_program_is_judged_from_cwd(tmp: string)
  assert(Fs.mkdirs(tmp .. "/work"))
  assert(Fs.write(tmp .. "/work/plain", "x"))
  assert(sys.chmod(tmp .. "/work/plain", 420))
  local ran = run({ "--cwd", tmp .. "/work", "./plain" }, { why = "child: start: Permission denied" })
  assert(ran.code == 126, tostring(ran.code) .. ran.err)
end

local function test_childs_hint_about_a_path_search_is_left_out()
  local ran = run({ "zzqqx-no-such-program" }, { why = "child: start: grant /nope: No such file or " ..
      "directory: \"zzqqx-no-such-program\" is run as a path, with no PATH search, and no " ..
      "directory of this process's PATH holds a program it may run there either" })
  assert(ran.code == 125, tostring(ran.code) .. ran.err)
  assert(ran.err == "cosmic: sandbox: child: start: grant /nope: No such file or directory\n", ran.err)
end

--- `--database` names the file the policy runs the program on, resolved
--- against `--cwd`; with no command it is this program that runs.
local function test_database_sets_the_policys_database(tmp: string)
  assert(Fs.mkdirs(tmp .. "/work"))
  assert(Fs.write(tmp .. "/work/p.db", "not a database\n"))
  -- The policy holds the real path.
  local real = assert(sys.realpath(tmp .. "/work/p.db"))
  local ran = run({ "--database", tmp .. "/work/p.db", "--", "prog", "a" })
  assert(ran.code == 0 and ran.err == "", ran.err)
  assert(assert(assert(assert(ran.opts.policy).setup).database).path == real, tostring(assert(assert(assert(ran.opts.policy).setup).database).path))
  same(ran.argv, { "prog", "a" })
  ran = run({ "--cwd", tmp .. "/work", "--database=p.db" })
  assert(ran.code == 0 and ran.err == "", ran.err)
  assert(assert(assert(assert(ran.opts.policy).setup).database).path == real, tostring(assert(assert(assert(ran.opts.policy).setup).database).path))
  same(ran.argv, { (assert(Proc.executable())) })
  local missing = run({ "--database", tmp .. "/absent.db", "prog" })
  assert(missing.code == 125 and missing.argv == nil, missing.err)
  assert(missing.err:find("absent.db", 1, true), missing.err)
end

--- The program a run seals is in a directory only this user may search, whatever the umask, which the start is told is
--- the run's own.
local function test_a_sealed_program_is_shut_to_other_users()
  for _, umask in ipairs({ 0, 63 }) do
    local before = sys.umask(umask)
    local _ <close> = Defer.new(function()
      local _ = sys.umask(before)
    end)
    local seen: mut {string} = {}
    local ran = run({ "--database", "-", "--", "prog" }, { result = finished(0), stdin = "sealed\n",
      started = function(opts: Child.Options)
        local path = assert(assert(assert(opts.policy).setup).database).path
        assert(opts.own_database == true, "the start is to give it to the program's user")
        seen[1] = ("%04o"):format(assert(sys.stat(Fs.dirname(path))).mode & 4095)
      end })
    assert(ran.code == 0, ran.err)
    assert(seen[1] == "0700", "umask " .. tostring(umask) .. ": " .. tostring(seen[1]))
  end
end

--- `--database -` keeps standard input in a file of the run's own, which the policy names and the run's
--- end removes; a read that fails is refused.
local function test_database_dash_reads_standard_input()
  local ran = run({ "--database", "-", "--", "prog", "a" }, { result = finished(0), stdin = "sealed\n" })
  assert(ran.code == 0 and ran.err == "", ran.err)
  local path = assert(assert(assert(assert(ran.opts.policy).setup).database).path)
  assert(path:find("/program.db$") ~= nil, path)
  assert(not assert(Fs.status(path)).exists, path .. " is left after the run")
  same(ran.argv, { "prog", "a" })
  local failed = run({ "--database", "-", "--", "prog" })
  assert(failed.code == 2 and failed.err:find("--database -: standard input: none in this test", 1, true) ~= nil,
    tostring(failed.code) .. failed.err)
  assert(failed.argv == nil, "nothing starts")
end

--- Each of the three options names the database the program runs on, so
--- no two go together, and `--closure` takes this program and a script.
local function test_the_database_options_are_refused_where_they_conflict()
  local function refusing(words: {string}, needle: string)
    local ran = refused(words)
    assert(ran.err:find(needle, 1, true), table.concat(words, " ") .. ": " .. ran.err)
  end
  refusing({ "--closure", "--modules", "a", "--", "prog", "x.tl" }, "--closure and --modules cannot be used together")
  refusing({ "--closure", "--database", "d", "--", "prog", "x.tl" }, "--closure and --database cannot be used together")
  refusing({ "--modules", "a", "--database", "d", "prog" }, "--modules and --database cannot be used together")
  refusing({ "--closure", "--modules", "a", "--database", "d", "prog", "x.tl" },
    "--closure and --modules and --database cannot be used together")
  refusing({ "--closure" }, "--closure runs a script")
  refusing({ "--closure", "--", "prog" }, "--closure runs a script")
  refusing({ "--database", "a", "--database", "b", "prog" }, "--database is given more than once")
  refusing({ "--modules", "a", "--modules", "b", "prog" }, "--modules is given more than once")
  refusing({ "--modules", "a,,b", "prog" }, "--modules takes module names")
  refusing({ "--modules", "", "prog" }, "--modules takes module names")
  -- After the program it is the program's own.
  same(run({ "prog", "--closure" }).argv, { "prog", "--closure" })
end

--- The fields of [`Sandbox.Policy`], from its declaration.
local POLICY <const> = Shape.record_of("cosmic.sandbox.Policy")

--- Words that set each field of the policy and of its limits, to a value
--- the test reads back. A field added to the record fails the test below
--- until it has a flag and a line here.
local samples <const>: {string:{string}} = {
  profile = { "--system" }, grants = { "--grant", "x" }, isolate = { "--isolate", "proc" },
  loopback = { "--loopback", "127.0.0.2" }, at_most = { "--cap", ".git" }, env = { "--env", "X" },
  set_env = { "--set-env", "X=1" }, tmp = { "--tmp" }, whole = { "--whole" },
  open_files = { "--open-files", "5" }, file_bytes = { "--file-bytes", "5" },
  cpu_seconds = { "--cpu-seconds", "5" }, processes = { "--processes", "5" },
  tmp_bytes = { "--tmp-bytes", "5" }, memory_bytes = { "--memory-bytes", "5" },
  cpu_percent = { "--cpu-percent", "5" },
  user = { "--user", "5" }, group = { "--user", "5:6" },
}

--- The fields no flag sets, each with why.
local exempt <const>: {string:string} = {
  set_env_digests = "what encode writes in place of set_env's values; a policy that holds one " ..
    "and no value cannot start a program, so a command line has no use for it",
  database = "--database, --modules and --closure each name the database, and set it only once " ..
    "it is sealed or resolved (test_database_sets_the_policys_database)",
  mark = "only Sandbox.end_marked, which has no verb, ends what a mark finds; the program that " ..
    "keeps the mark sets it",
}

--- The options that set no field of the policy by themselves: the descriptors handed over and the
--- wall-clock limit, and the ones that give a field another option gives (checked in
--- test_each_option_sets_its_field).
local others <const>: {string:boolean} = {
  ["--fd"] = true, ["--timeout"] = true, ["--cwd"] = true,
  ["--network"] = true, ["--tailnet-node"] = true,
  ["--programs"] = true, ["--promise"] = true, ["--connect"] = true, ["--credential"] = true, ["--explain"] = true,
  ["--database"] = true, ["--modules"] = true, ["--closure"] = true,
}

--- The policy the verb builds from `words` and a program.
local function policy_after(words: {string}): {string:any}
  local line: mut {string} = {}
  for _, word in ipairs(words) do
    line[#line + 1] = word
  end
  line[#line + 1] = "prog"
  local ran = run(line)
  assert(ran.code == 0, support.nth(words, 1) .. ": " .. ran.err)
  return assert(ran.opts.policy) as {string:any} -- checked: cast_refused
end

--- Whether a field holds something: a non-empty list or map, or a value.
local function holds(value: any): boolean
  if type(value) == "table" then return next(value as {any:any}) ~= nil end -- checked: cast_refused
  return value ~= nil and value ~= false
end

--- Whether the policy the verb builds from `words` and a program sets
--- the field `name` of its `setup`.
--- Whether the policy the verb builds from `words` holds a `name` grant: profile, env or loopback.
local function grant_holds(words: {string}, name: string): boolean
  local line: mut {string} = {}
  for _, word in ipairs(words) do
    line[#line + 1] = word
  end
  line[#line + 1] = "prog"
  local ran = run(line)
  assert(ran.code == 0, support.nth(words, 1) .. ": " .. ran.err)
  local policy = assert(ran.opts.policy)
  if name == "profile" then return #Sandbox.profiles(policy) > 0 end
  if name == "env" then return #Sandbox.env(policy) > 0 end
  if name == "at_most" then return #Sandbox.caps(policy) > 0 end
  return #Sandbox.loopback(policy) > 0
end

local function setup_holds(words: {string}, name: string): boolean
  local line: mut {string} = {}
  for _, word in ipairs(words) do
    line[#line + 1] = word
  end
  line[#line + 1] = "prog"
  local ran = run(line)
  assert(ran.code == 0, support.nth(words, 1) .. ": " .. ran.err)
  local setup = assert(ran.opts.policy).setup or {}
  if name == "tmp" then return setup.tmp == true end
  if name == "whole" then return setup.whole == true end
  if name == "set_env" then return next(setup.set_env or {}) ~= nil end
  if name == "user" then return setup.user ~= nil end
  if name == "group" then return setup.group ~= nil end
  if name == "database" then return setup.database ~= nil end
  return setup.set_env_digests ~= nil
end

--- `--explain` prints the layers a start would hold the program to, a line
--- each, and starts nothing; a start that would be refused exits 125.
local function test_explain_prints_the_layers_and_starts_nothing(tmp: string)
  local own = assert(Proc.executable())
  -- The user a root caller's program runs as searches only what every user may.
  searchable.open(tmp)
  local ran = run({ "--explain", "--grant", tmp, "--promise", "fork", "--cpu-seconds", "5", "--memory-bytes",
    "7", "--", own, "print hi" })
  if ran.code ~= 0 and assert(sys.uname()).sysname == "Darwin" then
    assert(ran.err:find("Seatbelt", 1, true) ~= nil, ran.err)
    return
  end
  assert(ran.code == 0, tostring(ran.code) .. " " .. ran.err)
  assert(ran.argv == nil, "--explain started a program")
  for _, line in ipairs({ "\nboot: r ", "calls: fork\n", "exec: refused (no x in the last ruleset)\n",
      "sockets: none\n", "root: the host's\n", "relay: none\n", "loopback: none\n" }) do
    assert(ran.out:find(line, 1, true) ~= nil, line .. " is not in:\n" .. ran.out)
  end
  assert(ran.out:find("\ncgroup: memory_bytes=7\n", 1, true) ~= nil, ran.out)
  assert(ran.out:find("^landlock: ") ~= nil and ran.out:find(" cpu=5 ", 1, true) ~= nil, ran.out)
  local gone = run({ "--explain", "--", tmp .. "/absent" })
  assert(gone.code == 125 and gone.out == "" and gone.argv == nil, tostring(gone.code) .. " " .. gone.err)
end

local function test_every_policy_field_has_a_flag()
  local fields = assert(ShapeFixture.described(POLICY.spec).fields)
  local names: mut {string} = {}
  for name in pairs(fields) do
    names[#names + 1] = name
  end
  table.sort(names)
  assert(ShapeFixture.described(POLICY.spec).kind == "record" and #names > 0)
  local seen: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    if exempt[name] == nil and name ~= "limits" and name ~= "setup" then
      local words = samples[name]
      assert(words ~= nil, "Policy." .. name .. " has no flag: add one to cosmic sandbox and to " ..
          "cmd.cosmic.help.sandbox's spec, and a sample here")
      assert(assert(Verb.spec)[support.nth(words, 1)] ~= nil, support.nth(words, 1) .. " is not in the spec")
      seen[support.nth(words, 1)] = true
      assert(holds(policy_after(words)[name]), support.nth(words, 1) .. " does not set Policy." .. name)
    end
  end
  local limits = fields["limits"]
  assert(limits ~= nil and limits.kind == "record" and next(assert(limits.fields)) ~= nil)
  for name in pairs(assert(limits.fields)) do
    local words = samples[name]
    assert(words ~= nil, "Policy.limits." .. name .. " has no flag: add one to cosmic sandbox " ..
        "and to cmd.cosmic.help.sandbox's spec, and a sample here")
    seen[support.nth(words, 1)] = true
    local set = policy_after(words)["limits"] as {string:any} -- checked: cast_refused
    assert(set[name] == 5, support.nth(words, 1) .. " does not set Policy.limits." .. name)
  end
  local setup = fields["setup"]
  assert(setup ~= nil and setup.kind == "record" and next(assert(setup.fields)) ~= nil)
  for name in pairs(assert(setup.fields)) do
    if exempt[name] == nil then
      local words = samples[name]
      assert(words ~= nil, "Policy.setup." .. name .. " has no flag: add one to cosmic sandbox " ..
          "and to cmd.cosmic.help.sandbox's spec, and a sample here")
      seen[support.nth(words, 1)] = true
      assert(setup_holds(words, name), support.nth(words, 1) .. " does not set Policy.setup." .. name)
    end
  end
  -- A grant's path and letters are one option's, its calls `--promise`'s, its connect
  -- `--connect`'s, and its credential and host `--credential`'s; a profile, env or loopback grant has a sample. `from` has none: it needs
  -- isolate file and names a host path; it waits on policy files.
  for _, arm in ipairs(assert(assert(assert(fields["grants"]).of).arms)) do
    for name in pairs(assert(arm.fields)) do
      local words = samples[name]
      if words ~= nil then
        seen[support.nth(words, 1)] = true
        assert(grant_holds(words, name), support.nth(words, 1) .. " gives no " .. name .. " grant")
      else
        assert(name == "path" or name == "letters" or name == "from" or name == "calls" or name == "connect" or name == "credential" or name == "host",
          "Policy.grants[]." .. name ..
            " has no flag: add one, and say so here")
      end
    end
  end
  for flag in pairs(Verb.spec or {}) do
    assert(seen[flag] == true or others[flag] == true, flag .. " sets no field of the policy")
  end
  for name in pairs(samples) do
    local sample = assert(samples[name], name .. " has a sample")
    assert(assert(Verb.spec)[support.nth(sample, 1)] ~= nil, name .. ": no such flag")
  end
end
