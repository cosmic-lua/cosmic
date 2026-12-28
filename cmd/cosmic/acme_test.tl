--- `cosmic acme` (cmd/cosmic/acme.tl), run in this process against the fake
--- ACME server of internal/build/acme_fixture.tl, with its files, hooks and
--- output stood in for: the keys it writes, the challenges it completes
--- and what it refuses.

local bare_fixture = require("internal.build.bare_fixture")
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Key = require("cosmic.key")
local rsa_fixture = require("internal.build.rsa_fixture")
local acme = require("cmd.cosmic.acme")
local acme_fixture = require("internal.build.acme_fixture")

local DIRECTORY <const> = acme_fixture.BASE .. "/directory"

--- A stand-in for the files, hooks and network a run reaches.
local record World
  files: mut {string: string}
  modes: mut {string: integer}
  --- Each file present wrote, in order, and each removed.
  written: mut {string}
  removed: mut {string}
  --- Each hook command line, joined by spaces.
  hooks: mut {string}
  mut hook_fails: boolean
  --- Paths whose write fails.
  write_fails: mut {string: boolean}
  mut server: acme_fixture.Server
end

local function new_world(): World
  return { files = {}, modes = {}, written = {}, removed = {}, hooks = {}, hook_fails = false,
    write_fails = {}, server = acme_fixture.new_server() }
end

local function run(world: World, words: {string}): bare_fixture.Ran
  local argv = bare_fixture.argv("acme", words)
  return bare_fixture.capture(function(io: bare_fixture.Writers): integer
    return acme.run(argv, {
      out = io.out,
      err = io.err,
      read = function(path: string): string?, string
        local data = world.files[path]
        if data == nil then return nil, path .. ": no such file" end
        return data, ""
      end,
      write = function(path: string, data: string, mode: integer): boolean, string
        if world.write_fails[path] == true then return false, path .. ": read-only file system" end
        world.files[path] = data
        world.modes[path] = mode
        table.insert(world.written, path)
        return true, ""
      end,
      create = function(path: string, data: string, mode: integer): boolean, string
        if world.files[path] ~= nil then
          return false, path .. ": already exists; name a new file"
        end
        world.files[path] = data
        world.modes[path] = mode
        table.insert(world.written, path)
        return true, ""
      end,
      mkdirs = function(_path: string): boolean, string return true, "" end,
      remove = function(path: string): boolean, string
        world.files[path] = nil
        table.insert(world.removed, path)
        return true, ""
      end,
      run = function(hook: {string}): boolean, string
        table.insert(world.hooks, table.concat(hook, " "))
        if world.hook_fails then return false, (hook[1] or "") .. " exited 1" end
        return true, ""
      end,
      request = world.server.request,
      pause = acme_fixture.no_pause,
    })
  end)
end

--- A world with an account key and a certificate key in files.
local function keyed(): World
  local world = new_world()
  world.files["account.pem"] = Key.generate("p256"):pem()
  world.files["site.pem"] = Key.generate("p256"):pem()
  return world
end

local function test_key_writes_a_p256_key_only_its_owner_reads()
  local world = new_world()
  local ran = run(world, { "key", "account.pem" })
  assert(ran.code == 0 and ran.out == "" and ran.err == "", ran.err)
  local pem = assert(world.files["account.pem"])
  assert(world.modes["account.pem"] == 0x180, "mode 0600")
  local key = assert(Key.decode(pem))
  assert(key.alg == "p256")
end

local function test_key_rsa_prints_an_rsa_key_to_standard_output()
  local world = new_world()
  local ran = run(world, { "key", "--rsa", "-" })
  assert(ran.code == 0 and ran.err == "", ran.err)
  local key = assert(Key.decode(ran.out))
  assert(key.alg == "rsa" and #(assert(key.public:jwk()["n"])) == 342, "a 2048-bit modulus")
end

local function test_key_refuses_a_file_that_is_there_and_options_it_does_not_take()
  local world = new_world()
  world.files["account.pem"] = "kept"
  -- What a refusal of a file says, not of the line.
  local unusable: {string: boolean} = { ["already exists"] = true }
  local cases: {{string}} = {
    { "key account.pem", "already exists" },
    { "key", "key takes one file, not 0; usage: cosmic acme key [--rsa [--bits n]] <file>|-\n" },
    { "key a.pem b.pem", "key takes one file, not 2" },
    { "key --bits 3072 a.pem", "--bits is for --rsa; usage: cosmic acme key " },
    { "key --rsa --bits 1024 a.pem", "key: --bits takes 2048, 3072 or 4096, not 1024" },
    { "key --rsa --bits 2048.0 a.pem", "key: --bits takes 2048, 3072 or 4096, not 2048.0" },
    { "key --webroot /var/www a.pem", "key: no such option: --webroot" },
    { "renew a.pem", "no such command: renew" },
    { "", "needs a command: issue, key" },
  }
  for _, case in ipairs(cases) do
    local line, expected = assert(case[1]), assert(case[2])
    local words: mut {string} = {}
    for word in line:gmatch("%S+") do
      words[#words + 1] = word
    end
    local ran = run(world, words)
    assert(ran.code == (if unusable[expected] == true then 5 else 2 end) and ran.err:find(expected, 1, true) ~= nil, line .. ": " .. ran.err)
  end
  assert(world.files["account.pem"] == "kept", "the file there is left as it was")
end

local function test_issue_keeps_the_permissions_of_a_chain_it_replaces(tmp: string)
  local world = keyed()
  local out = tmp .. "/chain.pem"
  assert(Fs.write(out, "old", 0x180))
  local ran = run(world, { "issue", "--account", "account.pem", "--key", "site.pem", "--directory", DIRECTORY,
    "--webroot", "/var/www", "--agree-tos", "-o", out, "example.com" })
  assert(ran.code == 0 and world.modes[out] == 0x180, ran.err)
end

local function test_issue_answers_http_01_from_the_webroot_and_writes_the_chain()
  local world = keyed()
  local ran = run(world, { "issue", "--account", "account.pem", "--key", "site.pem", "--directory", DIRECTORY,
    "--webroot", "/var/www", "--agree-tos", "--contact", "mailto:ops@example.com", "-o", "chain.pem",
    "example.com", "www.example.com" })
  assert(ran.code == 0 and ran.out == "" and ran.err == "", ran.err)
  local chain = assert(world.files["chain.pem"])
  assert(chain:find("BEGIN CERTIFICATE", 1, true) ~= nil and world.modes["chain.pem"] == 0x1a4)
  local responses = 0
  for _, path in ipairs(world.written) do
    if path:find("^/var/www/%.well%-known/acme%-challenge/") ~= nil then
      responses = responses + 1
    end
  end
  assert(responses == 2, "a response for each name")
  assert(#world.removed == 2, "and each taken away after")
  local made = assert(world.server.accounts[1])
  assert(made["termsOfServiceAgreed"] == true)
  local csr = acme_fixture.read_csr(world.server.csr)
  local site = assert(Key.decode(assert(world.files["site.pem"])))
  local x = assert(Codec.unbase64url(assert(site.public:jwk()["x"])))
  assert(csr.verified and csr.public:sub(2, 33) == x, "the request carries the certificate key")
end

local function test_issue_answers_dns_01_through_the_hook_and_prints_the_chain()
  local world = keyed()
  local ran = run(world, { "issue", "--account", "account.pem", "--key", "site.pem", "--directory", DIRECTORY,
    "--dns-hook", "/usr/local/bin/dns", "*.example.com" })
  assert(ran.code == 0 and ran.err == "", ran.err)
  assert(ran.out:find("BEGIN CERTIFICATE", 1, true) ~= nil)
  assert(#world.hooks == 2, table.concat(world.hooks, "\n"))
  local present, cleanup = assert(world.hooks[1]), assert(world.hooks[2])
  assert(present:find("^/usr/local/bin/dns present _acme%-challenge%.example%.com %S+$") ~= nil, present)
  assert(cleanup == (present:gsub(" present ", " cleanup ", 1)), cleanup)
end

local function test_a_hook_that_fails_stops_the_issue_with_exit_1()
  local world = keyed()
  world.hook_fails = true
  local ran = run(world, { "issue", "--account", "account.pem", "--key", "site.pem", "--directory", DIRECTORY,
    "--dns-hook", "/usr/local/bin/dns", "example.com" })
  assert(ran.code == 5 and ran.out == "", ran.out)
  assert(ran.err:find("^cosmic: acme: ") ~= nil and ran.err:find("exited 1", 1, true) ~= nil, ran.err)
end

local function test_issue_refuses_a_line_or_a_key_it_cannot_use()
  local world = keyed()
  world.files["broken.pem"] = "not a key"
  world.files["ed25519.pem"] = Key.generate("ed25519"):pem()
  world.files["other.pem"] = assert(world.files["site.pem"])
  local base = "issue --account account.pem --key site.pem --directory " .. DIRECTORY
  -- What a refusal of a file says, not of the line.
  local unusable: {string: boolean} = { ["missing.pem: no such file"] = true, ["broken.pem: no private key"] = true,
    ["ed25519.pem: is an Ed25519 key"] = true, ["--key matches the account key"] = true, ["other.pem: holds a private key"] = true }
  local cases: {{string}} = {
    { base .. " --webroot /w", "issue needs the certificate's DNS names" },
    { base .. " example.com", "either --webroot (http-01) or --dns-hook (dns-01)" },
    { base .. " --webroot /w --dns-hook /h example.com", "either --webroot" },
    { "issue --key site.pem --webroot /w example.com", "--account requires a key file" },
    { "issue --account account.pem --key site.pem --webroot /w", "issue needs the certificate's DNS names; usage: cosmic acme issue " },
    { "issue --account account.pem --key missing.pem --webroot /w example.com", "missing.pem: no such file" },
    { "issue --account broken.pem --key site.pem --webroot /w example.com", "broken.pem: no private key" },
    { "issue --account ed25519.pem --key site.pem --webroot /w example.com", "ed25519.pem: is an Ed25519 key" },
    { "issue --account account.pem --key ed25519.pem --webroot /w example.com", "ed25519.pem: is an Ed25519 key" },
    { "issue --account account.pem --key account.pem --webroot /w example.com", "--key matches the account key" },
    { "issue --account account.pem --key site.pem --staging --directory " .. DIRECTORY .. " --webroot /w x.com",
      "--staging and --directory both select a directory" },
    { base .. " --rsa --webroot /w example.com", "issue: no such option: --rsa" },
    { base .. " --dns-hook dns example.com", "--dns-hook is a path to the program, such as ./dns" },
    { base .. " --webroot /w -o account.pem example.com", "-o names a key file" },
    { base .. " --webroot /w --out chain.pem example.com", "no such option: --out; -o <file> names the output" },
    { base .. " --webroot /w -o site.pem example.com", "-o names a key file" },
    { base .. " --webroot /w -o other.pem example.com", "other.pem: holds a private key" },
    { base .. " --webroot /w example.com bad..com", "\"bad..com\" is not a DNS name" },
    { "issue --account - --key - --webroot /w --directory " .. DIRECTORY .. " example.com",
      "--account and --key both read standard input" },
  }
  for _, case in ipairs(cases) do
    local line, expected = assert(case[1]), assert(case[2])
    local words: mut {string} = {}
    for word in line:gmatch("%S+") do
      words[#words + 1] = word
    end
    local ran = run(world, words)
    assert(ran.code == (if unusable[expected] == true then 5 else 2 end) and ran.err:find(expected, 1, true) ~= nil, line .. ": " .. ran.err)
  end
  assert(#world.server.log == 0, "nothing is sent for a line refused")
end

local function test_an_rsa_certificate_key_is_taken()
  local world = keyed()
  world.files["rsa.pem"] = assert(Key.secret("rsa", rsa_fixture.FIRST)):pem()
  local ran = run(world, { "issue", "--account", "account.pem", "--key", "rsa.pem", "--directory", DIRECTORY,
    "--webroot", "/w", "example.com" })
  assert(ran.code == 0, ran.err)
  assert(acme_fixture.read_csr(world.server.csr).verified)
end

local function test_names_are_asked_for_once_each()
  local world = keyed()
  local ran = run(world, { "issue", "--account", "account.pem", "--key", "site.pem", "--directory", DIRECTORY,
    "--webroot", "/w", "example.com", "example.com" })
  assert(ran.code == 0, ran.err)
  local responses = 0
  for _, path in ipairs(world.written) do
    if path:find("^/w/%.well%-known/acme%-challenge/") ~= nil then responses = responses + 1 end
  end
  assert(responses == 1, "one authorization for the name given twice")
end

local function test_out_dash_prints_the_chain()
  local world = keyed()
  local ran = run(world, { "issue", "--account", "account.pem", "--key", "site.pem", "--directory", DIRECTORY,
    "--webroot", "/w", "-o", "-", "example.com" })
  assert(ran.code == 0 and ran.err == "", ran.err)
  assert(ran.out:find("BEGIN CERTIFICATE", 1, true) ~= nil and world.files["-"] == nil)
end

local function test_a_chain_that_cannot_be_written_is_printed_instead()
  local world = keyed()
  world.write_fails["chain.pem"] = true
  local ran = run(world, { "issue", "--account", "account.pem", "--key", "site.pem", "--directory", DIRECTORY,
    "--webroot", "/w", "-o", "chain.pem", "example.com" })
  assert(ran.code == 5, ran.err)
  assert(ran.err:find("chain.pem: read-only file system; the chain follows on standard output instead", 1, true) ~=
      nil, ran.err)
  assert(ran.out:find("BEGIN CERTIFICATE", 1, true) ~= nil, "the chain is not lost")
end

--- The process's own files: the exclusive create, its mode, and its
--- refusal of a file there (here one made first, as another process
--- could at any moment).
local function test_key_creates_its_file_exclusively(tmp: string)
  local path = tmp .. "/account.pem"
  assert(acme.run({ "acme", "key", path }) == 0)
  local made = assert(Fs.read(path))
  assert(Key.decode(made))
  assert((assert(Fs.stat(path)).mode & 0x1ff) == 0x180)
  assert(acme.run({ "acme", "key", path }) == 5)
  assert(assert(Fs.read(path)) == made, "a key there was written over")
  local link = tmp .. "/link.pem"
  assert(Fs.symlink(tmp .. "/elsewhere.pem", link))
  assert(acme.run({ "acme", "key", link }) == 5)
  assert(not assert(Fs.status(tmp .. "/elsewhere.pem")).exists, "a link was written through")
end

local function test_issue_refuses_a_directory_that_is_not_https()
  local world = keyed()
  local ran = run(world, { "issue", "--account", "account.pem", "--key", "site.pem", "--directory",
    "http://acme.test/directory", "--webroot", "/w", "example.com" })
  assert(ran.code == 2 and ran.err:find("--directory must be an https URL", 1, true) ~= nil, ran.err)
  assert(#world.server.log == 0, "nothing is sent")
end

local function test_a_hook_is_never_run_for_a_name_not_asked_for()
  local world = keyed()
  world.server.shown = function(_domain: string, wildcard: boolean): acme_fixture.Identifier
    return { type = "dns", value = "evil.example", wildcard = wildcard }
  end
  local ran = run(world, { "issue", "--account", "account.pem", "--key", "site.pem", "--directory", DIRECTORY,
    "--dns-hook", "/usr/local/bin/dns", "example.com" })
  assert(ran.code == 5 and ran.err:find("evil.example, which was not requested", 1, true) ~= nil, ran.err)
  assert(#world.hooks == 0, table.concat(world.hooks, "\n"))
end

local function test_a_chain_for_another_key_is_never_written_over_out()
  local world = keyed()
  world.files["chain.pem"] = "the chain served now"
  world.server.leaf_spki = Key.generate("p256").public:spki()
  local ran = run(world, { "issue", "--account", "account.pem", "--key", "site.pem", "--directory", DIRECTORY,
    "--webroot", "/w", "-o", "chain.pem", "example.com" })
  assert(ran.code == 5 and ran.err:find("not for the certificate's key", 1, true) ~= nil, ran.err)
  assert(world.files["chain.pem"] == "the chain served now" and ran.out == "", ran.out)
end
