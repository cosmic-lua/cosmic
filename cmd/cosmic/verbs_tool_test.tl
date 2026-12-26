--- Every verb [`cmd.cosmic.cli`] names, held to the same command-line contract:
--- an option it does not know and an argument it does not take are
--- refused with exit 2, and every exit -- a pass, a failure, a refused
--- command line -- says how it went (cmd/cosmic/verbs_fixture.tl's `expect`).
--- The verbs come from
--- [`Cli.order`], so a new verb is held to this the moment it is listed.
---
--- Its cases start this program, so it declares `tool`; those that read
--- its store beyond their module's closure (help, docs, and the verbs'
--- cases run in this process) are in cmd/cosmic/verbs_store_test.tl, and
--- cmd/cosmic/verbs_test.tl holds what needs neither, every verb classified
--- among it, over the tables all read ([`cmd.cosmic.verb_cases`]). One case
--- here starts nothing -- each verb refusing in this process what it
--- does not take -- but shares its helpers with the started verbs'
--- case, so it stays with it.

local Cli = require("cmd.cosmic.cli")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local verb_cases = require("cmd.cosmic.verb_cases")
local verbs_fixture = require("cmd.cosmic.verbs_fixture")

--- The tool itself, the CA bundle a file run reads, and what bin/zig reads
--- to find or fetch zig.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "internal/build", letters = "r" }, { path = "o/bin", letters = "rx" }, { path = "vendor/cacert/certdata.txt", letters = "r" } },
  env = { "ALL_PROXY", "COSMIC_BOOTSTRAP", "COSMIC_BOOTSTRAP_ATTEMPTS", "COSMIC_BOOTSTRAP_VERIFY",
    "COSMIC_ZIG", "COSMIC_ZIG_CACHE", "COSMIC_ZIG_GLOBAL_CACHE", "CURL_CA_BUNDLE", "HTTPS_PROXY",
    "HTTP_PROXY", "NO_PROXY", "SSL_CERT_DIR", "SSL_CERT_FILE", "all_proxy", "http_proxy",
    "https_proxy", "no_proxy" },
}

local passthrough = verb_cases.passthrough
local surplus = verb_cases.surplus

--- The vendored bundle, which `pack` reads with no network; the
--- tree's root is where a test module loads.
local bundle = assert(Fs.absolute("vendor/cacert/certdata.txt"))

local cases = verb_cases.cases(bundle)

--- Asserts each verb whose cases start this program passes and fails its case,
--- each run saying how it went.
local function says_how_it_went(tmp: string)
  local tree = verbs_fixture.write_tree(tmp)
  local _ = verbs_fixture.expect(tree, "build", { "build" }, 0)
  for _, verb in ipairs(Cli.order) do
    local case = cases[verb]
    if case ~= nil and verbs_fixture.started(verb) then
      local _ = verbs_fixture.expect(tree, verb, case.pass, 0)
      local fail = case.fail
      if fail is {string} then -- checked: is_on_record
        local fail_in = case.fail_in
        local dir = if fail_in ~= nil then tmp .. "/" .. fail_in else tree end
        local _ = verbs_fixture.expect(dir, verb, fail, case.fail_code or 1)
      end
    end
  end
end

local function refuses_what_it_does_not_take(tmp: string, which: function(string): boolean)
  local tree = verbs_fixture.write_tree(tmp)
  for _, verb in ipairs(Cli.order) do
    if passthrough[verb] == nil and which(verb) then
      local result = verbs_fixture.expect(tree, verb, { verb, "--no-such-flag" }, 2)
      local err = result.stderr
      assert(err:find("--no-such-flag", 1, true), err)
      local extra = surplus[verb]
      if extra is {string} then -- checked: is_on_record
        local _ = verbs_fixture.expect(tree, verb, extra, 2)
      end
    end
  end
end

local function test_every_verb_refuses_what_it_does_not_take(tmp: string)
  refuses_what_it_does_not_take(tmp, verbs_fixture.in_process)
end

local function test_every_started_verb_refuses_what_it_does_not_take(tmp: string)
  refuses_what_it_does_not_take(tmp, verbs_fixture.started)
end

local function test_every_started_verb_says_how_it_went(tmp: string)
  says_how_it_went(tmp)
end

local function test_each_selector_must_match(tmp: string)
  local tree = verbs_fixture.write_tree(tmp)
  local result = verbs_fixture.run(tree, { "test", "good", "nothing_here" })
  local err = result.stderr
  assert(result.code == 1, err)
  assert(err:find("no test module matches: nothing_here", 1, true), err)
  assert(not err:find("good", 1, true), err)
end

local function test_a_timeout_that_would_wrap_is_refused(tmp: string)
  local tree = verbs_fixture.write_tree(tmp)
  local result = verbs_fixture.expect(tree, "test", { "test", "--timeout", "99999999999999999", "good" }, 2)
  local err = result.stderr
  assert(err:find("--timeout must be at most", 1, true), err)
end

local function test_a_file_run_refuses_an_exit_status_out_of_range(tmp: string)
  assert(Fs.write(tmp .. "/far.tl", "return function(): integer\n  return 300\nend\n"))
  local result = verbs_fixture.run(tmp, { "far.tl" })
  assert(result.code == 2, result.stderr)
  assert(result.stderr == "cosmic: far.tl returned 300, not an exit status 0-255\n",
    result.stderr)
end

--- Text naming a whole number is that number, as `cosmic_tostatus`
--- reads what a built program returns (internal/build/exit_status_test.tl).
local function test_a_file_run_that_returns_numeric_text_exits_with_it(tmp: string)
  assert(Fs.write(tmp .. "/text.tl", "return function(): string\n  return \"3\"\nend\n"))
  local result = verbs_fixture.run(tmp, { "text.tl" })
  assert(result.code == 3, tostring(result.code) .. ": " .. tostring(result.stderr))
  assert(result.stderr == "", result.stderr)
  assert(verbs_fixture.run(tmp, { "-e", "return ' 0x4 '" }).code == 4)
end

--- A directory's own `init.tl` is the module named for the directory,
--- as the build names it, not `<dir>.init`.
local function test_a_file_run_of_an_init_is_its_directory(tmp: string)
  assert(Fs.mkdirs(tmp .. "/lib"))
  assert(Fs.write(tmp .. "/lib/init.tl", "return function(): integer\n  return 3\nend\n"))
  local result = verbs_fixture.run(tmp, { "lib/init.tl" })
  assert(result.code == 3, result.stderr)
end

--- A removed verb is refused with the form that does its work now, unless a file has its name; a
--- directory of its name is not one.
local function test_a_removed_verb_names_the_new_form(tmp: string)
  local refresh = verbs_fixture.expect(tmp, "refresh", { "refresh", "cacert", "-o", "copy" }, 2).stderr
  assert(refresh:find("cosmic refresh was removed: `cosmic pack [<file>] -o <copy> --refresh all`", 1, true) ~= nil, refresh)
  local db = verbs_fixture.expect(tmp, "db", { "db" }, 2).stderr
  assert(db:find("cosmic db was removed: ", 1, true) ~= nil and db:find("`cosmic cache`", 1, true) ~= nil, db)
  assert(Fs.mkdirs(tmp .. "/tailnet"))
  local tailnet = verbs_fixture.expect(tmp, "tailnet", { "tailnet", "proxy" }, 2).stderr
  assert(tailnet:find("cosmic tailnet was removed: `cosmic tailscale proxy`", 1, true) ~= nil, tailnet)
  -- And that form reaches the proxy, which refuses the word before it joins anything.
  local proxy = verbs_fixture.expect(tmp, "tailscale", { "tailscale", "proxy", "extra" }, 2).stderr
  assert(proxy:find("proxy takes no words", 1, true) ~= nil and
      proxy:find("usage: cosmic tailscale proxy", 1, true) ~= nil, proxy)
end

--- `run`, `eval` and `version` are pages of `cosmic help` and no words of the command line: each is refused with what
--- runs its page's command.
local function test_run_eval_and_version_are_refused_with_what_replaced_them(tmp: string)
  local spelled = { run = "`cosmic <file.tl> [args]`", eval = "`cosmic -e '<chunk>' [args]`", version = "`cosmic --version`" }
  for word, now in pairs(spelled) do
    for _, words in ipairs({ { word, "x.tl" }, { word, "--help" }, { word } }) do
      local said = verbs_fixture.expect(tmp, word, words, 2).stderr
      assert(said:find("cosmic " .. word .. " was removed: ", 1, true) ~= nil and said:find(now, 1, true) ~= nil, said)
    end
    local _ = verbs_fixture.expect(tmp, "help", { "help", word }, 0)
  end
end

--- A word another tool names a job by is refused with the verb that does it, where a directory has the name too, and
--- `help` of it says the same; a file of the name is run as a file is.
local function test_a_word_of_another_tool_names_the_verb(tmp: string)
  local wanted <const>: {string: string} = { fmt = "`cosmic fix`", bench = "`cosmic test --bench`", uuid = "`cosmic rand uuid`",
    lint = "`cosmic check`", ["-v"] = "`cosmic --version`", ["--check"] = "`cosmic check`" }
  for word, verb in pairs(wanted) do
    local said = verbs_fixture.expect(tmp, word, { word }, 2).stderr
    assert(said:find("cosmic: no such [%l]+: " .. word:gsub("%-", "%%-") .. "; ") ~= nil and said:find(verb, 1, true) ~= nil, said)
  end
  local helped = verbs_fixture.expect(tmp, "help", { "help", "fmt" }, 2).stderr
  assert(helped:find("`cosmic fix`", 1, true) ~= nil, helped)
  assert(Fs.mkdirs(tmp .. "/bench"))
  local named = verbs_fixture.expect(tmp, "bench", { "bench" }, 2).stderr
  assert(named:find("`cosmic test --bench`", 1, true) ~= nil, named)
  assert(Fs.write(tmp .. "/lint", ""))
  assert(verbs_fixture.run(tmp, { "lint" }).stderr:find("`cosmic check`", 1, true) == nil, "a file named lint is the file")
end

--- `fix --check` and `--standalone --check` are refused with the verb that took their place.
local function test_the_old_forms_of_check_name_it(tmp: string)
  for _, words in ipairs({ { "fix", "--check", "." }, { "--standalone", "--check", "x.tl" } }) do
    local said = verbs_fixture.expect(tmp, words[1]!, words, 2).stderr
    assert(said:find("`cosmic check", 1, true) ~= nil, said)
    assert(said:find("check --standalone was removed", 1, true) == nil, said)
  end
end
