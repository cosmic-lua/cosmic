local Fs = require("cosmic.fs")
local PolicyJson = require("cosmic.policy")
local Sandbox = require("cosmic.sandbox")
local Seatbelt = require("cosmic.sandbox.seatbelt")
local rules = require("cosmic.sandbox.policy")
local sys = require("cosmic.sys")

local BASE <const> = [[(version 1)
(deny default)
(allow file-read-metadata)
(allow file-read-data (literal (param "ROOT")))
(allow sysctl-read)
(deny sysctl-read (sysctl-name-prefix "kern.proc"))
(allow signal (target self))
(deny process-info*)
(allow process-info* (target self))
(deny syscall-unix (syscall-number 251 252 253 254 255 256 258 259 260 261 262 263 264 265 418 419))
]]

local function compile(policy: Sandbox.Policy, paths?: {string:Seatbelt.Path}): Seatbelt.Profile
  return (assert(Seatbelt.compile(policy, { paths = paths or {} })))
end

local function test_empty_policy_denies_every_file_network_and_process_fork()
  local out = compile({})
  assert(out.text == BASE, out.text)
  local held = 0
  for _, _ in pairs(out.parameters) do
    held = held + 1
  end
  assert(out.parameters["ROOT"] == "/" and held == 1)
  local held_files = assert(sys.getrlimit(sys.RLIMIT_NOFILE))
  assert(out.rlimits["nofile"] == math.min(1024, held_files.hard) and out.rlimits["core"] == 0)
  assert((assert(Seatbelt.compile({}))).text == BASE)
end

local function test_letters_grant_only_their_operations()
  local operations: {string:string} = {
    r = "file-read* file-map-executable", w = "file-write-data", x = "process-exec file-map-executable",
    u = "network-outbound",
  }
  for letter, operation in pairs(operations) do
    local out = compile({ grants = { { path = "one", letters = letter } } },
      { one = { path = "/one", directory = false } })
    assert(out.text == BASE .. '(allow ' .. operation .. ' (literal (param "PATH_1")))\n', out.text)
    assert(out.parameters["PATH_1"] == "/one" and out.parameters["PATH_2"] == nil)
  end
  -- `c` is of the names in a directory: on a file it gives nothing.
  local file = compile({ grants = { { path = "one", letters = "c" }, { path = "two", letters = "rwc" } } },
    { one = { path = "/one", directory = false }, two = { path = "/two", directory = false } })
  assert(file.text == BASE .. [[(allow file-read* file-map-executable (literal (param "PATH_1")))
(allow file-write-data (literal (param "PATH_1")))
]], file.text)
  assert(file.parameters["PATH_1"] == "/two" and file.parameters["PATH_2"] == nil)
end

--- The names `out` pins: neither removed nor made, whatever a grant gives.
local function pinned(out: Seatbelt.Profile): string
  local held: mut {string} = {}
  for name in out.text:gmatch('%(deny file%-write%-unlink file%-write%-create %(literal %(param "([%w_]+)"%)%)%)') do
    held[#held + 1] = out.parameters[name] or name
  end
  table.sort(held)
  return table.concat(held, " ")
end

--- `subpath` matches the directory itself, so a grant of `c` pins it, and
--- the policy's `tmp` too, and one beneath another grant of `c`; not one that
--- gives no `c`.
local function test_a_directory_granted_c_is_itself_pinned()
  local paths: {string:Seatbelt.Path} = { a = { path = "/a", directory = true }, ab = { path = "/ab", directory = true },
    ["a/b"] = { path = "/a/b", directory = true }, d = { path = "/d", directory = true } }
  assert(pinned(compile({ grants = { { path = "a", letters = "rwc" }, { path = "a/b", letters = "rwxc" },
    { path = "ab", letters = "c" }, { path = "d", letters = "rw" } }, setup = { tmp = true } }, paths)) == "/a /a/b /ab TMP")
  assert(pinned(compile({ grants = { { path = "a", letters = "rw" }, { path = "a/b", letters = "rwc" } } }, paths)) == "/a/b")
end

local function test_directory_profile_is_recursive_and_parameterized()
  local out = compile({ grants = { { path = "data", letters = "rwc" } } },
    { data = { path = "/private/data", directory = true } })
  assert(out.text == BASE .. [[(allow file-read* file-map-executable (subpath (param "PATH_1")))
(allow file-write-data (subpath (param "PATH_1")))
(allow file-write-create file-write-unlink (subpath (param "PATH_1")))
(deny file-write-unlink file-write-create (literal (param "PATH_1")))
]], out.text)
  assert(out.parameters["PATH_1"] == "/private/data")
  assert(not out.text:find("/private/data", 1, true), out.text)
end

--- A cap is a deny after every allow, so the last rule to match takes
--- back beneath it what a grant above gives; without x it denies exec too.
local function test_a_cap_denies_after_the_allows()
  local out = compile({ grants = { { path = "w", letters = "rwxc" }, { at_most = "w/.git", letters = "r" } } },
    { w = { path = "/w", directory = true }, ["w/.git"] = { path = "/w/.git", directory = true } })
  assert(out.text == BASE .. [[(allow file-read* file-map-executable (subpath (param "PATH_1")))
(allow file-write-data (subpath (param "PATH_1")))
(allow process-exec file-map-executable (subpath (param "PATH_1")))
(allow file-write-create file-write-unlink (subpath (param "PATH_1")))
(deny file-write-unlink file-write-create (literal (param "PATH_1")))
(deny file-write-data file-write-create file-write-unlink file-write-mode file-write-owner file-write-times file-write-flags file-write-xattr (subpath (param "CAP_1")))
(deny file-write* (subpath (param "CAP_1")))
(deny network-outbound (subpath (param "CAP_1")))
(deny process-exec (subpath (param "CAP_1")))
]], out.text)
  assert(out.parameters["CAP_1"] == "/w/.git" and out.parameters["PATH_1"] == "/w")
  local rx = compile({ grants = { { path = "w", letters = "rwxc" }, { at_most = "w/bin", letters = "rx" } } },
    { w = { path = "/w", directory = true }, ["w/bin"] = { path = "/w/bin", directory = true } })
  assert(rx.text:find('(deny file-write* (subpath (param "CAP_1")))', 1, true) ~= nil, rx.text)
  assert(rx.text:find("(deny process-exec", 1, true) == nil, rx.text)
  local _, why = Seatbelt.compile({ grants = { { path = "w", letters = "rwc" }, { at_most = "w/.git", letters = "r" } } },
    { paths = { w = { path = "/w", directory = true } } })
  assert(why ~= nil and why.message:find("has no resolved host path", 1, true) ~= nil, tostring(why))
end

--- Seatbelt lets a rule naming an operation win over a wildcard, so a cap
--- denies by name each operation any grant allows: every letter, `fattr`
--- and `tmp` together, at a path a cap holds.
local function test_a_cap_denies_by_name_each_operation_a_grant_allows()
  local out = compile({ grants = { { path = "w", letters = "rwxcu" }, { calls = "fattr" },
    { at_most = "w/.git", letters = "r" } }, setup = { tmp = true } },
    { w = { path = "/w", directory = true }, ["w/.git"] = { path = "/w/.git", directory = true } })
  local allowed: mut {string:boolean} = {}
  local denied: mut {string:boolean} = {}
  for line in out.text:gmatch("[^\n]+") do
    local verdict, rest = line:match("^%((%a+) (.*)$")
    if verdict ~= nil and rest ~= nil then
      for op in rest:gmatch("[%a%*%-]+") do
        if op == "subpath" or op == "literal" or op == "param" then break end
        if verdict == "allow" and (line:find("PATH_1", 1, true) ~= nil or line:find("TMP", 1, true) ~= nil) then
          allowed[op] = true
        end
        if verdict == "deny" and line:find("CAP_1", 1, true) ~= nil then denied[op] = true end
      end
    end
  end
  assert(next(allowed) ~= nil, out.text)
  for op in pairs(allowed) do
    local reads = op == "file-read*" or op == "file-map-executable"
    assert(reads or denied[op] == true, op .. " is allowed beneath a cap of r, which denies it only by a wildcard:\n" .. out.text)
  end
end

--- A cap holds a path by name, so no directory between it and a grant of
--- `c` above it is renamed or removed, nor one made at its name: the
--- program cannot move the cap's path aside and back.
local function test_a_cap_pins_the_directories_on_its_way()
  local paths: {string:Seatbelt.Path} = { w = { path = "/w", directory = true },
    ["w/ci/deeper/pin"] = { path = "/w/ci/deeper/pin", directory = false } }
  local out = compile({ grants = { { path = "w", letters = "rwxc" }, { at_most = "w/ci/deeper/pin", letters = "r" } } }, paths)
  assert(pinned(out) == "/w /w/ci /w/ci/deeper", out.text)
  -- Where no grant above gives `c`, nothing there is renamed: none is pinned.
  local read = compile({ grants = { { path = "w", letters = "rw" }, { at_most = "w/ci/deeper/pin", letters = "r" } } }, paths)
  assert(read.text:find("CAP_DIR_", 1, true) == nil, read.text)
end

--- Many files of the same letters are named by few anchored patterns, each
--- value a parameter, in which "." stands for itself; a directory, a path a
--- pattern does not take as it is, a socket and the files of a few keep a
--- rule each.
local function test_many_files_of_the_same_letters_share_patterns()
  local grants: mut {Sandbox.Grant} = {}
  local paths: mut {string:Seatbelt.Path} = {}
  local function add(path: string, letters: string, directory: boolean)
    grants[#grants + 1] = { path = path, letters = letters }
    paths[path] = { path = path, directory = directory }
  end
  for i = 1, 400 do
    add(string.format("/data/a b/@x~1+y/file-%03d.txt", i), "r", false)
  end
  add("/data/dir", "r", true)
  add("/data/(odd)", "r", false)
  add("/data/caf\u{e9}", "r", false)
  add("/data/written", "rw", false)
  add("/data/socket", "ru", false)
  local out = compile({ grants = grants }, paths)
  local seen: mut {string:boolean} = {}
  local patterns, bytes = 0, 0
  for name, value in pairs(out.parameters) do
    if name:find("^FILES_") ~= nil then
      patterns = patterns + 1
      bytes = math.max(bytes, #value)
      assert(out.text:find('(allow file-read* file-map-executable (regex (param "' .. name .. '")))', 1, true), out.text)
      local inner = assert(value:match("^%^%((.*)%)%$$"), value)
      for one in inner:gmatch("[^|]+") do
        assert(one:find("[^\\][.+]") == nil, one)
        seen[one:gsub("\\([.+])", "%1")] = true
      end
    end
  end
  assert(patterns > 1 and patterns < 10 and bytes < 5000, tostring(patterns) .. " patterns, the longest " .. tostring(bytes))
  local count = 0
  for path in pairs(seen) do
    assert(paths[path] ~= nil, path)
    count = count + 1
  end
  assert(count == 400, tostring(count))
  local rest: mut {string} = {}
  for i = 1, 5 do
    rest[i] = out.parameters["PATH_" .. tostring(i)]!
  end
  table.sort(rest)
  assert(table.concat(rest, " ") == "/data/(odd) /data/caf\u{e9} /data/dir /data/socket /data/written")
  assert(out.parameters["PATH_6"] == nil and not out.text:find("/data", 1, true), out.text)
  -- A few files are a rule each.
  local few = compile({ grants = { grants[1]!, grants[2]! } }, paths)
  assert(few.parameters["PATH_2"] ~= nil and few.parameters["FILES_1"] == nil, few.text)
end

--- A pattern holds the files of one set of letters, 32 or more, and gives
--- them those letters alone: a capped file is among those of the letters its
--- cap leaves.
local function test_a_pattern_gives_its_files_their_letters_alone()
  local paths: mut {string:Seatbelt.Path} = {}
  local function files(count: integer, prefix: string, letters: string, into: mut {Sandbox.Grant})
    for i = 1, count do
      local path = prefix .. tostring(i)
      into[#into + 1] = { path = path, letters = letters }
      paths[path] = { path = path, directory = false }
    end
  end
  local grants: mut {Sandbox.Grant} = { { calls = "fattr" }, { at_most = "/w/1", letters = "r" } }
  files(32, "/r/", "r", grants)
  files(33, "/w/", "rw", grants)
  files(31, "/x/", "rx", grants)
  local out = compile({ grants = grants }, paths)
  local given: mut {string:mut {string}} = {}
  for operations, name in out.text:gmatch('%(allow ([^()]+) %(regex %(param "([%w_]+)"%)%)%)') do
    local members = assert(out.parameters[name]):sub(3, -3)
    local first = if ("|" .. members):find("|/r/1|", 1, true) ~= nil then "r" else members:sub(2, 2) end
    local rules_of: mut {string} = given[first] or {}
    rules_of[#rules_of + 1] = operations
    given[first] = rules_of
    local own = 0
    for one in members:gmatch("[^|]+") do
      assert(one:sub(1, 3) == "/" .. first .. "/" or (first == "r" and one == "/w/1"), first .. " holds " .. one)
      if one ~= "/w/1" then own = own + 1 end
      assert(first == "r" or one ~= "/w/1", "a capped file is in a pattern that writes")
    end
    assert(own == 32, members)
  end
  assert(table.concat(given["r"] or {}, "; ") == "file-read* file-map-executable", out.text)
  assert(table.concat(given["w"] or {}, "; ") == "file-read* file-map-executable; file-write-data; " ..
      "file-write-mode file-write-owner file-write-times file-write-flags file-write-xattr", out.text)
  assert(given["x"] == nil, "31 files share a pattern")
end

--- ROOT, `tmp`, the terminal and each grant count as a parameter; a start takes at most
--- SEATBELT_PARAMETER_MAX.
local function test_more_parameters_than_a_start_takes_are_refused()
  local most = require("internal.cosmic.process").SEATBELT_PARAMETER_MAX
  local function policy_of(n: integer, tmp: boolean): Sandbox.Policy, {string:Seatbelt.Path}
    local grants: mut {Sandbox.Grant} = {}
    local paths: mut {string:Seatbelt.Path} = {}
    for i = 1, n do
      local path = "/data/" .. tostring(i)
      grants[i] = { path = path, letters = "r" }
      paths[path] = { path = path, directory = false }
    end
    return { grants = grants, setup = { tmp = tmp } }, paths
  end
  local fits, fits_paths = policy_of(most - 1, false)
  assert(#compile(fits, fits_paths).text > 0)
  for _, case in ipairs({ { n = most, tmp = false }, { n = most - 1, tmp = true } }) do
    local over, over_paths = policy_of(case.n, case.tmp)
    local none, why = Seatbelt.compile(over, { paths = over_paths })
    assert(none == nil and tostring(why) == "seatbelt: grants: the paths the profile holds, " .. tostring(most + 1) ..
        ", are past the most it takes, " .. tostring(most) .. "; grant a directory above them instead", why)
  end
end

local function test_promises_are_precise_and_fattr_only_reaches_writable_grants()
  local out = compile({ grants = {
    { path = "read", letters = "r" }, { path = "write", letters = "w" }, { calls = "jit" }, { calls = "fork" }, { calls = "fattr" },
  } }, { read = { path = "/read", directory = false }, write = { path = "/write", directory = false } })
  assert(out.text == BASE .. [[(allow process-fork)
(allow dynamic-code-generation)
(allow file-read* file-map-executable (literal (param "PATH_1")))
(allow file-write-data (literal (param "PATH_2")))
(allow file-write-mode file-write-owner file-write-times file-write-flags file-write-xattr (literal (param "PATH_2")))
]], out.text)
  assert(not out.text:find("mach", 1, true) and not out.text:find("file-write*", 1, true))
  local read = compile({ grants = { { path = "read", letters = "r" }, { calls = "fattr" } } },
    { read = { path = "/read", directory = false } })
  assert(not read.text:find("file-write", 1, true))
end

local function test_quotes_parentheses_newlines_and_equals_never_enter_profile_text()
  local attacks = { '/data/")) (allow default) ;', "/data/\n(allow default)", "/data/PATH_1=x" }
  for _, path in ipairs(attacks) do
    local out = compile({ grants = { { path = path, letters = "ru" } } },
      { [path] = { path = path, directory = false } })
    assert(out.text == BASE .. [[(allow file-read* file-map-executable (literal (param "PATH_1")))
(allow network-outbound (literal (param "PATH_1")))
]], out.text)
    assert(out.parameters["PATH_1"] == path)
    assert(not out.text:find(path, 1, true), out.text)
  end
end

local function test_aliases_and_grant_order_produce_one_canonical_profile()
  local paths: {string:Seatbelt.Path} = {
    a = { path = "/same", directory = false }, b = { path = "/same", directory = false },
    c = { path = "/other", directory = true },
  }
  local first = compile({ grants = {
    { path = "a", letters = "x" }, { path = "b", letters = "r" }, { path = "c", letters = "w" },
  } }, paths)
  local second = compile({ grants = {
    { path = "c", letters = "w" }, { path = "b", letters = "r" }, { path = "a", letters = "x" },
  } }, paths)
  assert(first.text == second.text, second.text)
  assert(first.parameters["PATH_1"] == "/other" and first.parameters["PATH_2"] == "/same")
  assert(first.parameters["PATH_3"] == nil)
  assert(first.text == BASE .. [[(allow file-write-data (subpath (param "PATH_1")))
(allow file-read* file-map-executable (literal (param "PATH_2")))
(allow process-exec file-map-executable (literal (param "PATH_2")))
]], first.text)
end

local function test_system_expands_mac_paths_only_and_cosmic_names_the_supplied_program()
  local paths: {string:Seatbelt.Path} = {
    ["/System/Library"] = { path = "/System/Library", directory = true },
    ["/System/Cryptexes/OS"] = { path = "/System/Cryptexes/OS", directory = true },
    ["/etc/passwd"] = { path = "/private/etc/passwd", directory = false },
    ["/dev/null"] = { path = "/dev/null", directory = false },
    ["/lib"] = { path = "/lib", directory = true },
    ["program"] = { path = "/opt/cosmic", directory = false },
  }
  local out = assert(Seatbelt.compile({ grants = { { profile = "system" }, { path = "program", letters = "rx" } } },
    { paths = paths }))
  assert(out.parameters["PATH_1"] == "/System/Cryptexes/OS")
  assert(out.parameters["PATH_2"] == "/System/Library")
  assert(out.parameters["PATH_3"] == "/dev/null")
  assert(out.parameters["PATH_4"] == "/opt/cosmic")
  assert(out.parameters["PATH_5"] == "/private/etc/passwd" and out.parameters["PATH_6"] == nil)
  assert(out.text == BASE .. [[(allow file-read* file-map-executable (subpath (param "PATH_1")))
(allow file-read* file-map-executable (subpath (param "PATH_2")))
(allow file-read* file-map-executable (literal (param "PATH_3")))
(allow file-write-data (literal (param "PATH_3")))
(allow file-read* file-map-executable (literal (param "PATH_4")))
(allow process-exec file-map-executable (literal (param "PATH_4")))
(allow file-read* file-map-executable (literal (param "PATH_5")))
]], out.text)
end

local function test_rlimits_are_returned_for_the_enforcement_caller()
  local out = compile({ limits = { open_files = 9, file_bytes = 100, cpu_seconds = 2 } })
  assert(out.rlimits["nofile"] == 9 and out.rlimits["core"] == 0)
  assert(out.rlimits["fsize"] == 100 and out.rlimits["cpu"] == 2)
  assert(out.text == BASE)
end

local function test_unmet_policy_fields_are_refused()
  local record Unmet
    policy: Sandbox.Policy
    says: string
  end
  local cases: {Unmet} = {
    { policy = { isolate = { "file" } }, says = "isolate" },
    { policy = { grants = { { connect = "example.com:443" } } }, says = "connect or credential needs the port of the network relay" },
    { policy = { grants = { { loopback = "127.0.0.1" } } }, says = "loopback" },
    { policy = { grants = { { calls = "nest" } } }, says = "nest" },
    { policy = { grants = { { path = "a", from = "b", letters = "r" } } }, says = "from" },
    { policy = { limits = { processes = 2 } }, says = "limits.processes" },
    { policy = { limits = { tmp_bytes = 4096 } }, says = "limits.tmp_bytes" },
    { policy = { limits = { memory_bytes = 4096 } }, says = "limits.memory_bytes" },
    { policy = { limits = { cpu_percent = 50 } }, says = "limits.cpu_percent" },
    { policy = { setup = { database = { path = "/does/not/exist" } } }, says = "database" },
    { policy = { setup = { set_env_digests = { A = string.rep("0", 64) } } }, says = "set_env_digests" },
    { policy = { grants = { { profile = "unrecognized" } } }, says = "unknown profile" },
    { policy = { grants = { { path = "a", letters = "bad" } } }, says = "letters" },
    { policy = { grants = { { profile = "cosmic" } } }, says = "no profile \"cosmic\"" },
    { policy = { setup = { set_env = { A = "secret" }, set_env_digests = { A = string.rep("0", 64) } } },
      says = "set_env_digests" },
  }
  for _, case in ipairs(cases) do
    local out, why = Seatbelt.compile(case.policy, { paths = {} })
    assert(out == nil and tostring(why):find(case.says, 1, true) ~= nil, why)
  end
end

--- A policy's `connect` reaches the network through the relay alone: the
--- profile lets the program connect to the relay's port on the loopback over
--- TCP, and to nothing else, nor bind or listen anywhere.
local function test_connect_reaches_the_relay_port_alone()
  local out = assert(Seatbelt.compile({ grants = { { connect = "example.com:443" } } }, { paths = {}, relay_port = 49152 }))
  assert(out.text == BASE .. '(allow network-outbound (remote tcp "localhost:49152"))\n', out.text)
  for _, port in ipairs({ 0, 65536, -1 }) do
    local refused, why = Seatbelt.compile({ grants = { { connect = "example.com:443" } } }, { paths = {}, relay_port = port })
    assert(refused == nil and tostring(why):find("needs the port", 1, true) ~= nil, tostring(why))
  end
  local stray, why = Seatbelt.compile({}, { paths = {}, relay_port = 49152 })
  assert(stray == nil and tostring(why):find("no connect", 1, true) ~= nil, tostring(why))
end

--- The relay's own profile connects anywhere, as its grants decide,
--- accepts at its own port of the loopback and binds nothing; it reaches
--- no Mach service, configd's DNS configuration included; and it runs its
--- core alone, mapping what else it is granted `x` as a library.
local function test_the_relay_profile_connects_out_and_accepts_at_its_port()
  local paths: {string:Seatbelt.Path} = {
    ["/core"] = { path = "/real/core", directory = false },
    ["/db"] = { path = "/real/db", directory = false },
    ["/usr"] = { path = "/usr", directory = true },
  }
  local out = assert(Seatbelt.compile({ grants = { { path = "/usr", letters = "rx" } } },
    { paths = paths, core = "/core", database = "/db", serves_relay = 49153 }))
  assert(out.text:find('(allow process-exec file-map-executable (literal (param "PATH_1")))', 1, true) ~= nil and
      out.parameters["PATH_1"] == "/real/core", out.text)
  assert(out.text:find('(allow file-map-executable (subpath (param "PATH_3")))', 1, true) ~= nil and
      out.parameters["PATH_3"] == "/usr", out.text)
  assert(select(2, out.text:gsub("process%-exec", "")) == 1, "the core alone runs: " .. out.text)
  assert(out.text:find([[(allow network-outbound (remote ip "*:*"))
(allow network-inbound (local tcp "localhost:49153"))
]], 1, true), out.text)
  -- It asks the servers its starter read, so it reaches no configd service.
  assert(not out.text:find("mach-lookup", 1, true), out.text)
  assert(not out.text:find("network-bind", 1, true), out.text)
  local refused, why = Seatbelt.compile({}, { paths = {}, serves_relay = 0 })
  assert(refused == nil and tostring(why):find("serves_relay needs the port", 1, true) ~= nil, tostring(why))
end

--- `tmp`'s directory is made after the profile, so the profile grants it
--- `rwc` through a parameter its caller sets: none is in the text or the
--- parameters until then.
local function test_tmp_is_granted_through_a_parameter_the_caller_sets()
  local out = compile({ setup = { tmp = true } })
  assert(out.text == BASE .. [[(allow file-read* file-map-executable (subpath (param "TMP")))
(allow file-write-data (subpath (param "TMP")))
(allow file-write-create file-write-unlink (subpath (param "TMP")))
(deny file-write-unlink file-write-create (literal (param "TMP")))
]], out.text)
  assert(out.tmp == "TMP" and out.parameters["TMP"] == nil)
  assert(compile({}).tmp == nil)
  local held = compile({ setup = { tmp = true }, grants = { { calls = "fattr" } } })
  assert(held.text:find('file-write-xattr (subpath (param "TMP"))', 1, true), held.text)
end

--- A policy's mark is the one Mach service its profile lets a program look
--- up, by its whole name and as a parameter. A name of any other form is
--- refused: it could be a real service's. Two marks do not merge, and one
--- is kept by a merge, an intersection and the text.
local function test_a_mark_is_the_one_service_looked_up()
  local mark, other = assert(Sandbox.mark()), assert(Sandbox.mark())
  assert(mark ~= other and mark:find("^cosmic%.mark%.%x+$") ~= nil, mark)
  local policy: Sandbox.Policy = { setup = { mark = mark } }
  local out = compile(policy)
  assert(out.text == BASE .. '(allow mach-lookup (global-name (param "MARK")))\n', out.text)
  assert(out.parameters["MARK"] == mark)
  for _, name in ipairs({ "", "com.apple.cfprefsd.agent", "cosmic.mark.", mark .. "0", mark:upper(), mark .. "\n" }) do
    local none, why = Seatbelt.compile({ setup = { mark = name } }, { paths = {} })
    assert(none == nil and tostring(why):find("a mark is a name Sandbox.mark made", 1, true) ~= nil, tostring(why))
    local ended, end_why = Sandbox.end_marked(name)
    assert(ended == nil and tostring(end_why):find("is no name Sandbox.mark made", 1, true) ~= nil, tostring(end_why))
  end
  for _, join in ipairs({ Sandbox.union, Sandbox.intersect }) do
    assert(assert(assert(join(policy, {})).setup).mark == mark)
    local none, why = join(policy, { setup = { mark = other } })
    assert(none == nil and tostring(why):find("mark", 1, true) ~= nil, tostring(why))
  end
  local decoded = assert(PolicyJson.decode(PolicyJson.encode(assert(Sandbox.union(policy)))))
  assert(assert(decoded.setup).mark == mark)
end

--- A program held to a grant that gives `w` may plant a link there; a
--- later grant, cap or database reached through it, which would hand the
--- next sandbox what it names, is refused, relative ones too. A link that
--- stays within the writer, and one above it, are followed. Beneath a
--- grant that only reads, a link that leads out of it is refused unless
--- it is the system's (root's): these are the test's own.
local function test_a_grant_through_a_link_planted_in_a_grant_is_refused(tmp: string)
  local proj, secret = tmp .. "/proj", tmp .. "/secret"
  assert(Fs.mkdirs(proj .. "/inside"))
  assert(Fs.mkdirs(secret))
  assert(Fs.write(secret .. "/x", "secret"))
  assert(Fs.write(proj .. "/inside/x", "inside"))
  assert(sys.symlink(secret, proj .. "/tools"))
  assert(sys.symlink("inside", proj .. "/within"))
  assert(sys.symlink("../secret", proj .. "/up"))
  assert(sys.symlink(proj, tmp .. "/above"))
  -- One above it that names one within, by a whole path and a relative one.
  assert(sys.symlink(proj .. "/tools", tmp .. "/own"))
  assert(sys.symlink("proj/up", tmp .. "/own2"))
  assert(sys.symlink("above/../proj/within", tmp .. "/kept"))
  -- Stays within, and is climbed out of from where it leads.
  assert(sys.symlink(".", proj .. "/self"))
  -- Past the root, which is its own parent.
  local up = ("../"):rep(64)
  assert(sys.symlink(up .. ".." .. assert(sys.realpath(proj)) .. "/inside", proj .. "/past"))
  assert(sys.symlink(up .. "../.." .. assert(sys.realpath(proj)) .. "/inside", proj .. "/past2"))
  -- To a directory above the link: a grant of it holds the link too.
  assert(sys.symlink(tmp, proj .. "/over"))
  assert(sys.symlink("..", proj .. "/over2"))
  local function resolved(policy: Sandbox.Policy, base?: string): string
    local options, why = Seatbelt.resolve(policy, base)
    if options ~= nil then return "" end
    return tostring(why)
  end
  local function refused(why: string): boolean
    return why:find("reached through the link", 1, true) ~= nil
  end
  local function grants(...: Sandbox.Grant): Sandbox.Policy
    return { grants = { ... } }
  end
  for _, policy in ipairs({
      grants({ path = proj, letters = "rw" }, { path = proj .. "/tools", letters = "r" }),
      grants({ path = proj, letters = "rc" }, { path = proj .. "/tools/x", letters = "r" }),
      grants({ path = proj, letters = "rw" }, { path = proj .. "/up/x", letters = "r" }),
      grants({ path = tmp .. "/above", letters = "rw" }, { path = tmp .. "/above/tools", letters = "r" }),
      grants({ path = proj, letters = "r" }, { path = proj .. "/tools", letters = "r" }),
      grants({ path = proj, letters = "rw" }, { path = tmp .. "/own", letters = "r" }),
      grants({ path = proj, letters = "rw" }, { path = tmp .. "/own2/x", letters = "rw" }),
      grants({ path = proj, letters = "rw" }, { at_most = tmp .. "/own", letters = "r" }),
      grants({ path = proj, letters = "rw" }, { path = proj .. "/self/../secret", letters = "r" }),
      grants({ path = proj, letters = "rw" }, { at_most = proj .. "/tools", letters = "r" }),
      grants({ path = proj, letters = "rwc" }, { path = proj .. "/over", letters = "rwc" }),
      grants({ path = proj, letters = "r" }, { path = proj .. "/over", letters = "r" }),
      grants({ path = proj, letters = "r" }, { path = proj .. "/over", letters = "rwc" }),
      grants({ path = proj, letters = "rwc" }, { path = proj .. "/over", letters = "rwc" },
          { path = proj .. "/over2", letters = "rwc" }),
  }) do
    local why = resolved(policy)
    assert(refused(why), why)
  end
  local relative = resolved(grants({ path = "proj", letters = "rw" }, { path = "proj/tools", letters = "r" }), tmp)
  assert(refused(relative), relative)
  for _, policy in ipairs({
      grants({ path = proj, letters = "rw" }, { path = proj .. "/within/x", letters = "r" }),
      grants({ path = tmp .. "/above", letters = "rw" }),
      grants({ path = proj, letters = "rw" }, { path = tmp .. "/kept/x", letters = "r" }),
      grants({ path = proj, letters = "rw" }, { path = proj .. "/inside/../../secret", letters = "r" }),
      grants({ path = proj, letters = "rw" }, { path = proj .. "/within/../inside/x", letters = "r" }),
      grants({ path = proj, letters = "rw" }, { path = proj .. "/past/x", letters = "r" },
          { path = proj .. "/past2/x", letters = "r" }),
      grants({ path = proj .. "/tools", letters = "r" }),
  }) do
    local why = resolved(policy)
    assert(why == "", why)
  end
end

local function test_a_database_grants_its_core_and_itself_and_not_this_programs_file(tmp: string)
  local database = tmp .. "/sealed.db"
  assert(Fs.write(database, "a regular file"))
  local paths: {string:Seatbelt.Path} = {
    ["/core"] = { path = "/private/core", directory = false },
    [database] = { path = database, directory = false },
    ["/launcher"] = { path = "/private/launcher", directory = false },
  }
  local policy: Sandbox.Policy = { setup = { database = { path = database } } }
  local out = assert(Seatbelt.compile(policy, { paths = paths, core = "/core", database = database }))
  assert(out.text == BASE .. '(allow file-read* file-map-executable (literal (param "PATH_1")))\n' ..
      '(allow process-exec file-map-executable (literal (param "PATH_1")))\n' ..
      '(allow file-read* file-map-executable (literal (param "PATH_2")))\n', out.text)
  -- Sorted by path: the core's /private/core is before the database's path.
  assert(out.parameters["PATH_1"] == "/private/core" and out.parameters["PATH_2"] == database, out.text)
  assert(not out.text:find("write", 1, true) and not out.text:find("launcher", 1, true), out.text)
  for _, value in pairs(out.parameters) do
    assert(value ~= "/private/launcher", "the launcher is granted a program on a database")
  end
end

--- A core that applies its profile at boot runs already: it is granted `r`, which maps and does not run, unless the
--- policy's own grant gives `x`.
local function test_a_booted_core_is_read_and_not_run()
  local paths: {string:Seatbelt.Path} = {
    ["/core"] = { path = "/private/core", directory = false },
    ["/launcher"] = { path = "/private/launcher", directory = false },
  }
  local policy: Sandbox.Policy = {}
  local out = assert(Seatbelt.compile(policy, { paths = paths, core = "/core", booted = true }))
  assert(not out.text:find("process-exec", 1, true), out.text)
  assert(out.text:find('(allow file-read* file-map-executable (literal (param "PATH_1")))', 1, true), out.text)
  local started = assert(Seatbelt.compile(policy, { paths = paths, core = "/core" }))
  assert(started.text:find("process-exec", 1, true), started.text)
  local granted: Sandbox.Policy = { grants = { { path = "/launcher", letters = "rx" } } }
  local runs = assert(Seatbelt.compile(granted, { paths = paths, core = "/core", booted = true }))
  local _, execs = runs.text:gsub("process%-exec", "")
  assert(execs == 1, runs.text)
end

local function test_a_database_needs_the_core_and_the_file_the_core_runs_on(tmp: string)
  local database, other = tmp .. "/sealed.db", tmp .. "/other.db"
  assert(Fs.write(database, "a regular file"))
  assert(Fs.write(other, "another one"))
  local paths: mut {string:Seatbelt.Path} = {
    ["/core"] = { path = "/private/core", directory = false },
    [database] = { path = database, directory = false },
    [other] = { path = other, directory = false },
  }
  local policy: Sandbox.Policy = { setup = { database = { path = database } } }
  local out, why = Seatbelt.compile(policy, { paths = paths })
  assert(out == nil and tostring(why):find("database needs the core", 1, true) ~= nil, tostring(why))
  out, why = Seatbelt.compile(policy, { paths = paths, core = "/core" })
  assert(out == nil and tostring(why):find("database needs the core", 1, true) ~= nil, tostring(why))
  out, why = Seatbelt.compile(policy, { paths = paths, core = "/core", database = other })
  assert(out == nil and tostring(why):find("is not the database the core is run on", 1, true) ~= nil, tostring(why))
  -- The same file by another name is the one.
  paths["/by-link"] = { path = database, directory = false }
  assert(Seatbelt.compile(policy, { paths = paths, core = "/core", database = "/by-link" }))
end

--- What a policy reaches on macOS is macOS's "system" list, not Linux's.
local function test_the_grants_a_policy_reaches_are_macoss_own()
  local held: mut {string:string} = {}
  for _, grant in ipairs(Seatbelt.grants({
      grants = { { profile = "system" }, { path = "/srv", letters = "r" } } })) do
    held[grant.path] = grant.letters
  end
  assert(held["/System/Library"] == "r" and held["/sbin"] == "r" and held["/srv"] == "r")
  assert(#Seatbelt.grants({}) == 0)
end

--- What the "system" profile holds does not depend on whether it is
--- compiled raw, merged first, or merged and read back from JSON: each
--- reaches macOS's list, including /System/Library and /sbin. The profile of
--- macOS is drawn as a host that has every path would give it.
local function test_system_profile_means_the_same_raw_merged_and_through_json()
  local raw: Sandbox.Policy = { grants = { { profile = "system" } } }
  local profile = rules.system_profile("darwin", function(_: string): boolean return true end)
  local merged = assert(Sandbox.union(profile))
  local decoded = assert(PolicyJson.decode(PolicyJson.encode(merged)))
  local paths: mut {string:Seatbelt.Path} = {}
  for _, grant in ipairs(Seatbelt.grants(raw)) do
    paths[grant.path] = { path = "/real" .. grant.path, directory = true }
  end
  local want = compile(raw, paths)
  assert(want.parameters["PATH_1"] ~= nil)
  for _, other in ipairs({ profile, merged, decoded }) do
    assert(#Sandbox.profiles(other) == 0)
    local seen: mut {string:string} = {}
    for _, grant in ipairs(Sandbox.paths(other)) do
      seen[grant.path] = grant.letters
    end
    assert(seen["/System/Library"] == "r" and seen["/sbin"] == "r" and seen["/lib64"] == nil)
    assert(seen["/private/var/db/dyld"] == "r" and seen["/dev/dtracehelper"] == "rw")
    local got = compile(other, paths)
    assert(got.text == want.text, got.text)
    for name, value in pairs(want.parameters) do
      assert(got.parameters[name] == value, name)
    end
  end
end

local function test_missing_or_noncanonical_host_paths_fail_closed()
  local out, why = Seatbelt.compile({ grants = { { path = "a", letters = "r" } } }, { paths = {} })
  assert(out == nil and tostring(why):find("resolved host path", 1, true) ~= nil, why)
  for _, path in ipairs({ "relative", "/has/../parent", "/has/./dot", "/double//slash", "/trailing/", "/nul\0" }) do
    out, why = Seatbelt.compile({ grants = { { path = "a", letters = "r" } } },
      { paths = { a = { path = path, directory = false } } })
    assert(out == nil and tostring(why):find("canonical host path", 1, true) ~= nil, why)
  end
  out, why = Seatbelt.compile({ grants = { { path = "a", letters = "r" }, { path = "b", letters = "w" } } },
    { paths = { a = { path = "/same", directory = true }, b = { path = "/same", directory = false } } })
  assert(out == nil and tostring(why):find("two directory kinds", 1, true) ~= nil, why)
end

--- A path of a profile, the core or the database that cannot be granted
--- refuses the whole profile, rather than leaving that path out of it.
local function test_each_path_the_start_itself_adds_is_refused_as_a_grant_is()
  local good: Seatbelt.Path = { path = "/private/core", directory = false }
  local bad: Seatbelt.Path = { path = "relative", directory = false }
  local cases: {Seatbelt.Options} = {
    { paths = { ["/usr"] = bad } },
    { paths = { ["/core"] = bad }, core = "/core" },
    { paths = {}, core = "/core" },
    { paths = { ["/core"] = good, ["/db"] = bad }, core = "/core", database = "/db" },
    { paths = { ["/core"] = good }, core = "/core", database = "/db" },
  }
  local wanted: {string} = { 'grant "/usr" needs an absolute', 'grant "/core" needs an absolute',
    'grant "/core" has no resolved', 'grant "/db" needs an absolute', 'grant "/db" has no resolved' }
  for i, options in ipairs(cases) do
    local out, why = Seatbelt.compile({ grants = { { profile = "system" } } }, options)
    assert(out == nil and tostring(why):find(wanted[i]!, 1, true) ~= nil, tostring(i) .. ": " .. tostring(why))
  end
end

--- A path that is not there refuses the resolution, named by what asked for it:
--- a grant, a cap, the core, the database, the policy's own database or the terminal.
local function test_each_path_that_is_not_there_is_refused_by_name(tmp: string)
  local absent = tmp .. "/absent"
  local function refused(policy: Sandbox.Policy, wanted: string, core?: string, database?: string, terminal?: string)
    local options, why = Seatbelt.resolve(policy, nil, core, database, terminal)
    assert(options == nil and tostring(why):find(wanted .. string.format("%q", absent), 1, true) ~= nil,
      wanted .. ": " .. tostring(why))
  end
  refused({ grants = { { path = absent, letters = "r" } } }, "grant ")
  refused({ grants = { { path = tmp, letters = "rw" }, { at_most = absent, letters = "r" } } }, "cap ")
  refused({}, "seatbelt: ", absent)
  refused({}, "seatbelt: ", nil, absent)
  refused({ setup = { database = { path = absent } } }, "seatbelt: ")
  refused({}, "terminal ", nil, nil, absent)
end

local function test_compiling_does_not_mutate_the_policy_or_paths()
  local policy: Sandbox.Policy = { grants = { { profile = "system" }, { path = "a//b", letters = "xr" } } }
  local paths: {string:Seatbelt.Path} = { ["a//b"] = { path = "/real", directory = false } }
  local out = compile(policy, paths)
  assert(out.parameters["PATH_1"] == "/real")
  local grant = assert(Sandbox.paths(policy)[1], "the policy kept its grant")
  assert(grant.path == "a//b" and grant.letters == "xr")
  local kept = assert(paths["a//b"], "the paths kept their entry")
  assert(Sandbox.profiles(policy)[1] == "system" and kept.path == "/real")
end

local function test_a_terminal_grants_its_slave_and_dev_tty_by_parameter_and_nothing_otherwise()
  local without = compile({ grants = { { profile = "system" } } })
  assert(not without.text:find("/dev/tty", 1, true) and without.parameters["TTY"] == nil, without.text)
  local out = (assert(Seatbelt.compile({}, { paths = {}, terminal = "/dev/ttys004" })))
  assert(out.text == BASE .. [[(allow file-read-data file-write-data file-ioctl (literal (param "TTY")))
(allow file-read-data file-write-data file-ioctl (literal "/dev/tty"))
(allow file-read-data (literal "/dev"))
]], out.text)
  assert(out.parameters["TTY"] == "/dev/ttys004")
  assert(not out.text:find("ttys004", 1, true), out.text)
  local refused, why = Seatbelt.compile({}, { paths = {}, terminal = "ttys004" })
  assert(refused == nil and tostring(why):find("terminal needs an absolute canonical path", 1, true) ~= nil, why)
end

--- A policy's limits are its processes' rlimits: 1024 open files unless
--- it says (never above this process's own hard limit), no core dump, and
--- file size and CPU time only where it gives them.
local function test_a_policys_limits_are_its_rlimits()
  local held = assert(sys.getrlimit(sys.RLIMIT_NOFILE))
  local default = rules.rlimits(nil)
  assert(default["nofile"] == math.min(1024, held.hard) and default["core"] == 0, tostring(default["nofile"]))
  assert(default["fsize"] == nil and default["cpu"] == nil)
  local given = rules.rlimits({ open_files = 64, file_bytes = 4096, cpu_seconds = 5 })
  assert(given["nofile"] == 64 and given["core"] == 0 and given["fsize"] == 4096 and given["cpu"] == 5)
end
