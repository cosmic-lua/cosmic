local Array = require("cosmic.array")
local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local String = require("cosmic.string")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local Failure = require("cosmic.failure")
local Fake = require("cosmic.fake")
local PolicyMerge = require("internal.build.policy_merge_fixture")

--- What a call answered, as a value a test compares: a failure fails the test.
local function text_of(call: function(): (string) | (nil, Failure)): string
  local value, why = call()
  assert(value ~= nil, tostring(why))
  return value
end

local function test_check_holds_letters_to_the_canonical_order_only_when_exact()
  local grant: Sandbox.Policy = { grants = { { path = "a", letters = "xr" } } }
  assert(Sandbox.check(grant).ok)
  local verdict = Sandbox.check(grant, true)
  local ok, why = verdict.ok, verdict.why
  assert(not ok and why:find("^sandbox: %$%.grants%[0%]%.letters: ") ~= nil and why:find('"rx"', 1, true) ~= nil, why)
  assert(Sandbox.check({ grants = { { path = "a", letters = "rx" } } }, true).ok)
  verdict = Sandbox.check({ grants = { { connect = "nope" } } })
  local bad, trouble = verdict.ok, verdict.why
  assert(not bad and trouble:find("$.grants[0].connect", 1, true) ~= nil, trouble)
end

local function test_split_grant_takes_the_letters_after_the_last_colon()
  local cases: {string:{string}} = {
    ["a"] = { "a", "r" }, ["a:rwc"] = { "a", "rwc" }, ["a:b:r"] = { "a:b", "r" }, ["a:"] = { "a:", "r" },
    [":r"] = { ":r", "r" }, ["a:1"] = { "a:1", "r" }, ["a:zz"] = { "a", "zz" },
  }
  for text, want in pairs(cases) do
    local given = Sandbox.split_grant(text)
    local got = given.path .. " " .. given.letters
    assert(got == table.concat(want, " "), text .. ": " .. got)
  end
end

--- A merged policy's loopback addresses come from many grants, so the failure names the address.
local function test_a_loopback_conflict_of_the_merged_policy_is_named_by_its_path()
  local none, why = Sandbox.union({ grants = { { loopback = "127.0.0.1" } } }, { grants = { { connect = "127.0.0.1:80" } } })
  assert(none == nil and tostring(why):find("^sandbox: %$%.grants: in the merged policy, \"127%.0%.0%.1\"") ~= nil, why)
  local verdict = Sandbox.check({ grants = { { connect = "127.0.0.1:80" }, { loopback = "127.0.0.2" }, { loopback = "127.0.0.1" } } })
  local ok, own = verdict.ok, verdict.why
  assert(not ok and own:find("^sandbox: %$%.grants%[2%]%.loopback: ") ~= nil, own)
end

local function test_check_reads_each_loopback_octet_as_a_number_up_to_255()
  for _, address in ipairs({ "127.0.0.1", "127.255.255.255", "127.0.0.255" }) do
    local verdict = Sandbox.check({ grants = { { loopback = address } } })
    local ok, why = verdict.ok, verdict.why
    assert(ok, address .. ": " .. tostring(why))
  end
  -- Octets past 255, of any length (one is more digits than an integer holds),
  -- or with a leading zero, or not digits, are refused with the address named.
  for _, address in ipairs({ "127.0.0.256", "127.0.0.1000", "127.0.0.99999999999999999999",
      "127.0.0.01", "127.0.0.", "127.0.0.x" }) do
    local verdict = Sandbox.check({ grants = { { loopback = address } } })
    local ok, why = verdict.ok, verdict.why
    assert(not ok, address)
    assert(why:find("is not an address of 127/8", 1, true), why)
  end
end

local function test_check_takes_an_ipv6_connect_host_in_brackets_only()
  for _, target in ipairs({ "[::1]:80", "[::]:80", "[1::]:80", "[1:2:3:4:5:6:7:8]:80", "[::ffff:1.2.3.4]:80", "[2001:db8::1]:*", "1.2.3.4:80", "example.com:443", "*:*", "*:443" }) do
    local verdict = Sandbox.check({ grants = { { connect = target } } })
    local ok, why = verdict.ok, verdict.why
    assert(ok, target .. ": " .. tostring(why))
  end
  local verdict = Sandbox.check({ grants = { { connect = "::1:80" } } })
  local bad, why = verdict.ok, verdict.why
  assert(not bad and why:find("brackets", 1, true) ~= nil, why)
end

local function test_merge_joins_the_letters_of_a_path_in_order()
  local out = PolicyMerge.merged(
    { grants = { { path = "/a", letters = "x" }, { path = "/b", letters = "c" } } },
    { grants = { { path = "/a", letters = "wr" }, { path = "/b", letters = "ur" } } })
  assert(#assert(out.grants) == 2)
  assert(Array.at(Sandbox.paths(out), 1).path == "/a" and Array.at(Sandbox.paths(out), 1).letters == "rwx")
  assert(Array.at(Sandbox.paths(out), 2).path == "/b" and Array.at(Sandbox.paths(out), 2).letters == "rcu")
end

local function test_merge_cuts_the_grants_at_a_cap_and_beneath_it()
  local out = PolicyMerge.merged(
    { grants = { { path = "/w", letters = "rwxc" }, { path = "/w/.git", letters = "rw" },
      { path = "/w/.git/hooks", letters = "rwx" }, { path = "/w/.git/objects", letters = "w" } } },
    { grants = { { at_most = "/w/.git", letters = "rx" }, { at_most = "/w/.git/", letters = "r" } } })
  local paths = Sandbox.paths(out)
  -- The cap of two policies on one path is what both leave; a grant left nothing is gone.
  assert(#paths == 3, tostring(#paths))
  assert(Array.at(paths, 1).path == "/w" and Array.at(paths, 1).letters == "rwxc")
  assert(Array.at(paths, 2).path == "/w/.git" and Array.at(paths, 2).letters == "r")
  assert(Array.at(paths, 3).path == "/w/.git/hooks" and Array.at(paths, 3).letters == "r")
  local caps = Sandbox.caps(out)
  assert(#caps == 1 and Array.at(caps, 1).at_most == "/w/.git" and Array.at(caps, 1).letters == "r")
end

local function test_allows_names_the_cap_that_cut_a_letter()
  local merged = PolicyMerge.merged({ grants = { { path = "/w", letters = "rwc" }, { at_most = "/w/.git", letters = "r" } } })
  assert(Sandbox.allows(merged, "/w/a", "w").ok)
  assert(Sandbox.allows(merged, "/w/.git/config", "r").ok)
  local verdict = Sandbox.allows(merged, "/w/.git/config", "w")
  local ok, why = verdict.ok, verdict.why
  assert(not ok and why:find("the cap of /w/.git leaves no w", 1, true) ~= nil, why)
  assert(not Sandbox.allows(merged, "/w/.git", "c").ok)
  assert(Sandbox.allows(merged, "/w/.gitignore", "w").ok)
end

local function test_live_caps_are_the_caps_a_grant_above_gives_more_than()
  local merged = PolicyMerge.merged({ grants = { { path = ".", letters = "rwxc" }, { path = "/r", letters = "r" },
    { at_most = ".git", letters = "r" }, { at_most = "/r/x", letters = "r" }, { at_most = "/w/.git", letters = "rx" },
    { at_most = "/elsewhere", letters = "r" } } })
  local live = Sandbox.live_caps(merged)
  assert(#live == 1, tostring(#live))
  assert(Array.at(live, 1).cap.at_most == ".git" and Array.at(live, 1).over == "wxc" and Array.at(live, 1).under.path == ".")
  -- Named beneath a base, a relative cap meets an absolute grant and the other way round.
  local mixed = PolicyMerge.merged({ grants = { { path = "/w", letters = "rwxc" }, { at_most = ".git", letters = "rx" } } })
  local held = Sandbox.live_caps(mixed, "/w")
  assert(#held == 1 and Array.at(held, 1).over == "wc" and Array.at(held, 1).under.path == "/w")
  assert(#Sandbox.live_caps(mixed) == 0)
end

local function test_check_refuses_a_cap_that_leaves_more_than_r_or_rx()
  for _, bad in ipairs({ "rw", "x", "", "rxc" }) do
    local verdict = Sandbox.check({ grants = { { at_most = ".git", letters = bad } } })
    local ok, why = verdict.ok, verdict.why
    assert(not ok and tostring(why):find("letters", 1, true) ~= nil, bad .. ": " .. tostring(why))
  end
  local verdict = Sandbox.check({ grants = { { at_most = "a/../b", letters = "r" } } })
  local up, up_why = verdict.ok, verdict.why
  assert(not up and tostring(up_why):find("..", 1, true) ~= nil, tostring(up_why))
  assert(not Sandbox.check({ grants = { { at_most = "", letters = "r" } } }).ok)
  assert(not Sandbox.check({ grants = { { at_most = "xr", letters = "xr" } } }, true).ok)
  assert(Sandbox.check({ grants = { { at_most = "xr", letters = "xr" } } }).ok)
end

local function test_merge_keeps_a_path_with_another_host_path_apart()
  local out = PolicyMerge.merged({ grants = {
    { path = "/a", letters = "r", from = "/x" }, { path = "/a", letters = "w" },
    { path = "/a", letters = "x", from = "/x" },
  } })
  assert(#assert(out.grants) == 2)
  assert(Array.at(Sandbox.paths(out), 1).from == nil and Array.at(Sandbox.paths(out), 1).letters == "w")
  assert(Array.at(Sandbox.paths(out), 2).from == "/x" and Array.at(Sandbox.paths(out), 2).letters == "rx")
end

local function test_merge_unions_lists_sorted_without_repeats()
  local out = PolicyMerge.merged(
    { grants = { { calls = "jit" }, { calls = "fork" }, { connect = "b:1" }, { connect = "a:1" }, { env = "B" }, { env = "A" }, { loopback = "127.0.0.2" } }, isolate = { "proc" } },
    { grants = { { calls = "fork" }, { calls = "fattr" }, { connect = "a:1" }, { env = "A" }, { env = "C" }, { loopback = "127.0.0.1" } }, isolate = { "file", "proc" } })
  assert(table.concat(Sandbox.calls(out), ",") == "fattr,fork,jit")
  assert(table.concat(Sandbox.env(out), ",") == "A,B,C")
  assert(table.concat(Sandbox.connects(out), ",") == "a:1,b:1")
  assert(table.concat(assert(out.isolate), ",") == "file,proc")
  assert(table.concat(Sandbox.loopback(out), ",") == "127.0.0.1,127.0.0.2")
end

local function test_merge_answers_every_field_even_for_nothing()
  local out = PolicyMerge.merged()
  assert(#Sandbox.profiles(out) == 0 and assert(out.setup).tmp == false)
  assert(#assert(out.grants) == 0 and #assert(out.isolate) == 0 and #Sandbox.calls(out) == 0 and #Sandbox.connects(out) == 0)
  assert(#Sandbox.loopback(out) == 0 and #Sandbox.env(out) == 0 and next(assert(assert(out.setup).set_env)) == nil)
  assert(next(assert(assert(out.setup).set_env_digests)) == nil and assert(out.limits).open_files == nil)
  assert(assert(PolicyMerge.merged({}, { setup = { tmp = false } }).setup).tmp == false and assert(PolicyMerge.merged({ setup = { tmp = false } }, { setup = { tmp = true } }).setup).tmp) -- checked: or_mix
end

local function test_merge_agrees_on_one_limit_and_refuses_two()
  local out = PolicyMerge.merged({ limits = { open_files = 8, cpu_seconds = 3 } },
    { limits = { open_files = 8, file_bytes = 100, processes = 2 } })
  assert(assert(out.limits).open_files == 8 and assert(out.limits).cpu_seconds == 3)
  assert(assert(out.limits).file_bytes == 100 and assert(out.limits).processes == 2)
  for _, field in ipairs({ "open_files", "file_bytes", "cpu_seconds", "processes" }) do
    local a: Sandbox.Limits = {}
    local b: Sandbox.Limits = {}
    if field == "open_files" then a.open_files, b.open_files = 1, 2 end
    if field == "file_bytes" then a.file_bytes, b.file_bytes = 1, 2 end
    if field == "cpu_seconds" then a.cpu_seconds, b.cpu_seconds = 1, 2 end
    if field == "processes" then a.processes, b.processes = 1, 2 end
    local none, why = Sandbox.union({ limits = a }, { limits = b })
    assert(none == nil and tostring(why):find("limits." .. field, 1, true) ~= nil, why)
  end
end

local function test_merge_takes_one_user_and_group_and_refuses_two()
  local out = PolicyMerge.merged({ setup = { user = 1000 } }, {})
  assert(assert(out.setup).user == 1000 and assert(out.setup).group == nil, "a group left out is the start's to choose")
  out = PolicyMerge.merged({ setup = { user = 1000 } }, { setup = { user = 1000, group = 100 } })
  assert(assert(out.setup).user == 1000 and assert(out.setup).group == 100)
  assert(assert(PolicyMerge.merged().setup).user == nil and assert(PolicyMerge.merged().setup).group == nil)
  local none, why = Sandbox.union({ setup = { user = 1 } }, { setup = { user = 2 } })
  assert(none == nil and tostring(why):find("$.setup.user: given two values", 1, true) ~= nil, why)
  none, why = Sandbox.union({ setup = { user = 1, group = 1 } }, { setup = { user = 1, group = 2 } })
  assert(none == nil and tostring(why):find("$.setup.group: given two values", 1, true) ~= nil, why)
end

local function test_merge_refuses_root_and_a_group_without_a_user()
  local roots: {Sandbox.Policy} = { { setup = { user = 0 } }, { setup = { user = 4294967295 } }, { setup = { user = 1, group = 0 } } }
  for _, policy in ipairs(roots) do
    local none, why = Sandbox.union(policy)
    assert(none == nil and tostring(why):find("never root", 1, true) ~= nil, why)
  end
  local overflows: {Sandbox.Policy} = { { setup = { user = 65534 } }, { setup = { user = 1, group = 65535 } } }
  for _, policy in ipairs(overflows) do
    local none, why = Sandbox.union(policy)
    assert(none == nil and tostring(why):find("overflow id", 1, true) ~= nil, why)
  end
  local none, why = Sandbox.union({ setup = { group = 5 } })
  assert(none == nil and tostring(why):find("$.setup.group", 1, true) ~= nil and tostring(why):find("with a user", 1, true) ~= nil, why)
end

local function test_in_pool_is_whether_an_id_is_a_pool_user_s()
  local host = "0 0 4294967295\n"
  assert(Sandbox.in_pool(host, host, 4294963198) and Sandbox.in_pool(host, host, 4294967293))
  assert(not Sandbox.in_pool(host, host, 4294963197) and not Sandbox.in_pool(host, host, 1000))
  -- A namespace that maps no pool has none to collide with.
  assert(not Sandbox.in_pool("0 100000 10\n", "0 100000 10\n", 5))
end

local function test_maps_id_is_whether_a_map_holds_the_id()
  assert(Sandbox.maps_id("0 0 4294967295\n", 1000))
  assert(Sandbox.maps_id("0 100000 1\n1000 1000 1\n", 1000))
  assert(not Sandbox.maps_id("0 100000 65536\n", 70000))
  assert(not Sandbox.maps_id("", 1))
end

local function test_merge_refuses_two_values_for_one_variable_without_saying_them()
  local out = PolicyMerge.merged({ setup = { set_env = { A = "1", B = "2" } } }, { setup = { set_env = { A = "1", C = "3" } } })
  assert(assert(assert(out.setup).set_env).A == "1" and assert(assert(out.setup).set_env).B == "2" and assert(assert(out.setup).set_env).C == "3") -- checked: map_field*3
  local none, why = Sandbox.union({ setup = { set_env = { TOKEN = "hunter2" } } }, { setup = { set_env = { TOKEN = "hunter3" } } })
  assert(none == nil and tostring(why):find("$.setup.set_env.TOKEN: given two values", 1, true) ~= nil, why)
  assert(not tostring(why):find("hunter", 1, true), why)
end

local function test_merge_refuses_values_a_type_does_not_stop()
  local record Refused
    policy: Sandbox.Policy
    at: string
  end
  local cases: {Refused} = {
    { policy = { grants = { { profile = "bogus" } } }, at = "$.grants[0].profile" },
    { policy = { grants = { { path = "a", letters = "z" } } }, at = "$.grants[0].letters" },
    { policy = { grants = { { path = "a", letters = "" } } }, at = "$.grants[0].letters" },
    { policy = { grants = { { path = "", letters = "r" } } }, at = "$.grants[0].path" },
    { policy = { grants = { { connect = "nope" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "::1:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "2001:db8::1:443" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "[1.2.3.4]:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "[::1:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "[::g]:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "[:]:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "[1:2]:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "[1:2:3:4:5:6:7:8:9]:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "[1::2::3]:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "[:1:2:3:4:5:6:7]:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "[1:2:3:4:5:6:7:]:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "[::1.2.3]:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "[]:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "[::1.2.3.04]:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { connect = "[::1.2.3.256]:80" } } }, at = "$.grants[0].connect" },
    { policy = { grants = { { loopback = "8.8.8.8" } } }, at = "$.grants[0].loopback" },
    { policy = { grants = { { connect = "127.0.0.1:80" }, { loopback = "127.0.0.2" }, { loopback = "127.0.0.1" } } }, at = "$.grants[2].loopback" },
    { policy = { grants = { { connect = "[::ffff:127.0.0.1]:*" }, { loopback = "127.0.0.1" } } }, at = "$.grants[1].loopback" },
    { policy = { grants = { { env = "A=1" } } }, at = "$.grants[0].env" },
    { policy = { limits = { open_files = 0 } }, at = "$.limits.open_files" },
  }
  for _, case in ipairs(cases) do
    local none, why = Sandbox.union(case.policy)
    assert(none == nil and tostring(why):find(case.at, 1, true) ~= nil, why)
  end
end

--- A loopback address and a connect target of the same address, in one
--- policy or in two, are refused at the loopback entry, saying what to do.
local function test_a_loopback_address_a_connect_target_names_is_refused()
  local none, why = Sandbox.union({ grants = { { loopback = "127.0.0.1" } } }, { grants = { { connect = "127.0.0.1:8080" } } })
  assert(none == nil and tostring(why):find("$.grants: in the merged policy", 1, true) ~= nil and tostring(why):find("127.0.0.2", 1, true) ~= nil,
    tostring(why))
  local verdict = Sandbox.check({ grants = { { connect = "127.0.0.1:80" }, { loopback = "127.0.0.2" } } })
  local ok, checked = verdict.ok, verdict.why
  assert(ok, checked)
  assert(PolicyMerge.merged({ grants = { { connect = "127.0.0.3:80" }, { connect = "[::1]:80" }, { connect = "example.com:80" }, { loopback = "127.0.0.2" } } }))
end

local function test_merge_takes_letters_in_any_order_where_decode_does_not()
  assert(Array.at(Sandbox.paths(PolicyMerge.merged({ grants = { { path = "a", letters = "xr" } } })), 1).letters == "rx")
  assert(Array.at(Sandbox.paths(PolicyMerge.merged({ grants = { { path = "a", letters = "rrw" } } })), 1).letters == "rw")
end

local function test_merge_resolves_profiles_away()
  local system = assert(Sandbox.profile("system"))
  local first = Array.at(Sandbox.paths(system), 1)
  local out = PolicyMerge.merged({ grants = { { profile = "system" }, { path = "/data", letters = "r" } } })
  assert(#Sandbox.profiles(out) == 0)
  local found, data = false, false
  for _, grant in ipairs(Sandbox.paths(out)) do
    if grant.path == first.path then found = true end
    if grant.path == "/data" then data = true end
  end
  assert(found and data)
  local none, why = Sandbox.union({ grants = { { profile = "nope" } } })
  assert(none == nil and tostring(why):find("$.grants[0].profile", 1, true) ~= nil and tostring(why):find("known", 1, true) ~= nil, why)
end

--- "cosmic" is a profile no more: a start of this program needs no grant of it, and the refusal says so.
local function test_the_cosmic_profile_is_refused_saying_what_to_write()
  local none, why = Sandbox.union({ grants = { { profile = "cosmic" } } })
  assert(none == nil and tostring(why):find("$.grants[0].profile", 1, true) ~= nil and tostring(why):find("grants its file by name", 1, true) ~= nil,
    why)
  local profile, profile_why = Sandbox.profile("cosmic")
  assert(profile == nil and tostring(profile_why):find("no grant", 1, true) ~= nil, profile_why)
end

local function test_a_profile_joins_with_the_policys_own_grant_of_the_same_path()
  local system = assert(Sandbox.profile("system"))
  local first = Array.at(Sandbox.paths(system), 1)
  local out = PolicyMerge.merged({ grants = { { profile = "system" }, { path = first.path, letters = "w" } } })
  local count = 0
  for _, grant in ipairs(Sandbox.paths(out)) do
    if grant.path == first.path then
      count = count + 1
      assert(grant.letters == "rw", grant.letters)
    end
  end
  assert(count == 1)
end

local function test_profile_names_what_it_holds_and_refuses_what_it_has_not()
  -- The "system" profile's paths are the host's, and are checked on a
  -- host that has them (cosmic/child_policy_system_test.tl).
  local system = assert(Sandbox.profile("system"))
  assert(#Sandbox.profiles(system) == 0 and system.grants ~= nil)
  local none, why = Sandbox.profile("bogus")
  assert(none == nil and tostring(why):find("unknown profile \"bogus\"", 1, true) ~= nil, why)
end

local function test_proc_profile_is_proc_on_linux_and_nothing_on_macos()
  local proc = assert(Sandbox.profile("proc"))
  local names = assert(sys.uname())
  if names.sysname == "Darwin" then
    local proc_grants = proc.grants
    assert(proc_grants == nil or #assert(proc_grants) == 0)
  else
    assert(#assert(proc.grants) == 1 and Array.at(Sandbox.paths(proc), 1).path == "/proc" and Array.at(Sandbox.paths(proc), 1).letters == "r")
  end
  local both = assert(Sandbox.union({ grants = { { profile = "proc" } } }, { grants = { { path = "/proc", letters = "r" } } }))
  assert(#Sandbox.profiles(both) == 0 and #assert(both.grants) == 1 and Array.at(Sandbox.paths(both), 1).path == "/proc")
end

--- On macOS /bin/sh is a stub that runs the shell /private/var/select/sh
--- names, so that shell is a file its start needs too.
local function test_loaders_follows_macos_sh_to_the_shell_it_runs()
  if not Sandbox.on_macos() then Test.skip("/bin/sh runs another shell on macOS alone") end
  local files = assert(Sandbox.loaders("/bin/sh"))
  local variant = assert(sys.realpath("/private/var/select/sh"))
  assert(files[1] == "/bin/sh" and files[2] == variant, table.concat(files, " "))
end

--- An xcrun shim of macOS's /usr/bin (git here) cannot run on the files a
--- start grants: loaders fails, naming the tool it runs in the developer
--- directory, DEVELOPER_DIR's where the environment gives one. A program
--- of /usr/bin that is no shim is its own start.
local function test_loaders_refuses_an_xcrun_shim_naming_its_tool(tmp: string)
  if not Sandbox.on_macos() then Test.skip("xcrun shims are macOS's alone") end
  if sys.stat("/usr/bin/git") == nil then Test.skip("this host has no /usr/bin/git") end
  local none, why = Sandbox.loaders("/usr/bin/git")
  assert(none == nil and tostring(why):find("/usr/bin/git is an xcrun shim", 1, true) ~= nil, tostring(why))
  assert(Fs.mkdirs(tmp .. "/dev/usr/bin"))
  assert(Fs.write(tmp .. "/dev/usr/bin/git", "", 493))
  local tool = assert(sys.realpath(tmp .. "/dev/usr/bin/git"))
  local _, given = Sandbox.loaders("/usr/bin/git", nil, { DEVELOPER_DIR = tmp .. "/dev", PATH = "/usr/bin:/bin" })
  assert(tostring(given):find("start the tool it runs, " .. tool .. ", instead", 1, true), tostring(given))
  local _, missing = Sandbox.loaders("/usr/bin/git", nil, { DEVELOPER_DIR = tmp .. "/nowhere", PATH = "/usr/bin:/bin" })
  assert(tostring(missing):find("no tool named git was found", 1, true), tostring(missing))
  local files = assert(Sandbox.loaders("/usr/bin/true"))
  assert(#files == 1 and files[1] == "/usr/bin/true", table.concat(files, " "))
end

--- A program that names the shims' library is none of them outside
--- /usr/bin. Only macOS has shims, so only there can this fail.
local function test_loaders_takes_no_program_outside_usr_bin_for_an_xcrun_shim(tmp: string)
  local program = tmp .. "/program"
  local head = assert(Fs.read(assert(Fake.build(tmp .. "/fake", Fake.REPLY)))):sub(1, 4096)
  assert(Fs.write(program, head .. "/usr/lib/libxcselect.dylib", 493))
  local files, why = Sandbox.loaders(program)
  assert(files ~= nil, tostring(why))
  assert(#files == 1 and files[1] == assert(sys.realpath(program)), table.concat(files, " "))
end

--- xcrun and xcode-select link the shims' library and run no tool by it, so
--- each is its own start.
local function test_loaders_takes_xcrun_and_xcode_select_for_no_shim()
  if not Sandbox.on_macos() then Test.skip("xcrun is macOS's alone") end
  for _, path in ipairs({ "/usr/bin/xcrun", "/usr/bin/xcode-select" }) do
    assert(assert(Fs.read(path)):find("/usr/lib/libxcselect.dylib", 1, true), path .. " does not link the shims' library")
    local files, why = Sandbox.loaders(path)
    assert(files ~= nil, tostring(why))
    assert(#files == 1 and files[1] == path, table.concat(files, " "))
  end
end

--- xcrun_start names, for an xcrun shim, the developer directory's tool
--- and its macOS SDK by real path, the SDK nil where the environment names
--- SDKROOT; a path is relative to the cwd given. A DEVELOPER_DIR whose
--- tool is not root's, in directories only root writes (one of the
--- caller's own), or a relative DEVELOPER_DIR, gives nothing; so does any
--- program that is no shim, and any host but macOS.
local function test_xcrun_start_names_the_tool_and_its_sdk(tmp: string)
  assert(Sandbox.xcrun_start("/bin/sh") == nil)
  if not Sandbox.on_macos() then
    assert(Sandbox.xcrun_start("/usr/bin/git", nil, { DEVELOPER_DIR = tmp }) == nil)
    return
  end
  if sys.stat("/usr/bin/git") == nil then Test.skip("this host has no /usr/bin/git") end
  assert(Fs.mkdirs(tmp .. "/dev/usr/bin"))
  assert(Fs.mkdirs(tmp .. "/dev/SDKs/MacOSX.sdk"))
  assert(Fs.write(tmp .. "/dev/usr/bin/git", "#!/bin/sh\n", 493))
  assert(Sandbox.xcrun_start("/usr/bin/git", nil, { DEVELOPER_DIR = tmp .. "/dev" }) == nil)
  assert(Sandbox.xcrun_start("/usr/bin/git", nil, { DEVELOPER_DIR = "dev" }) == nil)
  assert(Sandbox.xcrun_start("/usr/bin/true") == nil)
  local host = Sandbox.xcrun_start("/usr/bin/git")
  if host == nil then
    Test.skip("this host's developer directory holds no git")
    return
  end
  local relative = assert(Sandbox.xcrun_start("git", "/usr/bin"))
  assert(relative.tool == host.tool, relative.tool)
  assert(host.tool:match("/git$") ~= nil and host.tool:sub(1, 9) ~= "/usr/bin/", host.tool)
  local sdk = host.sdkroot
  if sdk ~= nil then
    assert(sdk:match("%.sdk$") ~= nil and assert(sys.realpath(sdk)) == sdk, sdk)
  end
  local given = assert(Sandbox.xcrun_start("/usr/bin/git", nil, { SDKROOT = "/x" }))
  assert(given.tool == host.tool and given.sdkroot == nil, tostring(given.sdkroot))
end

local function test_loaders_names_a_static_program_alone(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", Fake.REPLY))
  local files = assert(Sandbox.loaders(probe))
  assert(#files == 1 and files[1] == assert(sys.realpath(probe)), table.concat(files, " "))
end

local function test_loaders_follows_links_and_a_shebang_chain(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", Fake.REPLY))
  assert(Fs.mkdirs(tmp .. "/bin"))
  assert(Fs.symlink(probe, tmp .. "/bin/link"))
  assert(Fs.write(tmp .. "/inner", "#!" .. tmp .. "/bin/link\nnever run\n", 493))
  assert(Fs.write(tmp .. "/outer", "#! " .. tmp .. "/inner -x\n", 493))
  local files = assert(Sandbox.loaders(tmp .. "/outer"))
  local real = assert(sys.realpath(probe))
  assert(#files == 3, table.concat(files, " "))
  assert(files[1] == assert(sys.realpath(tmp .. "/outer")) and files[2] == assert(sys.realpath(tmp .. "/inner")))
  assert(files[3] == real, files[3])
  -- A relative program is read from the directory given.
  local relative = assert(Sandbox.loaders("outer", tmp))
  assert(#relative == 3 and relative[1] == files[1])
end

local function test_loaders_stops_at_a_cycle_and_refuses_what_is_missing(tmp: string)
  assert(Fs.write(tmp .. "/a", "#!" .. tmp .. "/b\n", 493))
  assert(Fs.write(tmp .. "/b", "#!" .. tmp .. "/a\n", 493))
  local cycle = assert(Sandbox.loaders(tmp .. "/a"))
  assert(#cycle == 2)
  local none, why = Sandbox.loaders(tmp .. "/absent")
  assert(none == nil and tostring(why):find("^sandbox: ") ~= nil and tostring(why):find("absent", 1, true) ~= nil, why)
  assert(Fs.write(tmp .. "/dangling", "#!" .. tmp .. "/nowhere\n", 493))
  local dangling, trouble = Sandbox.loaders(tmp .. "/dangling")
  assert(dangling == nil and tostring(trouble):find("nowhere", 1, true) ~= nil, trouble)
end

--- A `#!` line's interpreter is named with the rest of its line, and an
--- ELF's PT_INTERP alone; a file with neither names none.
local function test_interpreter_names_a_shebang_and_the_rest_of_its_line(tmp: string)
  assert(Fs.write(tmp .. "/script", "#!  /x/env  python3 -u \nbody\n", 493))
  local named = assert(Sandbox.interpreter(tmp .. "/script"))
  assert(named.path == "/x/env" and named.rest == "python3 -u", named.path .. "|" .. named.rest .. "|")
  assert(Fs.write(tmp .. "/plain", "plain text\n"))
  assert(Sandbox.interpreter(tmp .. "/plain") == nil)
  assert(Sandbox.interpreter(tmp .. "/absent") == nil)
end

--- Given the environment a program will run in, a `#!` line that runs a
--- name through env names the program env finds on its PATH, after env's
--- own chain, and a PATH that holds none fails the start; without the
--- environment, or for a line env reads as more than a name, the files
--- stop at env's.
local function test_loaders_follow_env_to_the_program_it_finds(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", Fake.REPLY))
  assert(Fs.mkdirs(tmp .. "/bin"))
  assert(Fs.mkdirs(tmp .. "/sbin"))
  assert(Fs.write(tmp .. "/bin/env", assert(Fs.read(probe)), 493))
  assert(Fs.write(tmp .. "/sbin/tool", assert(Fs.read(probe)), 493))
  assert(Fs.write(tmp .. "/script", "#!" .. tmp .. "/bin/env tool\nbody\n", 493))
  local script = assert(sys.realpath(tmp .. "/script"))
  local env_file = assert(sys.realpath(tmp .. "/bin/env"))
  local tool = assert(sys.realpath(tmp .. "/sbin/tool"))
  local files = assert(Sandbox.loaders(tmp .. "/script", nil, { PATH = tmp .. "/nowhere:" .. tmp .. "/sbin" }))
  assert(#files == 3 and files[1] == script and files[2] == env_file and files[3] == tool,
    table.concat(files, " "))
  local bare = assert(Sandbox.loaders(tmp .. "/script"))
  assert(#bare == 2 and bare[2] == env_file, table.concat(bare, " "))
  local none, why = Sandbox.loaders(tmp .. "/script", nil, { PATH = tmp .. "/nowhere" })
  assert(none == nil and tostring(why):find("^sandbox: ") ~= nil and
      tostring(why):find("no directory of the PATH it will run with (" .. tmp .. "/nowhere) holds tool as", 1,
        true) ~= nil, why)
  -- With no PATH, env searches its own path, which holds no such tool.
  local unset, default_why = Sandbox.loaders(tmp .. "/script", nil, {})
  assert(unset == nil and tostring(default_why):find("env's own search path", 1, true) ~= nil, default_why)
  -- A PATH with a relative entry is searched where env runs, which a
  -- start cannot know: it does not refuse there.
  local relative = assert(Sandbox.loaders(tmp .. "/script", nil, { PATH = "bin:" .. tmp .. "/nowhere" }))
  assert(#relative == 2, table.concat(relative, " "))
  for _, line in ipairs({ "-S tool -x", "VAR=1 tool", "tool -x", "./tool" }) do
    assert(Fs.write(tmp .. "/script", "#!" .. tmp .. "/bin/env " .. line .. "\n", 493))
    local stops = assert(Sandbox.loaders(tmp .. "/script", nil, { PATH = tmp .. "/nowhere" }))
    assert(#stops == 2, line .. ": " .. table.concat(stops, " "))
  end
end

--- An ELF header of `class` (1 or 2) and `data` (1 little, 2 big endian)
--- whose one program header is a PT_INTERP naming `interpreter`, or a
--- PT_LOAD where it is nil. `claimed` is the program header size the
--- header states, the entry's own size when nil.
local function elf(class: integer, data: integer, interpreter: string?, claimed?: integer): string
  local e = if data == 1 then "<" else ">" end
  local wide = class == 2
  local header_size = if wide then 64 else 52 end
  local entry_size = if wide then 56 else 32 end
  local name = if interpreter ~= nil then (interpreter .. "\0") else "" end
  local ident = "\127ELF" .. string.char(class, data, 1, 0) .. string.rep("\0", 8)
  local kind = if interpreter ~= nil then 3 else 1 end
  local at = header_size + entry_size
  local header: string
  local entry: string
  if wide then
    header = ident .. string.pack(e .. "I2I2I4I8I8I8I4I2I2I2I2I2I2", 2, 62, 1, 0, header_size, 0, 0,
      header_size, claimed or entry_size, 1, 0, 0, 0)
    entry = string.pack(e .. "I4I4I8I8I8I8I8I8", kind, 4, at, 0, 0, #name, #name, 1)
  else
    header = ident .. string.pack(e .. "I2I2I4I4I4I4I4I2I2I2I2I2I2", 2, 3, 1, 0, header_size, 0, 0,
      header_size, claimed or entry_size, 1, 0, 0, 0)
    entry = string.pack(e .. "I4I4I4I4I4I4I4I4", kind, at, 0, 0, #name, #name, 4, 1)
  end
  return header .. entry .. name
end

local function test_loaders_reads_an_elf_interpreter_of_every_layout(tmp: string)
  local probe = assert(Fake.build(tmp .. "/ld", Fake.REPLY))
  local real = assert(sys.realpath(probe))
  local n = 0
  for _, class in ipairs({ 1, 2 }) do
    for _, data in ipairs({ 1, 2 }) do
      n = n + 1
      local path = tmp .. "/prog" .. tostring(n)
      assert(Fs.write(path, elf(class, data, probe), 493))
      local files = assert(Sandbox.loaders(path))
      assert(#files == 2 and files[2] == real, "class " .. tostring(class) .. " data " .. tostring(data) .. ": " ..
          table.concat(files, " "))
    end
  end
  -- An ELF with no PT_INTERP, as a static one, and one cut short, stand alone.
  assert(Fs.write(tmp .. "/static", elf(2, 1, nil), 493))
  assert(#assert(Sandbox.loaders(tmp .. "/static")) == 1)
  assert(Fs.write(tmp .. "/short", elf(2, 1, probe):sub(1, 70), 493))
  assert(#assert(Sandbox.loaders(tmp .. "/short")) == 1)
  -- One whose interpreter is not there is a program that cannot start.
  assert(Fs.write(tmp .. "/lost", elf(2, 1, tmp .. "/no-loader"), 493))
  local none, why = Sandbox.loaders(tmp .. "/lost")
  assert(none == nil and tostring(why):find("no-loader", 1, true) ~= nil, why)
end

--- A header whose stated program header size is too small for its class
--- (a 64-bit entry holds its filesz at byte 33, a 32-bit one at 17) is not
--- read past the entry: the file stands alone, as any unreadable ELF does.
local function test_loaders_refuses_an_elf_whose_program_header_size_is_too_small_for_its_class(tmp: string)
  local probe = assert(Fake.build(tmp .. "/ld", Fake.REPLY))
  local record Small
    class: integer
    claimed: integer
  end
  local cases: {Small} = {
    { class = 2, claimed = 32 }, { class = 2, claimed = 55 }, { class = 1, claimed = 31 },
    { class = 1, claimed = 16 }, { class = 2, claimed = 0 },
  }
  local n = 0
  for _, case in ipairs(cases) do
    for _, data in ipairs({ 1, 2 }) do
      n = n + 1
      local path = tmp .. "/small" .. tostring(n)
      assert(Fs.write(path, elf(case.class, data, probe, case.claimed), 493))
      assert(#assert(Sandbox.loaders(path)) == 1, path)
    end
  end
  -- The sizes at the bound read: 56 and 32.
  assert(Fs.write(tmp .. "/exact", elf(2, 1, probe, 56), 493))
  assert(#assert(Sandbox.loaders(tmp .. "/exact")) == 2)
end

--- A PT_INTERP whose name is cut off by the end of the file raises nothing.
local function test_loaders_does_not_raise_on_an_interpreter_name_cut_short(tmp: string)
  local whole = elf(2, 1, tmp .. "/some-loader")
  assert(Fs.write(tmp .. "/cut", whole:sub(1, #whole - 6), 493))
  -- Raising would fail the test; the result is a refusal or a list.
  local _, _ = Sandbox.loaders(tmp .. "/cut")
  assert(Fs.write(tmp .. "/gone", whole:sub(1, 64 + 56), 493))
  local files = assert(Sandbox.loaders(tmp .. "/gone"))
  assert(#files == 1)
end

local function test_merge_writes_a_path_once_and_joins_its_spellings()
  local out = PolicyMerge.merged({ grants = {
    { path = "/a//b/./", letters = "r" }, { path = "/a/b", letters = "x" },
    { path = "rel/./x/", letters = "r" }, { path = "./", letters = "w" }, { path = "/", letters = "x" },
    { path = "//", letters = "r" },
  } })
  local seen: mut {string:string} = {}
  for _, grant in ipairs(Sandbox.paths(out)) do
    seen[grant.path] = grant.letters
  end
  assert(seen["/a/b"] == "rx" and seen["rel/x"] == "r" and seen["."] == "w", "paths")
  assert(seen["/"] == "rx" and #assert(out.grants) == 4)
end

--- Each spelling is written once, the ones already clean as they are.
local function test_merge_cleans_each_spelling_of_a_path()
  for given, want in pairs({ ["a"] = "a", ["a/b"] = "a/b", ["/a"] = "/a", ["/"] = "/", ["."] = ".", ["./"] = ".",
      ["a/."] = "a", ["./a"] = "a", ["a/./b"] = "a/b", ["a/"] = "a", ["a//b"] = "a/b", ["/a/."] = "/a", ["//a"] = "/a",
      ["/."] = "/", ["//"] = "/", ["/./a"] = "/a", ["a/b/."] = "a/b", [".a"] = ".a", ["a."] = "a.", ["a/.b"] = "a/.b", ["/a/b./"] = "/a/b." }) do
    local paths = Sandbox.paths(PolicyMerge.merged({ grants = { { path = given, letters = "r" } } }))
    assert(Array.at(paths, 1).path == want, given .. " is written " .. Array.at(paths, 1).path .. ", not " .. want)
  end
end

local function test_a_dot_dot_in_a_grant_path_is_refused_naming_the_field()
  for _, path in ipairs({ "..", "/a/../b", "a/b/..", "../x", "/data/x/link/.." }) do
    local verdict = Sandbox.check({ grants = { { path = path, letters = "r" } } })
    local ok, why = verdict.ok, verdict.why
    assert(not ok and why:find("$.grants[0].path", 1, true) ~= nil and why:find('".." is not allowed', 1, true) ~= nil, why)
    local none, trouble = Sandbox.union({ grants = { { path = "ok", letters = "r" }, { path = path, letters = "r" } } })
    assert(none == nil and tostring(trouble):find("$.grants[1].path", 1, true) ~= nil and tostring(trouble):find("..", 1, true) ~= nil, trouble)
  end
  -- A name that only contains dots is a name.
  assert(Array.at(Sandbox.paths(PolicyMerge.merged({ grants = { { path = "/a/..b/c..", letters = "r" } } })), 1).path == "/a/..b/c..")
end

local FULL <const> = "         0          0 4294967295\n"

local function test_user_id_takes_a_pool_from_the_top_of_what_a_namespace_maps()
  -- A host maps every id: the pool is the 4096 below the topmost two.
  local first = assert(Sandbox.user_id(FULL, FULL, 0))
  assert(first == 4294967293 - 4095, first)
  assert(assert(Sandbox.user_id(FULL, FULL, 4095)) == 4294967293)
  -- A namespace of 65536 ids keeps clear of nobody and the overflow id.
  local small = "         0     100000      65536\n"
  assert(assert(Sandbox.user_id(small, small, 4095)) == 65533)
  assert(assert(Sandbox.user_id(small, small, 0)) == 65533 - 4095)
  -- No id is root, whatever the serial.
  for _, serial in ipairs({ 0, 1, 4095, 4096, 123456789, 2481 * 4000000 + 7 }) do
    local id = assert(Sandbox.user_id(FULL, FULL, serial))
    assert(id >= first and id <= 4294967293, id)
  end
end

local function test_user_id_differs_for_serials_a_pool_apart_less_than_its_size()
  local seen: mut {integer:boolean} = {}
  for serial = 100, 100 + 4095 do
    local id = assert(Sandbox.user_id(FULL, FULL, serial))
    assert(seen[id] ~= true, "serial " .. tostring(serial) .. " repeats " .. tostring(id))
    seen[id] = true
  end
  assert(assert(Sandbox.user_id(FULL, FULL, 5)) == assert(Sandbox.user_id(FULL, FULL, 5 + 4096)))
end

local function test_user_id_fails_where_the_namespace_maps_no_such_run()
  local few = "         0          0       1000\n"
  local none, why = Sandbox.user_id(few, few, 0)
  assert(none == nil and tostring(why):find("^sandbox: ") ~= nil and tostring(why):find("never runs as root", 1, true) ~= nil, why)
  -- A gap in one of the maps, or an empty one.
  local gap = "0 0 1000\n4294965000 4294965000 2294\n"
  local unmapped, _ = Sandbox.user_id(gap, gap, 0)
  assert(unmapped == nil)
  local missing, trouble = Sandbox.user_id("", FULL, 0)
  assert(missing == nil and tostring(trouble):find("maps no user or no group", 1, true) ~= nil, trouble)
  -- Both maps must hold the run: one that stops short of it does not.
  local short, _ = Sandbox.user_id(FULL, "0 0 1000\n", 0)
  assert(short == nil)
end

local function test_counts_per_namespace_is_linux_5_17_on()
  for _, release in ipairs({ "5.17.0", "5.17", "5.19.2-generic", "6.0", "6.18.44-fc-v64", "7.1.0", "10.0.0" }) do
    assert(Sandbox.counts_per_namespace(release), release)
  end
  for _, release in ipairs({ "5.16.20", "5.15.0-91-generic", "5.4.0", "4.19.0", "3.10.0-1160", "", "linux", "x.y" }) do
    assert(not Sandbox.counts_per_namespace(release), release)
  end
end

local function test_on_macos_is_whether_the_kernel_is_darwin()
  local names = assert(sys.uname())
  assert(Sandbox.on_macos() == (names.sysname == "Darwin"), names.sysname)
end

--- A Stat with the mode and kind a reach is judged on, and its owner and
--- group, 0 unless given.
local function described(mode: integer, kind: string, uid?: integer, gid?: integer): sys.Stat
  return { mode = mode, kind = kind as sys.Kind, uid = uid or 0, gid = gid or 0 } as sys.Stat -- checked: cast_refused*2
end

--- The integer a string of octal digits spells.
local function octal(digits: string): integer
  local value = 0
  for at = 1, #digits do
    local digit = String.byte_at(digits, at) - 48
    assert(digit >= 0 and digit <= 7, "an octal mode is written in digits 0 to 7")
    value = value * 8 + digit
  end
  return value
end

local function test_reach_says_who_gives_a_user_that_owns_nothing_its_rights()
  -- Everyone: 0644 and 0755 files and directories.
  assert(Sandbox.reach("r", described(octal("100644"), "file")).by == "other")
  assert(Sandbox.reach("rx", described(octal("100755"), "file")).by == "other")
  assert(Sandbox.reach("r", described(octal("40755"), "dir")).by == "other")
  -- A directory is read and entered, written and entered.
  assert(Sandbox.reach("r", described(octal("40744"), "dir")).by == "owner")
  assert(Sandbox.reach("rwc", described(octal("40755"), "dir")).by == "owner")
  assert(Sandbox.reach("rwc", described(octal("40757"), "dir")).by == "other")
  assert(Sandbox.reach("w", described(octal("100646"), "file")).by == "other")
  -- A socket is connected to by writing.
  assert(Sandbox.reach("u", described(octal("140666"), "socket")).by == "other")
  assert(Sandbox.reach("u", described(octal("140755"), "socket")).by == "owner")
  -- Only the owner's bits: what an idmapped mount gives.
  assert(Sandbox.reach("rw", described(octal("100600"), "file")).by == "owner")
  assert(Sandbox.reach("x", described(octal("100700"), "file")).by == "owner")
end

local function test_reach_of_a_named_user_reads_its_own_class_alone()
  local mine = octal("40700")
  -- Its own directory, 0700: the owner's bits are its own.
  assert(Sandbox.reach("rwc", described(mine, "dir", 1000, 1000), 1000, 1000).by == "user")
  -- Another user's, 0700, in no group of its: only an idmapped mount gives it.
  assert(Sandbox.reach("r", described(mine, "dir", 2000, 2000), 1000, 1000).by == "owner")
  -- Its group's, 0750: the group's bits.
  assert(Sandbox.reach("r", described(octal("40750"), "dir", 2000, 1000), 1000, 1000).by == "user")
  -- Its own file, 0077: open to everyone but its owner, which the kernel
  -- holds to the owner's bits.
  local own = Sandbox.reach("r", described(octal("100077"), "file", 1000, 1000), 1000, 1000)
  assert(own.by == "" and own.lacks:find("its owner, user 1000,", 1, true) ~= nil, own.lacks)
  -- Its group's file, 0604: the group's bits, not everyone's.
  local grouped = Sandbox.reach("r", described(octal("100604"), "file", 2000, 1000), 1000, 1000)
  assert(grouped.by == "owner", grouped.by)
  -- No match: as for a user that owns nothing.
  assert(Sandbox.reach("r", described(octal("100644"), "file", 2000, 2000), 1000, 1000).by == "other")
end

local function test_reach_names_what_even_the_owner_lacks()
  local result = Sandbox.reach("rw", described(octal("100400"), "file"))
  assert(result.by == "" and result.lacks:find("0400", 1, true) ~= nil and result.lacks:find("write", 1, true) ~= nil, result.lacks)
  assert(not result.lacks:find("read", 1, true), result.lacks)
  local both = Sandbox.reach("rx", described(octal("100200"), "file"))
  assert(both.by == "" and both.lacks:find("execute and read", 1, true) ~= nil, both.lacks)
end

--- A file to name as a database, which the check reads only for being a
--- regular file.
local function database_file(tmp: string, name?: string): string
  local path = tmp .. "/" .. (name or "program.db")
  assert(Fs.write(path, "not read here"))
  return path
end

local function test_check_refuses_a_database_that_is_not_a_file_by_its_absolute_path(tmp: string)
  local path = database_file(tmp)
  assert(Sandbox.check({ setup = { database = { path = path } } }).ok)
  local verdict = Sandbox.check({ setup = { database = { path = "program.db" } } })
  local ok, why = verdict.ok, verdict.why
  assert(not ok and why:find("$.setup.database", 1, true) ~= nil and why:find("relative", 1, true) ~= nil, why)
  verdict = Sandbox.check({ setup = { database = { path = tmp .. "/absent.db" } } })
  ok, why = verdict.ok, verdict.why
  assert(not ok and why:find("$.setup.database", 1, true) ~= nil and why:find("absent.db", 1, true) ~= nil, why)
  verdict = Sandbox.check({ setup = { database = { path = tmp .. "/../" .. assert(tmp:match("[^/]+$")) .. "/program.db" } } })
  ok, why = verdict.ok, verdict.why
  assert(not ok and why:find("\"..\"", 1, true) ~= nil, why)
  verdict = Sandbox.check({ setup = { database = { path = tmp } } })
  ok, why = verdict.ok, verdict.why
  assert(not ok and why:find("not a regular file", 1, true) ~= nil, why)
  verdict = Sandbox.check({ setup = { database = { path = "" } } })
  ok, why = verdict.ok, verdict.why
  assert(not ok and why:find("$.setup.database", 1, true) ~= nil, why)
end

local function test_merge_carries_a_database_and_refuses_two(tmp: string)
  local path = database_file(tmp)
  local other = database_file(tmp, "other.db")
  assert(assert(assert(PolicyMerge.merged({ setup = { database = { path = path } } }).setup).database).path == path)
  assert(assert(assert(PolicyMerge.merged({ setup = { database = { path = path } } }, { setup = { database = { path = tmp .. "//./program.db" } } }, {}).setup).database).path == path)
  local none, why = Sandbox.union({ setup = { database = { path = path } } }, { setup = { database = { path = other } } })
  assert(none == nil and tostring(why):find("$.setup.database.path: given two values", 1, true) ~= nil, tostring(why))
  assert(assert(PolicyMerge.merged({}).setup).database == nil)
end

local function test_restrict_refuses_a_database_before_it_holds_anything(tmp: string)
  local path = database_file(tmp)
  local ok, why = Sandbox.restrict({ setup = { database = { path = path } } })
  assert(not ok and tostring(why):find("^sandbox: restrict: ") ~= nil, why)
  assert(tostring(why):find("database", 1, true) and tostring(why):find("Child.start", 1, true), why)
end

--- Landlock only adds rights, so a running process cannot hold a cap a grant above gives more than.
local function test_restrict_refuses_a_live_cap_on_linux(tmp: string)
  if Sandbox.on_macos() then Test.skip("Seatbelt holds a cap by its denies") end
  local base = assert(Fs.absolute(tmp))
  assert(Fs.mkdirs(base .. "/.git"))
  local ok, why = Sandbox.restrict({ grants = { { path = base, letters = "rwc" }, { at_most = base .. "/.git", letters = "r" } } })
  assert(not ok and tostring(why):find("isolate \"file\"", 1, true) ~= nil, tostring(why))
end

local function test_intersect_keeps_the_deeper_path_with_the_letters_of_both()
  local a: Sandbox.Policy = { grants = { { path = "/srv", letters = "rwx" } } }
  local b: Sandbox.Policy = { grants = { { path = "/srv/data", letters = "rc" }, { path = "/etc", letters = "r" } } }
  local both = assert(Sandbox.intersect(a, b))
  local grants = Sandbox.paths(both)
  assert(#grants == 1, tostring(#grants))
  assert(assert(grants[1]).path == "/srv/data" and assert(grants[1]).letters == "r")
end

local function test_intersect_meets_connect_targets_and_lists()
  local a: Sandbox.Policy = { grants = { { calls = "fork" }, { calls = "jit" }, { connect = "*:443" }, { connect = "db.internal:5432" }, { env = "HOME" }, { env = "PATH" } } }
  local b: Sandbox.Policy = { grants = { { calls = "fork" }, { connect = "api.github.com:*" }, { env = "PATH" } } }
  local both = assert(Sandbox.intersect(a, b))
  assert(table.concat(Sandbox.connects(both), ",") == "api.github.com:443", table.concat(Sandbox.connects(both), ","))
  assert(table.concat(Sandbox.calls(both), ",") == "fork")
  assert(table.concat(Sandbox.env(both), ",") == "PATH")
end

local function test_intersect_takes_the_lower_limit_the_wider_isolation_and_tmp_of_both()
  local a: Sandbox.Policy = { limits = { cpu_seconds = 5 }, isolate = { "proc" }, setup = { tmp = true } }
  local b: Sandbox.Policy = { limits = { cpu_seconds = 2, open_files = 64 }, isolate = { "file" } }
  local both = assert(Sandbox.intersect(a, b))
  local limits = assert(both.limits)
  assert(limits.cpu_seconds == 2 and limits.open_files == 64)
  assert(table.concat(assert(both.isolate), ",") == "file,proc")
  assert(assert(both.setup).tmp == false)
end

--- A start held whole (`setup.whole`) is asked for by either policy a
--- merge or an intersection joins, and by neither where none asks.
local function test_whole_joins_true_where_either_asks()
  assert(assert(PolicyMerge.merged({}, { setup = { whole = true } }).setup).whole == true)
  assert(assert(PolicyMerge.merged({}, {}).setup).whole == nil)
  assert(assert(assert(Sandbox.intersect({ setup = { whole = true } }, {})).setup).whole == true)
  assert(assert(assert(Sandbox.intersect({}, { setup = { whole = true } })).setup).whole == true)
  assert(assert(assert(Sandbox.intersect({}, {})).setup).whole == nil)
end

local function test_intersect_joins_what_the_start_sets_up_and_refuses_two_users()
  local both = assert(Sandbox.intersect({ setup = { set_env = { A = "1" } } }, { setup = { set_env = { B = "2" } } }))
  local set = assert(assert(both.setup).set_env)
  assert(set["A"] == "1" and set["B"] == "2")
  local none, why = Sandbox.intersect({ setup = { user = 1000 } }, { setup = { user = 1001 } })
  assert(none == nil and tostring(why):find("user", 1, true) ~= nil, why)
  local empty, empty_why = Sandbox.intersect()
  assert(empty == nil and tostring(empty_why):find("^sandbox: ") ~= nil, empty_why)
end

local function test_intersect_with_itself_is_the_merged_policy()
  local p: Sandbox.Policy = { grants = { { path = "/a", letters = "rw" }, { path = "/a/b", letters = "x" }, { connect = "h:1" } } }
  local merged = assert(Sandbox.union(p))
  local both = assert(Sandbox.intersect(p, p))
  for _, path in ipairs({ "/a", "/a/b", "/a/b/c", "/z" }) do
    for _, letters in ipairs({ "r", "w", "x", "rwx" }) do
      local want = Sandbox.allows(merged, path, letters).ok
      assert(Sandbox.allows(both, path, letters).ok == want, path .. " " .. letters)
    end
  end
end

local function test_allows_reads_a_grant_as_landlock_does()
  local p: Sandbox.Policy = { grants = { { path = "/srv", letters = "rw" }, { path = "rel/dir", letters = "r" } } }
  assert(Sandbox.allows(p, "/srv", "rw").ok)
  assert(Sandbox.allows(p, "/srv/a//b/", "r").ok)
  assert(not Sandbox.allows(p, "/srvx", "r").ok)
  assert(not Sandbox.allows(p, "/srv/a", "x").ok)
  assert(Sandbox.allows(p, "rel/dir/f", "r").ok and not Sandbox.allows(p, "/rel/dir/f", "r").ok)
  local verdict = Sandbox.allows(p, "/etc/passwd", "r")
  local ok, why = verdict.ok, verdict.why
  assert(not ok and why == "sandbox: no grant gives r on /etc/passwd", why)
end

--- A process never restricted is held to what its start named, and to nothing where none named anything: this
--- test's worker is started under its policy, which names it.
local function test_held_is_what_the_start_named_in_a_process_never_restricted()
  local named = sys.getenv("COSMIC_SANDBOX_HELD")
  local held = Sandbox.held()
  if named == nil then
    assert(held == nil)
    return
  end
  assert(held ~= nil, named)
  assert(#Sandbox.paths(held) > 0, named)
  for _, grant in ipairs(Sandbox.paths(held)) do
    assert(grant.path:sub(1, 1) == "/", grant.path)
  end
end

--- What a start names its program held to: paths and caps made absolute, by the names the program sees (not
--- `from`), its calls and its limits, one a line.
local function test_held_text_names_paths_caps_calls_and_limits_absolute()
  local text = Sandbox.held_text({ grants = { { path = "data", letters = "rw" }, { path = ".", letters = "r" },
    { path = "/in", from = "/host", letters = "r" }, { at_most = "data/.git", letters = "r" },
    { calls = "fork" }, { connect = "example.com:443" }, { env = "HOME" } },
    isolate = { "file" }, limits = { cpu_seconds = 5, file_bytes = 10 } }, "/srv")
  local lines: mut {string: boolean} = {}
  for line in text:gmatch("[^\n]+") do
    lines[line] = true
  end
  assert(lines["path rw /srv/data"] == true, text)
  assert(lines["path r /srv"] == true, text)
  assert(lines["path r /in"] == true, text)
  assert(lines["cap r /srv/data/.git"] == true, text)
  assert(lines["calls fork"] == true, text)
  assert(lines["limit cpu_seconds 5"] == true and lines["limit file_bytes 10"] == true, text)
  assert(not text:find("example.com", 1, true) and not text:find("HOME", 1, true) and
      not text:find("/host", 1, true), text)
  -- Nothing is told against a directory that is not absolute, nor of a path that holds a newline.
  assert(Sandbox.held_text({ grants = { { path = "data", letters = "r" } } }, "srv") == "")
  assert(Sandbox.held_text({ grants = { { path = "a\nb", letters = "r" } } }, "/srv") == "")
  -- Under an outer hold the text is what both hold: a path the hold names, a `from` grant as the policy gives it,
  -- and the hold's caps beneath the policy's own paths alone.
  local outer: Sandbox.Policy = { grants = { { path = "/srv/data", letters = "r" }, { path = "/host", letters = "r" },
    { at_most = "/srv/data/x", letters = "r" }, { at_most = "/elsewhere/y", letters = "r" }, { calls = "fork" } } }
  local both = Sandbox.held_text({ grants = { { path = "/srv", letters = "rw" }, { path = "/in", from = "/host",
    letters = "r" }, { path = "/other", letters = "r" }, { calls = "fork" }, { calls = "jit" } },
    isolate = { "file" } }, "/srv", outer)
  local kept: mut {string: boolean} = {}
  for line in both:gmatch("[^\n]+") do
    kept[line] = true
  end
  assert(kept["path r /srv/data"] == true and kept["path r /in"] == true, both)
  assert(kept["cap r /srv/data/x"] == true and kept["calls fork"] == true, both)
  assert(not both:find("/other", 1, true) and not both:find("/elsewhere", 1, true) and
      not both:find("jit", 1, true), both)
end

local function test_intersect_meets_targets_as_the_relay_reads_them()
  local function met(a: string, b: string): string
    local both = assert(Sandbox.intersect({ grants = { { connect = a } } }, { grants = { { connect = b } } }))
    return table.concat(Sandbox.connects(both), ",")
  end
  -- "*" grants names alone: never an address or a tailnet node.
  assert(met("*:443", "10.0.0.5:443") == "")
  assert(met("*:*", "[::1]:443") == "")
  assert(met("*:*", "tag:db:5432") == "")
  assert(met("*:*", "api.github.com:443") == "api.github.com:443")
  -- Hosts are met canonical.
  assert(met("API.github.com.:443", "api.github.com:*") == "api.github.com:443")
  assert(met("[0::1]:443", "[::1]:*") == "[::1]:443")
  assert(met("tag:db:*", "tag:db:5432") == "tag:db:5432")
  assert(met("user:Will@Example.com:*", "user:will@example.com:22") == "user:will@example.com:22")
  assert(met("a.example:1", "a.example:2") == "")
end

local function test_intersect_holds_a_layer_with_no_open_files_to_the_default()
  local both = assert(Sandbox.intersect({ limits = { open_files = 4096 } }, {}))
  assert(assert(both.limits).open_files == 1024, tostring(assert(both.limits).open_files))
end

local function test_allows_refuses_letters_outside_rwxcu_or_none()
  local p: Sandbox.Policy = { grants = { { path = "/srv", letters = "rw" } } }
  assert(not Sandbox.allows(p, "/srv", "").ok)
  local verdict = Sandbox.allows(p, "/srv", "rz")
  local ok, why = verdict.ok, verdict.why
  assert(not ok and why:find("rwxcu", 1, true) ~= nil, why)
end

--- A path is checked at its real name: a link out of a grant is checked
--- at its target, and a name not there yet below the nearest directory
--- that is. A `.` or `..` below that, a dangling link, or a path that is
--- not absolute names no real path.
local function test_real_follows_links_and_keeps_what_is_not_there(tmp: string)
  local base = assert(Fs.absolute(tmp))
  assert(Fs.mkdirs(base .. "/in"))
  assert(Fs.symlink(base .. "/in", base .. "/link"))
  assert(Fs.symlink(base .. "/gone", base .. "/dangling"))
  assert(text_of(function() return Sandbox.real(base .. "/link/new/file") end) == base .. "/in/new/file")
  assert(text_of(function() return Sandbox.real(base .. "/in") end) == base .. "/in")
  local escaped, why = Sandbox.real(base .. "/in/no/../../escape")
  assert(escaped == nil and tostring(why):find("a .. below", 1, true) ~= nil, why)
  local dangling, dangling_why = Sandbox.real(base .. "/dangling/x")
  assert(dangling == nil and tostring(dangling_why):find("dangling link", 1, true) ~= nil, tostring(dangling_why))
  local bare, _ = Sandbox.real(base .. "/dangling")
  assert(bare == nil)
  local relative, _ = Sandbox.real("in/x")
  assert(relative == nil)
  assert(text_of(function() return Sandbox.real("/") end) == "")
end

--- Whether `policy` permits `action` at `path`.
local function permitted(policy: Sandbox.Policy, path: string, action: string, cwd?: string): boolean
  local real, _ = Sandbox.permits(policy, path, action, cwd)
  return real ~= nil
end

--- A cap takes back beneath it what a grant above gives, named absolutely or from `cwd`.
local function test_permits_holds_a_cap(tmp: string)
  local base = assert(Fs.absolute(tmp))
  assert(Fs.mkdirs(base .. "/.git"))
  assert(Fs.write(base .. "/.git/config", "x"))
  for _, cap in ipairs({ base .. "/.git", ".git" }) do
    local p: Sandbox.Policy = { grants = { { path = base, letters = "rwxc" }, { at_most = cap, letters = "r" } } }
    assert(permitted(p, base .. "/.git/config", "read", base) and permitted(p, base .. "/a", "create", base), cap)
    local _, why = Sandbox.permits(p, base .. "/.git/config", "write", base)
    assert(tostring(why):find("the cap of " .. base .. "/.git leaves no w", 1, true) ~= nil, tostring(why))
    assert(not permitted(p, base .. "/.git/hooks", "create", base) and not permitted(p, base .. "/.git/config", "run", base))
  end
end

--- Each action asks one letter: `c` of the directory that holds the name,
--- the rest of the path itself, as the kernel decides; a write of a name
--- not there yet makes it, and asks `w` and `c` of its directory.
local function test_permits_asks_each_action_of_the_path_or_its_directory(tmp: string)
  local base = assert(Fs.absolute(tmp))
  local inside, outside = base .. "/in", base .. "/out"
  assert(Fs.mkdirs(inside))
  assert(Fs.mkdirs(outside))
  assert(Fs.write(inside .. "/f.txt", "old"))
  local file: Sandbox.Policy = { grants = { { path = inside .. "/f.txt", letters = "rw" } } }
  assert(permitted(file, inside .. "/f.txt", "read") and permitted(file, inside .. "/f.txt", "write"))
  assert(text_of(function() return Sandbox.permits(file, inside .. "/f.txt", "read") end) == inside .. "/f.txt")
  -- A grant of the file alone lets it be changed, not made or removed.
  local made, why = Sandbox.permits(file, inside .. "/f.txt", "create")
  assert(made == nil and tostring(why):find("does not permit create", 1, true) ~= nil, why)
  assert(not permitted(file, inside .. "/f.txt", "remove"))
  local dir: Sandbox.Policy = { grants = { { path = inside, letters = "rwc" } } }
  assert(permitted(dir, inside .. "/new.txt", "create") and not permitted(dir, outside .. "/new.txt", "create"))
  assert(not permitted(dir, inside .. "/f.txt", "run"))
  -- A write of a name not there makes it and writes it: `w` alone, or
  -- `c` alone, does not.
  local written: Sandbox.Policy = { grants = { { path = inside, letters = "rw" } } }
  assert(permitted(written, inside .. "/f.txt", "write") and not permitted(written, inside .. "/new.txt", "write"))
  local made_only: Sandbox.Policy = { grants = { { path = inside, letters = "rc" } } }
  assert(permitted(made_only, inside .. "/new.txt", "create") and not permitted(made_only, inside .. "/new.txt", "write"))
  assert(permitted(dir, inside .. "/new.txt", "write"))
  -- A link outside the grant is written at its target, in it; it is
  -- removed or made again where it is, outside.
  assert(Fs.symlink(inside .. "/f.txt", outside .. "/link.txt"))
  assert(text_of(function() return Sandbox.permits(dir, outside .. "/link.txt", "write") end) == inside .. "/f.txt")
  assert(not permitted(dir, outside .. "/link.txt", "remove") and not permitted(dir, outside .. "/link.txt", "create"))
  -- A link inside the grant to a file outside is removed inside.
  assert(Fs.write(outside .. "/g.txt", "out"))
  assert(Fs.symlink(outside .. "/g.txt", inside .. "/out-link"))
  assert(permitted(dir, inside .. "/out-link", "remove") and not permitted(dir, inside .. "/out-link", "write"))
  -- A dangling link is refused, as the last name and above it.
  assert(Fs.symlink(outside .. "/new.txt", inside .. "/dangling"))
  assert(not permitted(dir, inside .. "/dangling", "write") and not permitted(dir, inside .. "/dangling/x", "create"))
  assert(not permitted(dir, inside .. "/no/../../out/x", "create"))
  -- A last name of . or .. names the directory it is in, or the one
  -- above: a remove or a create there would act on a directory the
  -- prefix of the path does not.
  assert(Fs.mkdirs(inside .. "/sub"))
  for _, path in ipairs({ inside .. "/sub/..", inside .. "/sub/.", inside .. "/sub/../", inside .. "/sub/./" }) do
    for _, action in ipairs({ "remove", "create", "write" }) do
      local real, refusal = Sandbox.permits(dir, path, action)
      assert(real == nil and tostring(refusal):find("names no file in a directory", 1, true) ~= nil,
        path .. " " .. action .. ": " .. tostring(real) .. " " .. tostring(refusal))
    end
  end
  assert(not permitted(dir, "in/f.txt", "read"))
  local _, unknown = Sandbox.permits(dir, inside, "append")
  assert(tostring(unknown):find("is no action", 1, true) ~= nil, unknown)
end

--- Sandbox.dir acts in the directory the check met: once it is open, a
--- link swapped in at the checked path, with the directory moved away,
--- does not send a write out of the grant; a path refused, a write the
--- grant gives no `c` for, and an act a directory has not, open nothing;
--- the walk the open makes fails at a link.
local function test_dir_acts_where_the_check_met(tmp: string)
  local base = assert(Fs.absolute(tmp))
  local granted, outside = base .. "/in/work", base .. "/out"
  assert(Fs.mkdirs(granted))
  assert(Fs.mkdirs(outside))
  local policy: Sandbox.Policy = { grants = { { path = base .. "/in", letters = "rwc" } } }
  local opened, name = Sandbox.dir(policy, granted .. "/note.txt", "write")
  local dir <close> = assert(opened, name)
  assert(name == "note.txt", name)
  -- The program swaps the checked directory for a link out of the grant.
  assert(Fs.rename(granted, base .. "/in/moved"))
  assert(Fs.symlink(outside, granted))
  assert(dir:write(name, "kept"))
  assert(assert(Fs.read(base .. "/in/moved/note.txt")) == "kept")
  assert(not assert(Fs.status(outside .. "/note.txt")).exists, "the write followed the link")
  local refused, why = Sandbox.dir(policy, outside .. "/note.txt", "write")
  assert(refused == nil and tostring(why):find("does not permit", 1, true) ~= nil, why)
  -- A write renames a file it makes over the name, so `w` without `c` is no write.
  local unmade, unmade_why = Sandbox.dir({ grants = { { path = base .. "/in", letters = "rw" } } },
    base .. "/in/moved/note.txt", "write")
  assert(unmade == nil and tostring(unmade_why):find("renames it over the name", 1, true) ~= nil, unmade_why)
  local removed, removed_why = Sandbox.dir(policy, base .. "/in/moved/note.txt", "remove")
  assert(removed == nil and tostring(removed_why):find("no act of a directory held", 1, true) ~= nil, removed_why)
  -- A link on the path when the directory opens fails the open, as one
  -- swapped in after the check would.
  local linked, link_why = Fs.dir(granted)
  local said = tostring(link_why)
  assert(linked == nil and (said:find("ELOOP", 1, true) ~= nil or said:lower():find("link", 1, true) ~= nil), said)
end

--- The root is in no directory an act could name it in, so it is refused
--- though the policy grants it.
local function test_dir_refuses_the_root()
  local dir, why = Sandbox.dir({ grants = { { path = "/", letters = "r" } } }, "/", "read")
  assert(dir == nil and tostring(why):find("/ is in no directory", 1, true) ~= nil, tostring(why))
end

--- A relative grant is read from `cwd`; a grant with `from`, or "/tmp" itself where the policy
--- isolates files with a `tmp` of its own, names another file inside the
--- sandbox, so it permits nothing outside, and the refusal says so,
--- while a grant beneath /tmp is bound in and counts; /proc is refused whatever is granted; a
--- policy that does not merge permits nothing, and says why; the root is
--- checked as "/".
local function test_permits_refuses_from_grants_and_proc(tmp: string)
  local base = assert(Fs.absolute(tmp))
  assert(Fs.mkdirs(base .. "/rel"))
  local relative: Sandbox.Policy = { grants = { { path = "rel", letters = "r" } } }
  assert(permitted(relative, base .. "/rel/x", "read", base) and not permitted(relative, base .. "/x", "read", base))
  local mapped: Sandbox.Policy = { grants = { { path = "/etc", letters = "r", from = base } } }
  assert(not permitted(mapped, "/etc/hosts", "read"))
  local isolated: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true }, grants = { { path = "/tmp", letters = "rwc" } } }
  local refused, own_tmp = Sandbox.permits(isolated, "/tmp/x", "create")
  assert(refused == nil and tostring(own_tmp):find("sandbox's own /tmp", 1, true) ~= nil, own_tmp)
  local relative_tmp: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true }, grants = { { path = "tmp", letters = "rwc" } } }
  assert(not permitted(relative_tmp, "/tmp/x", "create", "/"))
  local real_tmp = assert(Sandbox.real("/tmp"))
  if base:sub(1, #real_tmp + 1) == real_tmp .. "/" then
    local bound: Sandbox.Policy = { isolate = { "file" }, setup = { tmp = true }, grants = { { path = base, letters = "rwc" } } }
    assert(permitted(bound, base .. "/made.txt", "create"))
  end
  local everything: Sandbox.Policy = { grants = { { path = "/", letters = "rwxc" } } }
  local proc, why = Sandbox.permits(everything, "/proc/self/environ", "read")
  assert(proc == nil and tostring(why):find("/proc", 1, true) ~= nil, why)
  assert(text_of(function() return Sandbox.permits(everything, "/", "read") end) == "/")
  -- The root is no file in a directory: a grant of / does not let it be removed or made.
  for _, root in ipairs({ "/", "//" }) do
    for _, action in ipairs({ "remove", "create" }) do
      local real, refusal = Sandbox.permits(everything, root, action)
      assert(real == nil and tostring(refusal):find("names no file in a directory", 1, true) ~= nil,
        root .. " " .. action .. ": " .. tostring(real) .. " " .. tostring(refusal))
    end
  end
  local _, none = Sandbox.permits({ grants = { { profile = "nosuch" } } }, base, "read")
  assert(tostring(none):find("nosuch", 1, true) ~= nil, none)
end
