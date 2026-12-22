--- `cosmic hash` (cmd/cosmic/hash.tl), run in this process with its standard
--- input and output stood in for: each algorithm's digest, standard input,
--- several files, names that need escaping, `check` and `--quiet`,
--- HMAC (RFC 4231 for SHA-256, and every algorithm against [`Hash.hmac`]),
--- `--json`, a lost write, and a large input in bounded memory.
--- cmd/cosmic/hash_tool_test.tl starts the program for what a process alone
--- shows. The sums-file parser's fuzz properties are in
--- cmd/cosmic/hash_sums_fuzz_test.tl.

local bare_fixture = require("internal.build.bare_fixture")
local Codec = require("cosmic.codec")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local Verb = require("cmd.cosmic.help.hash")
local hash = require("cmd.cosmic.hash")
local support = require("internal.build.test_support_fixture")
local Test = require("cosmic.test")
local type Failure = require("cosmic.failure")

Test.policy{ cpu_features = true }

--- One line of `--json`.
local record Row
  path: string
  algorithm: string
  digest: string
end
local ROW <const> = Shape.record_of("Row")

--- `--json`'s lines, each checked against [`Row`].
local function rows_of(text: string): {Row}
  local rows: mut {Row} = {}
  for line in text:gmatch("([^\n]*)\n") do
    local row, why = ROW:decode_into(line)
    assert(row ~= nil, tostring(why) .. ": " .. text)
    rows[#rows + 1] = row
  end
  return rows
end

--- One run: `words` after `cosmic hash`, and `stdin` standing in for
--- standard input; `out_fails` says why each write to standard output fails.
local function run(words: {string}, stdin?: string | Stream.Reader, out_fails?: string): bare_fixture.Ran
  local argv = bare_fixture.argv("hash", words)
  return bare_fixture.capture(function(io: bare_fixture.Writers): integer
    return hash.run(argv, {
      out = io.out,
      err = io.err,
      stdin = function(): Stream.Reader?, string
        if stdin == nil then return nil, "no standard input in this test" end
        if stdin is string then return Stream.from_string(stdin), "" end
        return stdin, ""
      end,
    })
  end, { out_fails = out_fails })
end

local function file(tmp: string, name: string, text: string): string
  local path = tmp .. "/" .. name
  assert(Fs.write(path, text))
  return path
end

local ABC <const>: {string:string} = {
  ["unsafe-md5"] = "900150983cd24fb0d6963f7d28e17f72",
  ["unsafe-sha1"] = "a9993e364706816aba3e25717850c26c9cd0d89d",
  ["sha224"] = "23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7",
  ["sha256"] = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  ["sha384"] = "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7",
  ["sha512"] = "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f",
  ["sha3-224"] = "e642824c3f8cf24ad09234ee7d3c766fc9a3a5168d0c94ad73b46fdf",
  ["sha3-256"] = "3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532",
  ["sha3-384"] = "ec01498288516fc926459f58e2c6ad8df9b473cb0fc08c2596da7cf0e49be4b298d88cea927ac7f539f1edf228376d25",
  ["sha3-512"] = "b751850b1a57168a5693cd924b6b096e08f621827444f70d884f5d0240d2712e10e116e9192af3c91a7ec57647e3934057340b4cf408d5a56592f8274eec53f0",
  ["blake2s"] = "508c5e8c327c14e2e1a72ba34eeb452f37458b209ed63a294d999b4c86675982",
}

--- The digest of "abc" under `algorithm`, which the table above holds.
local function abc(algorithm: string): string
  local digest = ABC[algorithm]
  assert(digest, algorithm .. " has a known digest of abc")
  return digest
end

local ALGORITHMS <const>: {Hash.Algorithm} = {
  "unsafe-md5", "unsafe-sha1", "sha224", "sha256", "sha384", "sha512",
  "sha3-224", "sha3-256", "sha3-384", "sha3-512", "blake2s",
}

local function test_each_algorithm_has_its_known_digest(tmp: string)
  local path = file(tmp, "abc", "abc")
  for _, algorithm in ipairs(ALGORITHMS) do
    local ran = run({ "-a", algorithm, path })
    assert(ran.code == 0 and ran.err == "", algorithm .. ": " .. ran.err)
    assert(ran.out == abc(algorithm) .. "  " .. path .. "\n", algorithm .. ": " .. ran.out)
  end
end

--- SHA-512 is the default, for a 256-bit margin against a quantum
--- collision search; `check` with no `-a` takes the SHA-2 algorithm a
--- sums file's first digest is as long as, so a SHA256SUMS file and
--- the default's own output both check.
local function test_sha512_is_the_default_and_stdin_is_a_dash(tmp: string)
  local bare = run({}, "abc")
  assert(bare.code == 0 and bare.out == abc("sha512") .. "  -\n", bare.out)
  local a = file(tmp, "a", "abc")
  for _, algorithm in ipairs({ "sha224", "sha256", "sha384", "sha512" }) do
    local checked = run({ "check", file(tmp, algorithm, abc(algorithm) .. "  " .. a .. "\n") })
    assert(checked.code == 0 and checked.out == a .. ": OK\n", algorithm .. ": " .. checked.out .. checked.err)
  end
  local dash = run({ "-a", "unsafe-sha1", "-" }, "abc")
  assert(dash.out == abc("unsafe-sha1") .. "  -\n", dash.out)
  local empty = run({ file(tmp, "empty", "") })
  assert(empty.out == "cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e  " .. tmp .. "/empty\n", empty.out)
end

local function test_several_files_print_in_order_and_stdin_may_be_among_them(tmp: string)
  local a, b = file(tmp, "a", "abc"), file(tmp, "b", "")
  local ran = run({ "-a", "unsafe-md5", a, "-", b }, "abc")
  assert(ran.code == 0, ran.err)
  assert(ran.out == abc("unsafe-md5") .. "  " .. a .. "\n" .. abc("unsafe-md5") .. "  -\n" ..
      "d41d8cd98f00b204e9800998ecf8427e  " .. b .. "\n", ran.out)
end

local function test_an_unreadable_file_is_named_and_the_rest_still_print(tmp: string)
  local good = file(tmp, "good", "abc")
  local ran = run({ tmp .. "/missing", good })
  assert(ran.code == 5, ran.code)
  assert(ran.out == abc("sha512") .. "  " .. good .. "\n", ran.out)
  assert(ran.err:find("cosmic: hash: " .. tmp .. "/missing", 1, true), ran.err)
  local dir = run({ tmp })
  assert(dir.code == 5 and dir.out == "", dir.out .. dir.err)
end

local function test_names_with_a_backslash_or_newline_are_escaped_as_gnu_does(tmp: string)
  local odd = file(tmp, "a\nb", "abc")
  local slashed = file(tmp, "c\\d", "abc")
  local plain = file(tmp, "plain", "abc")
  local ran = run({ odd, slashed, plain })
  assert(ran.code == 0, ran.err)
  local prefix = tmp:gsub("\\", "\\\\")
  assert(ran.out == "\\" .. abc("sha512") .. "  " .. prefix .. "/a\\nb\n" ..
      "\\" .. abc("sha512") .. "  " .. prefix .. "/c\\\\d\n" ..
      abc("sha512") .. "  " .. plain .. "\n", ran.out)
  -- What it printed, it checks.
  local sums = file(tmp, "sums", ran.out)
  local checked = run({ "check", sums })
  assert(checked.code == 0 and checked.err == "", checked.err)
  -- Names come back escaped, as GNU prints them.
  assert(checked.out == "\\" .. prefix .. "/a\\nb: OK\n\\" .. prefix .. "/c\\\\d: OK\n" .. plain .. ": OK\n", checked.out)
end

local function test_a_carriage_return_is_escaped_and_gnus_own_bytes_are_read(tmp: string)
  local cr = file(tmp, "a\rb", "abc")
  local ran = run({ "-a", "unsafe-md5", cr })
  local prefix = tmp:gsub("\\", "\\\\")
  assert(ran.out == "\\" .. abc("unsafe-md5") .. "  " .. prefix .. "/a\\rb\n", ran.out)
  -- The bytes coreutils 9.4 writes for `a\rb`, `c\d`, and a newline in a name.
  local gnu = file(tmp, "gnu", "\\" .. abc("unsafe-md5") .. "  a\\rb\n" .. "\\" .. abc("unsafe-md5") .. "  c\\\\d\n" ..
      "\\" .. abc("unsafe-md5") .. "  n\\nl\n")
  assert(Fs.write(tmp .. "/a\rb", "abc"))
  assert(Fs.write(tmp .. "/c\\d", "abc"))
  assert(Fs.write(tmp .. "/n\nl", "abc"))
  local checked = run({ "check", "-a", "unsafe-md5", gnu }, nil)
  -- The names are relative to `tmp`, which this run is not in: each
  -- fails to open, named as the list escapes it.
  assert(checked.code == 5 and checked.out:find("\\a\\rb: FAILED open or read", 1, true) ~= nil, checked.out)
  local absolute = file(tmp, "abs", "\\" .. abc("unsafe-md5") .. "  " .. prefix .. "/a\\rb\n")
  local found = run({ "check", "-a", "unsafe-md5", absolute })
  assert(found.code == 0 and found.out == "\\" .. prefix .. "/a\\rb: OK\n", found.out .. found.err)
  -- Any other escape is refused.
  local bad = run({ "check", "-a", "unsafe-md5", file(tmp, "bad", "\\" .. abc("unsafe-md5") .. "  a\\tb\n") })
  assert(bad.code == 5 and bad.err:find("bad escape", 1, true) ~= nil, bad.err)
end

local function test_json_refuses_a_path_it_cannot_write_and_exits_5(tmp: string)
  local good = file(tmp, "good", "abc")
  local odd = tmp .. "/bad\255"
  -- A name that is not UTF-8 is one only some filesystems hold: APFS
  -- (macOS) refuses it with EILSEQ, so no such path can reach `--json`
  -- there, and the Linux legs hold this case.
  local wrote, why = Fs.write(odd, "abc")
  if not wrote then
    assert(tostring(why):find("Illegal byte sequence", 1, true), tostring(why))
    return
  end
  local ran = run({ "--json", odd, good })
  assert(ran.code == 5, ran.code)
  assert(ran.err:find("--json cannot write this path", 1, true), ran.err)
  local rows = rows_of(ran.out)
  assert(#rows == 1 and rows[1].path == good)
end

local function test_check_refuses_a_path_that_is_not_a_regular_file(tmp: string)
  local sums = file(tmp, "sums", abc("sha256") .. "  " .. tmp .. "\n" .. abc("sha256") .. "  /dev/zero\n")
  local ran = run({ "check", sums })
  assert(ran.code == 5, ran.code)
  assert(ran.out == tmp .. ": FAILED open or read\n/dev/zero: FAILED open or read\n", ran.out)
  assert(ran.err:find("not a regular file", 1, true), ran.err)
end

local function test_a_crlf_sums_file_leaves_the_cr_in_the_name(tmp: string)
  local a = file(tmp, "a", "abc")
  local ran = run({ "check", file(tmp, "crlf", abc("sha256") .. "  " .. a .. "\r\n") })
  assert(ran.code == 5 and ran.out == "\\" .. a .. "\\r: FAILED open or read\n", ran.out)
end

local function test_a_key_file_ending_in_a_newline_warns_and_keeps_it(tmp: string)
  local ran = run({ "--hmac-file", file(tmp, "k", "secret\n") }, "abc")
  assert(ran.code == 0 and ran.err:find("ends in a newline", 1, true) ~= nil, ran.err)
  assert(ran.out == Codec.hex(Hash.hmac("sha512", "secret\n", "abc")) .. "  -\n", ran.out)
  assert(run({ "--hmac-file", file(tmp, "k2", "secret") }, "abc").err == "")
end

local function test_a_key_from_standard_input_with_a_dash(tmp: string)
  local a = file(tmp, "a", "abc")
  local ran = run({ "--hmac-file", "-", a }, "secret")
  assert(ran.code == 0, ran.err)
  assert(ran.out == Codec.hex(Hash.hmac("sha512", "secret", "abc")) .. "  " .. a .. "\n", ran.out)
  -- Standard input is read once: the key, or the bytes to hash, not both.
  for _, line in ipairs({ { "--hmac-file", "-" }, { "--hmac-file", "-", "-" }, { "--hmac-file", "-", a, "-" },
      { "check", "--hmac-file", "-", "-" } }) do
    local refused = run(line, "secret")
    assert(refused.code == 2 and refused.out == "", table.concat(line, " "))
    assert(refused.err:find("both read standard input", 1, true) ~= nil, refused.err)
  end
  -- A sums file that lists "-" cannot hash it once standard input was the key.
  local sums = file(tmp, "sums", Codec.hex(Hash.hmac("sha256", "secret", "")) .. "  -\n")
  local listed = run({ "check", "--hmac-file", "-", sums }, "secret")
  assert(listed.code == 5 and listed.err:find("standard input holds the key", 1, true) ~= nil, listed.err)
end

local function test_json_is_a_line_of_path_algorithm_digest_per_input(tmp: string)
  local a = file(tmp, "a", "abc")
  local ran = run({ "--json", "-a", "unsafe-sha1", a, "-" }, "abc")
  assert(ran.code == 0, ran.err)
  local rows = rows_of(ran.out)
  assert(#rows == 2)
  assert(rows[1].path == a and rows[1].algorithm == "unsafe-sha1" and rows[1].digest == abc("unsafe-sha1"))
  assert(support.nth(rows, 2).path == "-" and support.nth(rows, 2).digest == abc("unsafe-sha1"))
  local hmac = run({ "--json", "--hmac-file", file(tmp, "key", "k"), a })
  local row = support.nth(rows_of(hmac.out), 1)
  assert(row.algorithm == "hmac-sha512", row.algorithm)
  assert(run({ "--json" }, "").out:find('"digest"', 1, true))
end

--- A sums file over `a` (right), `b` (wrong) and a missing file.
local function mixed(tmp: string): string
  local a = file(tmp, "a", "abc")
  local b = file(tmp, "b", "not abc")
  return file(tmp, "sums", abc("sha256") .. "  " .. a .. "\n" .. abc("sha256") .. "  " .. b .. "\n" ..
      abc("sha256") .. "  " .. tmp .. "/gone\n")
end

local function test_check_says_ok_failed_and_missing_and_exits_1(tmp: string)
  local sums = mixed(tmp)
  local ran = run({ "check", sums })
  assert(ran.code == 1, ran.code)
  assert(ran.out == tmp .. "/a: OK\n" .. tmp .. "/b: FAILED\n" .. tmp .. "/gone: FAILED open or read\n", ran.out)
  assert(ran.err:find("1 of 3 computed checksum did NOT match", 1, true), ran.err)
  assert(ran.err:find("1 listed file could not be read", 1, true), ran.err)
end

local function test_check_of_only_matches_exits_0(tmp: string)
  local a = file(tmp, "a", "abc")
  local sums = file(tmp, "sums", abc("sha256") .. "  " .. a .. "\n")
  local ran = run({ "check", sums })
  assert(ran.code == 0 and ran.out == a .. ": OK\n" and ran.err == "", ran.out .. ran.err)
end

local function test_quiet_prints_only_the_failures(tmp: string)
  local ran = run({ "check", mixed(tmp), "--quiet" })
  assert(ran.code == 1)
  assert(ran.out == tmp .. "/b: FAILED\n" .. tmp .. "/gone: FAILED open or read\n", ran.out)
  local a = file(tmp, "a", "abc")
  local ok = run({ "check", "--quiet", file(tmp, "ok", abc("sha256") .. "  " .. a .. "\n") })
  assert(ok.code == 0 and ok.out == "", ok.out)
end

local function test_check_reads_markers_uppercase_comments_and_the_algorithm(tmp: string)
  local a = file(tmp, "a", "abc")
  local sums = file(tmp, "sums", "# a comment\n\n" .. abc("unsafe-sha1"):upper() .. " *" .. a .. "\n" ..
      abc("unsafe-sha1") .. "  " .. a)
  local ran = run({ "check", "-a", "unsafe-sha1", sums })
  assert(ran.code == 0, ran.err)
  assert(ran.out == a .. ": OK\n" .. a .. ": OK\n", ran.out)
  -- With no -a, digests as long as SHA-1's are named, not guessed.
  local wrong = run({ "check", sums })
  assert(wrong.code == 5 and wrong.out == "", wrong.out)
  assert(wrong.err:find("name it with -a unsafe-sha1", 1, true) ~= nil, wrong.err)
  -- An escaped first line, after a comment and a blank line, still
  -- names the algorithm; -a, where given, wins over the digests' length.
  local escaped = file(tmp, "escaped", "# sums\n\n\\" .. abc("sha384") .. "  " .. tmp:gsub("\\", "\\\\") .. "/a\\nb\r\n")
  local inferred = run({ "check", escaped })
  assert(inferred.err:find("improperly formatted", 1, true) == nil, inferred.err)
  local named = run({ "check", "-a", "sha256", escaped })
  assert(named.code == 5 and named.err:find("improperly formatted", 1, true) ~= nil, named.err)
end

local function test_a_malformed_line_is_reported_and_exits_5(tmp: string)
  local a = file(tmp, "a", "abc")
  local sums = file(tmp, "sums", abc("sha256") .. "  " .. a .. "\nthis is not a sum\n" ..
      abc("sha256") .. " " .. a .. "\n")
  local ran = run({ "check", sums })
  assert(ran.code == 5, ran.code)
  assert(ran.out == a .. ": OK\n", ran.out)
  assert(ran.err:find(sums .. ":2: improperly formatted", 1, true), ran.err)
  assert(ran.err:find(sums .. ":3: improperly formatted", 1, true), ran.err)
  local none = run({ "check", file(tmp, "empty", "") })
  assert(none.code == 5 and none.err:find("no checksum lines found", 1, true) ~= nil, none.err)
  assert(run({ "check", tmp .. "/absent" }).code == 5)
end

local function test_check_reads_a_sums_file_from_stdin(tmp: string)
  local a = file(tmp, "a", "abc")
  local ran = run({ "check", "-" }, abc("sha256") .. "  " .. a .. "\n")
  assert(ran.code == 0 and ran.out == a .. ": OK\n", ran.out .. ran.err)
  -- A `-` entry cannot read the standard input that holds the list.
  local self = run({ "check", "-" }, abc("sha256") .. "  -\n")
  assert(self.code == 5 and self.out == "-: FAILED open or read\n", self.out)
  -- From a file, it reads standard input.
  local piped = run({ "check", file(tmp, "s", abc("sha256") .. "  -\n") }, "abc")
  assert(piped.code == 0 and piped.out == "-: OK\n", piped.out)
end

local function test_hmac_sha256_matches_rfc_4231(tmp: string)
  local ones = file(tmp, "key1", string.rep("\x0b", 20))
  local first = run({ "-a", "sha256", "--hmac-file", ones, file(tmp, "m1", "Hi There") })
  assert(first.out:sub(1, 64) == "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7", first.out)
  local second = run({ "-a", "sha256", "--hmac-file", file(tmp, "key2", "Jefe"), "-" }, "what do ya want for nothing?")
  assert(second.out == "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843  -\n", second.out)
  -- A key longer than the block is hashed first (test case 6).
  local long = file(tmp, "key6", string.rep("\xaa", 131))
  local sixth = run({ "-a", "sha256", "--hmac-file", long }, "Test Using Larger Than Block-Size Key - Hash Key First")
  assert(sixth.out == "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54  -\n", sixth.out)
end

local function test_hmac_of_every_algorithm_agrees_with_hash_hmac(tmp: string)
  local keys = { "", "k", string.rep("K", 64), string.rep("K", 65), string.rep("K", 72), string.rep("K", 73),
    string.rep("K", 104), string.rep("K", 105), string.rep("K", 128), string.rep("K", 129),
    string.rep("K", 136), string.rep("K", 137), string.rep("K", 144), string.rep("K", 145), string.rep("K", 200) }
  local messages = { "", "abc", string.rep("m", 300) }
  for _, algorithm in ipairs(ALGORITHMS) do
    for _, key in ipairs(keys) do
      local key_file = file(tmp, "key", key)
      for _, message in ipairs(messages) do
        local ran = run({ "-a", algorithm, "--hmac-file", key_file }, message)
        local want = Codec.hex(Hash.hmac(algorithm, key, message))
        assert(ran.out == want .. "  -\n", algorithm .. " key " .. tostring(#key) .. " message " .. tostring(#message))
      end
    end
  end
end

local function test_check_verifies_an_hmac_only_under_its_key(tmp: string)
  local a = file(tmp, "a", "abc")
  local key = file(tmp, "key", "secret")
  local sums = file(tmp, "sums", run({ "--hmac-file", key, a }).out)
  assert(run({ "check", sums, "--hmac-file", key }).code == 0)
  local wrong = run({ "check", sums, "--hmac-file", file(tmp, "other", "other") })
  assert(wrong.code == 1 and wrong.out == a .. ": FAILED\n", wrong.out)
  assert(run({ "check", sums }).code == 1)
end

local function test_hmac_key_file_keeps_its_bytes_exactly(tmp: string)
  local with_newline = run({ "--hmac-file", file(tmp, "k", "secret\n") }, "abc")
  local without = run({ "--hmac-file", file(tmp, "k2", "secret") }, "abc")
  assert(with_newline.out ~= without.out)
  assert(without.out == Codec.hex(Hash.hmac("sha512", "secret", "abc")) .. "  -\n")
  local missing = run({ "--hmac-file", tmp .. "/nokey" }, "abc")
  assert(missing.code == 5 and missing.err:find("--hmac-file", 1, true) ~= nil, missing.err)
end

local function test_a_bad_command_line_exits_2_and_prints_nothing(tmp: string)
  local a = file(tmp, "a", "abc")
  local sums = file(tmp, "sums", abc("sha256") .. "  " .. a .. "\n")
  for _, words in ipairs({ -- checked: cast_refused
      { "-a", "sha9", a }, { "--quiet", a }, { "check", "--json", sums }, { "check" },
      { "check", sums, a }, { "--hmac", "k", a }, { "check", sums, "--hmac", "k" }, { "--bogus", a },
      { "check", "" }, { "" },
  } as {{string}}) do
    local ran = run(words, "")
    assert(ran.code == 2 and ran.out == "", table.concat(words, " ") .. ": " .. ran.out)
    assert(ran.err:find("cosmic: hash: ", 1, true), table.concat(words, " "))
  end
  assert(run({ "-a", "sha9", a }).err:find("-a takes unsafe-md5, unsafe-sha1,", 1, true))
  assert(run({ "check", sums, a }).err:find("cosmic: hash: check: takes one sums file", 1, true))
  assert(run({ "check", sums, a }).err:find("; usage: cosmic hash check [options] <sums|->", 1, true))
  assert(run({ "check" }).err:find("but was given none", 1, true))
  -- The spellings before `-a` and `check` point at what replaced them.
  assert(run({ "--check", sums }).err:find("`cosmic hash check <sums>` checks a sums file", 1, true))
  assert(run({ "--sha512", a }).err:find("name the algorithm with -a sha512", 1, true))
end

--- `check` is a command only as the first word, and `./check` is the file of that name.
local function test_a_file_named_check_is_hashed_as_dot_check(tmp: string)
  local named = file(tmp, "check", "abc")
  local here = Fs.dirname(named)
  local ran = run({ here .. "/./check" })
  assert(ran.code == 0 and ran.out == abc("sha512") .. "  " .. here .. "/./check\n", ran.out .. ran.err)
end

local function test_a_failed_write_exits_5_in_every_mode(tmp: string)
  local a = file(tmp, "a", "abc")
  local sums = file(tmp, "sums", abc("sha256") .. "  " .. a .. "\n")
  local full = "No space left on device"
  for _, words in ipairs({ { a }, { "--json", a }, { "check", sums }, { "check", "-" } } as {{string}}) do -- checked: cast_refused
    local ran = run(words, abc("sha256") .. "  " .. a .. "\n", full)
    assert(ran.code == 5, table.concat(words, " ") .. ": " .. tostring(ran.code))
    assert(ran.err == "cosmic: hash: standard output: No space left on device\n", ran.err)
  end
  -- A `--quiet` check that has nothing to say has nothing to lose.
  assert(run({ "check", sums, "--quiet" }, nil, full).code == 0)
end

--- A Reader of `total` bytes of one repeating chunk, noting the most Lua
--- memory in use at any of its reads.
local function pattern(total: integer, chunk: string): Stream.Reader, function(): integer
  local left = { value = total }
  local peak = { value = 0 }
  local reader: Stream.Reader = { -- checked: literal_shape
    read = function(_self: Stream.Reader, max_bytes?: integer): (string | false) | (nil, Failure)
      peak.value = math.max(peak.value, math.floor(collectgarbage("count") as number)) -- checked: cast_refused
      if left.value == 0 then return false end
      local size = math.min(left.value, max_bytes or #chunk, #chunk)
      left.value = left.value - size
      return chunk:sub(1, size)
    end,
    close = function(): boolean, string return true, "" end,
  }
  return reader, function(): integer return peak.value end
end

local function test_a_large_input_streams_in_bounded_memory()
  local chunk = string.rep("0123456789abcdef", 4096)
  local total = 96 * 1024 * 1024
  local expected = (assert(Hash.hasher("sha256")))
  for _ = 1, total // #chunk do
    expected:update(chunk)
  end
  local raw = expected:digest()
  local want = Codec.hex(raw as string) -- checked: cast_refused
  collectgarbage()
  local before = math.floor(collectgarbage("count") as number) -- checked: cast_refused
  local reader, peak = pattern(total, chunk)
  local ran = run({ "-a", "sha256", "-" }, reader)
  assert(ran.code == 0 and ran.out == want .. "  -\n", ran.out .. ran.err)
  -- 96 MiB went through; Lua held a few chunks of it at a time, never
  -- the whole.
  local grew = peak() - before
  assert(grew < 8 * 1024, "Lua memory grew by " .. tostring(grew) .. " KiB while hashing 96 MiB")
end

--- `check` picks its algorithm by the first digest where the line names none, so its help gives no other default.
local function test_the_help_of_check_names_no_fixed_default()
  local commands = assert(Verb.subcommands)
  local digest, check = Flags.help(assert(commands["digest"]), "cosmic hash"), Flags.help(assert(commands["check"]), "cosmic hash check")
  assert(digest:find("default: sha512", 1, true) ~= nil, digest)
  assert(check:find("default: sha512", 1, true) == nil and check:find("as long as", 1, true) ~= nil, check)
end

--- A key on the command line shows in `ps`: the option that took one names the one that reads a file.
local function test_hmac_points_at_hmac_file(tmp: string)
  local ran = run({ "--hmac", "k", file(tmp, "a", "abc") })
  assert(ran.code == 2 and ran.out == "", ran.out)
  assert(ran.err:find("no such option: --hmac; --hmac-file <path> reads the key from a file", 1, true) ~= nil, ran.err)
end
