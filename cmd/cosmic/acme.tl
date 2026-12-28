--- `cosmic acme` requests a certificate from an ACME certificate authority such as Let's Encrypt from the command
--- line. [`cosmic.acme`] runs the protocol. This module reads the command line, the key files and the challenge
--- inputs, and writes the result.
---
--- `cosmic acme key [--rsa] [--bits N] <file|->` writes a new private key as PEM: P-256 by default, or RSA of 2048,
--- 3072 or 4096 bits. The file gets mode 0600. Existing files are refused, because overwriting a key loses an account
--- or a certificate.
---
--- `cosmic acme issue --account <file> --key <file> (--webroot <dir> | --dns-hook <program>) [options] <name>...`
--- requests a certificate for the given names. Once the leaf certifies `--key` for those exact names, it prints the
--- chain as PEM or writes it to `-o` (`-` for standard output). It overwrites `-o` for renewals, unless `-o` is a key
--- file or holds a private key. If the write fails, it prints the already-issued chain instead. Each key file is
--- P-256 or RSA PEM, as `key` or OpenSSL writes it ([`Key.decode`]). The first issue creates the account, and later
--- issues find it by its key. `--agree-tos` accepts the server's terms, and `--contact` gives a `mailto:` URL.
---
--- `--webroot <dir>` completes http-01. It writes the response to `<dir>/.well-known/acme-challenge/<token>`, which
--- the web server for each name serves on port 80, and removes the file after. `--dns-hook
--- <program>` completes dns-01, the only challenge a wildcard takes: the
--- program runs as `<program> present <record> <value>` before the check and `<program> cleanup <record> <value>`
--- after, with its output on standard error. It puts the TXT record `<record>` with the value `<value>` in the zone,
--- and exits 0 only once the zone's servers serve it. The program is a path (`./hook`) and is not searched for. If
--- `present` fails, issuance stops and `cleanup` does not run.
---
--- The response file and its directories inherit the process's umask. A umask of 077 hides them from a web server
--- running as another user.
---
--- The default directory is Let's Encrypt production. `--staging` uses Let's Encrypt staging (untrusted certificates,
--- higher limits), and `--directory <url>` uses another https URL. Every URL the server returns must also use https,
--- and redirects are not followed.
---
--- Like `cosmic json`, it prints no summary. Exit codes: 0 on success, 2 on invalid arguments, and 5 when the server
--- or a challenge refuses issuance, or a request, key file or write fails. Errors go to standard error as
--- `cosmic: acme: ...`. Its `spec` (cmd/cosmic/verb_spec.tl) is `bare`.

local Failure = require("cosmic.failure")
local Acme = require("cosmic.acme")
local Child = require("cosmic.child")
local Verb = require("cmd.cosmic.help.acme")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Key = require("cosmic.key")
local sys = require("cosmic.sys")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic acme` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec
  --- Where `run` reads, writes and sends requests; replaced in tests.
  record Io is bare.Io
    --- Reads a file whole: [`Fs.read`].
    read: function(path: string): string?, string
    --- Writes a file whole with a mode: [`Fs.write`].
    write: function(path: string, data: string, mode: integer): boolean, string
    --- Writes a new file whole with a mode. Refuses an existing file (O_EXCL) with the error `<path>` ..
    --- [`THERE_ALREADY`].
    create: function(path: string, data: string, mode: integer): boolean, string
    --- Makes a directory and those above it: [`Fs.mkdirs`].
    mkdirs: function(path: string): boolean, string
    --- Removes a file: [`Fs.remove`].
    remove: function(path: string): boolean, string
    --- Runs a hook command with its output on standard error. Returns true, or false and why it did not exit 0.
    run: function(argv: {string}): boolean, string
    --- Sends a request to the ACME server: [`Http.request`].
    request: Acme.Request
    --- Pauses between polls for `ns` nanoseconds. Uses [`Clock.sleep`] when nil.
    pause?: function(ns: integer): (true) | (nil, Failure)
  end
end

--- Mode 0600: a key file only its owner reads.
local OWNER_ONLY <const> = 0x180
--- Mode 0644: a certificate chain anyone reads, where it replaces no file.
local READABLE <const> = 0x1a4

local function default_run(argv: {string}): boolean, string
  local result, why = Child.run(argv, { timeout_ns = Child.FOREVER, stdout = 2 })
  if result == nil then return false, tostring(why) end
  if not result.ok then
    local how = if result.code ~= nil then "exited " .. tostring(result.code)
      else "was ended by signal " .. tostring(result.signal or 0) end
    return false, (argv[1] or "") .. " " .. how
  end
  return true, ""
end

--- Error suffix when a key file already exists.
local THERE_ALREADY <const> = ": already exists; overwriting a key loses it, so name a new file"

--- Writes `data` to the new file `path` with `mode` through a temporary file and a link. A file or link created at
--- `path` is never written through, and a crash leaves no partial key.
local function create(path: string, data: string, mode: integer): boolean, string
  local wrote, why = Fs.write_new(path, data, mode)
  if wrote == nil then
    return false, path .. (if why.errno == sys.EEXIST then THERE_ALREADY else ": " .. tostring(why) end)
  end
  return true, ""
end

local standard: verb.Io = {
  out = bare.out,
  err = bare.err,
  read = function(path: string): string?, string
    local text, why = Flags.read(path)
    if text == nil then return nil, tostring(why) end
    return text, ""
  end,
  write = function(path: string, data: string, mode: integer): boolean, string
    local wrote, written_why = Fs.write(path, data, mode)
    if not wrote then return false, tostring(written_why) end
    return true, ""
  end,
  create = create,
  mkdirs = function(path: string): boolean, string
    local made, why = Fs.mkdirs(path)
    if not made then return false, tostring(why) end
    return true, ""
  end,
  remove = function(path: string): boolean, string
    local removed, why = Fs.remove(path)
    if not removed then return false, tostring(why) end
    return true, ""
  end,
  run = default_run,
  request = Http.request,
}

--- `cosmic acme key`: writes a new key to the given file, or "-" for standard output.
local function make_key(to: verb.Io, complain: function(line: string), parsed: Flags.Parsed): integer
  local refuse = Flags.refuser(Verb, "cosmic acme", complain)
  if #parsed.words ~= 1 then
    return refuse(("key takes one file, not %d"):format(#parsed.words), "key")
  end
  local file = assert(parsed.words[1])
  if file == "" then
    return refuse(bare.empty_file, "key")
  end
  local bits_word = parsed.values["--bits"]
  local rsa = parsed.set["--rsa"] == true
  if bits_word ~= nil and not rsa then
    return refuse("--bits is for --rsa", "key")
  end
  -- The option's choices, which Flags.parse holds it to, are whole numbers.
  local bits = assert(math.tointeger(tonumber(bits_word or "2048")), "--bits takes only its choices")
  -- Do not check for an existing file first: the exclusive create refuses one even if created concurrently.
  local key = if rsa then Key.generate("rsa", { bits = bits }) else Key.generate("p256") end
  local pem = key:pem()
  if file == "-" then return bare.written(complain, to.out(pem)) end
  local ok, why = to.create(file, pem, OWNER_ONLY)
  if not ok then
    complain(why)
    return bare.undone
  end
  return bare.ok
end

--- Reads and decodes the key from the file given by option `name` (which is not empty). Returns nil after reporting
--- an error.
local function read_key(to: verb.Io, complain: function(line: string), parsed: Flags.Parsed,
                        name: string): Key.Secret?
  local file = assert(parsed.values[name])
  local text, why = to.read(file)
  if text == nil then
    complain(if file == "-" then name .. ": " .. why else why end)
    return nil
  end
  local key, trouble = Key.decode(text)
  if key == nil then
    complain(Flags.input_name(file) .. ": " .. (trouble.message:gsub("^key: ", "")))
    return nil
  end
  if key.alg == "ed25519" then
    complain(Flags.input_name(file) .. ": is an Ed25519 key, which ACME servers do not accept; make a P-256 or RSA key with `cosmic acme key`")
    return nil
  end
  return key
end

--- `cosmic acme issue`: requests a certificate for the given names and prints or writes its chain.
local function issue(to: verb.Io, complain: function(line: string), parsed: Flags.Parsed): integer
  local refuser = Flags.refuser(Verb, "cosmic acme", complain)
  local function refuse(line: string): integer return refuser(line, "issue") end
  if #parsed.words == 0 then return refuse("issue needs the certificate's DNS names") end
  local webroot, hook = parsed.values["--webroot"], parsed.values["--dns-hook"]
  if (webroot == nil) == (hook == nil) then
    return refuse("issue takes either --webroot (http-01) or --dns-hook (dns-01)")
  end
  if webroot == "" or hook == "" then return refuse(bare.empty_file) end
  if hook ~= nil and hook:find("/", 1, true) == nil then
    return refuse("--dns-hook is a path to the program, such as ./" .. hook .. ", which is not searched for")
  end
  local staging, directory = parsed.set["--staging"] == true, parsed.values["--directory"]
  if staging and directory ~= nil then
    return refuse("--staging and --directory both select a directory; use only one")
  end
  -- The client also refuses non-https URLs, but only when making a request.
  if directory ~= nil and directory:sub(1, 8):lower() ~= "https://" then
    return refuse("--directory must be an https URL")
  end
  local one_read = Flags.one_stdin(parsed.values, { "--account", "--key" })
  if one_read ~= "" then return refuse(one_read) end
  local out = parsed.values["-o"]
  if out == "" then return refuse(bare.empty_file) end
  if out == "-" then out = nil end
  if out ~= nil and (out == parsed.values["--account"] or out == parsed.values["--key"]) then
    return refuse("-o names a key file, which the chain would overwrite")
  end
  if out ~= nil then
    -- Refuses to overwrite an existing file that holds a private key, even under a different path.
    local there, _ = to.read(out)
    if there ~= nil and there:find("PRIVATE KEY-----", 1, true) ~= nil then
      complain(out .. ": holds a private key, which the chain would overwrite")
      return bare.undone
    end
  end
  -- Each name once, and each one a DNS name, before anything is sent.
  local names: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, name in ipairs(parsed.words) do
    if seen[name] ~= true then
      seen[name] = true
      names[#names + 1] = name
    end
  end
  for _, name in ipairs({ "--account", "--key" }) do
    local file = parsed.values[name]
    if file == nil or file == "" then
      return refuse(name .. " requires a key file (create one with `cosmic acme key <file>`)")
    end
  end
  local account_key = read_key(to, complain, parsed, "--account")
  if account_key == nil then return bare.undone end
  local key = read_key(to, complain, parsed, "--key")
  if key == nil then return bare.undone end
  if key.public:spki() == account_key.public:spki() then
    complain("--key matches the account key; use a separate key for the certificate")
    return bare.undone
  end
  local request, invalid = Acme.csr(key, names)
  if request == nil then return refuse((tostring(invalid):gsub("^acme: ", ""))) end
  local client = Acme.client({
    directory = directory or (if staging then Acme.LETS_ENCRYPT_STAGING else Acme.LETS_ENCRYPT end),
    key = account_key,
    request = to.request,
    pause = to.pause,
  })
  local agreed = parsed.set["--agree-tos"] == true
  local made, refusal = client:account({ contact = parsed.all["--contact"], terms_agreed = agreed })
  if made == nil then
    local why = tostring(refusal)
    local listed, _ = client:directory()
    local terms = if listed == nil then nil else listed["terms"] end
    if not agreed and terms ~= nil then
      why = why .. " (--agree-tos accepts the terms at " .. terms .. ")"
    end
    complain((why:gsub("^acme: ", "")))
    return bare.undone
  end
  local present: function(c: Acme.Challenge): (true) | (nil, Failure)
  local cleanup: function(c: Acme.Challenge)
  local challenge: Acme.ChallengeType = "http-01"
  if webroot ~= nil then
    present = function(c: Acme.Challenge): (true) | (nil, Failure)
      local path = webroot .. c.path
      local dir = path:match("^(.*)/[^/]*$") or webroot
      local ok, trouble = to.mkdirs(dir)
      if not ok then return nil, Failure.new(trouble) end
      local written, write_trouble = to.write(path, c.key_authorization, READABLE)
      if not written then return nil, Failure.new(write_trouble) end
      return true
    end
    cleanup = function(c: Acme.Challenge)
      local _, _ = to.remove(webroot .. c.path)
    end
  else
    local program = assert(hook)
    challenge = "dns-01"
    present = function(c: Acme.Challenge): (true) | (nil, Failure)
      local ran, trouble = to.run({ program, "present", c.dns_name, c.dns_value })
      if not ran then return nil, Failure.new(trouble) end
      return true
    end
    cleanup = function(c: Acme.Challenge)
      local _, _ = to.run({ program, "cleanup", c.dns_name, c.dns_value })
    end
  end
  local chain, trouble = client:issue(names, {
    key = key, challenge = challenge, present = present, cleanup = cleanup,
  })
  if chain == nil then
    complain((tostring(trouble):gsub("^acme: ", "")))
    return bare.undone
  end
  if out == nil then return bare.written(complain, to.out(chain)) end
  local ok, write_why = to.write(out, chain, Fs.output_mode(out) or READABLE)
  if not ok then
    -- The certificate is issued, and a server limits how often: print it rather than lose it.
    complain(write_why .. "; the chain follows on standard output instead")
    local _, _ = to.out(chain)
    return bare.undone
  end
  return bare.ok
end

--- Runs the command Flags.dispatch read (`read`), reading and writing through `to`, as [`verb.run`] says.
local function run_read(read: verb_spec.Read, to: verb.Io): integer
  local complain = bare.complainer("acme", to.err)
  local sub = assert(read.path[1], "acme runs a subcommand")
  local parsed = read.line
  if sub == "key" then return make_key(to, complain, parsed) end
  return issue(to, complain, parsed)
end

--- Runs `cosmic acme <key|issue> ...` to create a key or request a certificate. Returns the exit code: 0 on success,
--- 2 on invalid arguments, or 5 when issuance, a file operation, or a write fails. `argv` is the command line with
--- `acme` at slot 1. `io` supplies file and request operations, defaulting to the process's own when nil.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("acme", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end,
    function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `acme` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no tree,
--- so it is never stale-checked.
verb.spec = {
  name = "acme",
  guide = "more quick tools",
  tests = { "cmd.cosmic.acme_test" },
  parsed = function(read: verb_spec.Read): integer return run_read(read, standard) end,
  bare = true,
  exits = "`acme` prints a key or chain when no file is named, and nothing else. It exits 0 on success, 2 on invalid arguments, and 5 when the server or challenge refuses issuance, a request fails, or a file cannot be read, used, or written.",
  passthrough = "its output is data for a pipe, so its exit status is the verdict (cmd/cosmic/acme_test.tl)",
}

return verb
