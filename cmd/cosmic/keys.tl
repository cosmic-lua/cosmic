--- `cosmic keys` lists, adds and deletes the keys of the person ([`cosmic.agent.keys`]), and serves those of a web page ([`cosmic.factotum.page`]). Like `cosmic json`, it prints no
--- summary, and errors go to standard error as `cosmic: keys: ...`. No message has a secret. Its `spec`
--- (cmd/cosmic/verb_spec.tl) is `bare`.
---
--- Exit codes:
---
--- - 0: ok.
--- - 2: refused command line.
--- - 5: the key is not one, the host has a key already, or the keys cannot be read or changed.
---
--- `serve` writes events until its input ends, and exits with 0 then.

local Auth = require("cosmic.agent.auth")
local ClientStreams = require("cmd.cosmic.client_streams")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Keys = require("cosmic.agent.keys")
local Factotum = require("cosmic.factotum.srv")
local Net = require("cosmic.net")
local Oauth = require("cosmic.oauth")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Terminal = require("cosmic.terminal")
local Verb = require("cmd.cosmic.help.keys")
local Wasm = require("internal.cosmic.wasm")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic keys` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  mut spec: verb_spec.Spec

  --- Where `run` reads and writes; replaced in tests.
  record Io is bare.Io
    --- Reads a line from standard input. Returns nil at the end of input.
    read_line: function(): string?
    --- Returns whether a person types into standard input.
    tty: function(): boolean
    --- Returns the environment variable `name`.
    env: function(name: string): string?
  end
end

--- The longest line that holds a key.
local LINE <const> = 1 << 16

local NAMES <const> = table.concat(Keys.PROVIDERS, ", ") .. ", claude, github, or a host such as api.example.com"

local standard: verb.Io = {
  out = bare.out,
  err = bare.err,
  read_line = function(): string?
    local line, _ = Stream.lines(Stream.from_fd(Fs.stdin.fd), LINE):next()
    return if line is string then line else nil end
  end,
  tty = function(): boolean return Proc.tty(Fs.stdin.fd) end,
  env = Env.get,
}

--- Returns one line of the list for `name`. `state` says where the key is, or "" for none.
local function row(name: string, state: string): string
  return name .. ": " .. (if state == "" then "none" else state end) .. "\n"
end

--- Prints a line for each provider, for the Claude subscription, for GitHub and for each other host that has a key.
local function list(path: string, io: verb.Io, complain: function(string)): integer
  local kept, why = Keys.listed(path)
  if kept == nil then
    complain(tostring(why))
    return bare.undone
  end
  local place = Keys.place(path)
  local named: mut {string: boolean} = {}
  for name, host in pairs(Keys.HOSTS) do
    named[host] = name ~= Keys.GITHUB or kept[host] ~= "header"
  end
  local others: mut {string} = {}
  for host in pairs(kept) do
    if named[host] ~= true then others[#others + 1] = host end
  end
  table.sort(others)
  local function set(variable: string): boolean
    return (io.env(variable) or "") ~= ""
  end
  local text = ""
  local function shown(name: string): string
    local variable, host = Keys.VARIABLES[name]!, Keys.HOSTS[name]!
    -- `cosmic machine` gives its programs the name of a token.
    return row(name, if set(variable) and io.env(variable) ~= "key:" .. host then "set by " .. variable
      elseif kept[host] ~= nil then "kept in " .. place else "" end)
  end
  for _, name in ipairs(Keys.PROVIDERS) do
    text = text .. shown(name)
  end
  text = text .. shown(Keys.CLAUDE)
  text = text .. row(Keys.GITHUB, if set("GITHUB_TOKEN") and io.env("GITHUB_TOKEN") ~= Factotum.GITHUB.value then "set by GITHUB_TOKEN"
    elseif set("GITHUB_APP_CLIENT_ID") then "set by GITHUB_APP_CLIENT_ID"
    elseif kept[Keys.HOSTS[Keys.GITHUB]!] == "oauth" then "signed in, kept in " .. place else "" end)
  for _, host in ipairs(others) do
    text = text .. row(host, "kept in " .. place)
  end
  return bare.written(complain, io.out(text))
end

--- Signs in to GitHub by code, and keeps the sign-in. Uses the GitHub App with client id `given`, or cosmic's own.
local function sign_in(path: string, given: string?, io: verb.Io, complain: function(string)): integer
  local signed, refused = Keys.sign_in(path, function(code: string, url: string)
    io.err("Enter the code " .. code .. " at " .. url .. "\nWaiting until you finish. Press Ctrl-C to cancel.")
  end, given)
  if signed == nil then
    complain("add: " .. tostring(refused) .. "; nothing is kept")
    return bare.undone
  end
  return bare.written(complain, io.out("Signed in, kept in " .. Keys.place(path) .. ". Agents push branches and open pull requests as you, " ..
      "where the App is installed" .. (if given == nil then ": " .. Factotum.GITHUB.install else "." end) ..
      "\nThe agent's sandboxed tools cannot read it.\n"))
end

--- Asks for the key for `name`. At a terminal, OpenRouter also takes the code of a sign-in, which this exchanges for a key.
--- Returns nil and a reason if there is none.
local function asked(name: string, io: verb.Io): string?, string
  if not io.tty() then
    local line = io.read_line()
    if line == nil then return nil, "no key was given" end
    return String.trim(line), ""
  end
  if name ~= "openrouter" then
    local typed = Terminal.secret(if name == Keys.CLAUDE then
      "Run claude setup-token in another terminal. Paste the token that it prints last, which is not shown, then Enter: "
      else "Paste the API key for " .. name .. ", which is not shown, then Enter: " end)
    if typed == nil then return nil, "no key was given" end
    return String.trim(typed), ""
  end
  -- A page runs `cosmic keys serve`, and loads each module over the network.
  local OpenRouterSignIn = require("cosmic.agent.openrouter_sign_in")
  local pkce, why = Oauth.pkce()
  if pkce == nil then return nil, tostring(why) end
  local typed = Terminal.secret("To sign in, open this page and paste the code it gives. Or paste an API key.\n\n  " ..
      OpenRouterSignIn.url(pkce.challenge, "cosmic") .. "\n\nWhat you paste is hidden. Then press Enter: ")
  if typed == nil then return nil, "no key was given" end
  local trimmed = String.trim(typed)
  if trimmed == "" then return trimmed, "" end
  local traded, refused = OpenRouterSignIn.key(trimmed, pkce.verifier, { timeout_ns = Clock.seconds(30) })
  if traded == nil then return nil, tostring(refused) .. "; nothing is kept" end
  return traded, ""
end

--- Asks for and keeps the key for `host`, which the person calls `name`.
local function add(path: string, name: string, host: string, app: string?, io: verb.Io, complain: function(string)): integer
  local kept, why = Keys.listed(path)
  if kept == nil then
    complain("add: " .. tostring(why))
    return bare.undone
  end
  if kept[host] ~= nil then
    complain("add: " .. name .. " has a key already: run cosmic keys delete " .. name .. " first")
    return bare.undone
  end
  if name == Keys.GITHUB then return sign_in(path, app, io, complain) end
  local key, none = asked(name, io)
  if key == nil then
    complain("add: " .. none)
    return bare.undone
  end
  local fault: string?
  if key == "" then
    fault = "no key was given"
  elseif Keys.HOSTS[name] ~= nil then
    fault = Keys.fault(name, key)
  else
    local unfit = require("internal.cosmic.relay_start").secret_problem(key)
    if unfit ~= "" then fault = "it is " .. unfit end
  end
  if fault ~= nil then
    complain("add: " .. fault .. "; nothing is kept")
    return bare.undone
  end
  local added, unadded = Keys.add(path, host, key)
  if added == nil then
    complain("add: " .. tostring(unadded))
    return bare.undone
  end
  return bare.written(complain, io.out("Kept in " .. Keys.place(path) .. ". It is sent only to " .. (if name == Keys.CLAUDE then "anthropic" else name end) ..
      ". The agent's sandboxed tools cannot read it.\n"))
end

--- Serves the keys in the database file `path` to a page, until standard input ends. With `encrypted`, the input begins with the key of the file.
local function serve(path: string, encrypted: boolean): (true) | (nil, Failure)
  local requests = ClientStreams.requests()
  local key: string? = nil
  if encrypted then
    local given, unread = ClientStreams.key(requests, "the keys")
    if given == nil then return nil, unread end
    key = given
  end
  local events = ClientStreams.events()
  local troubles: mut {Failure} = {}
  Poll.run(function()
    local keys, unopened = Factotum.open(path, { key = key })
    if keys == nil then
      troubles[1] = unopened
      return
    end
    local Page = require("cosmic.factotum.page")
    -- Each user of a computer reaches its loopback. That of a page is for this program alone.
    local served, why = Page.serve(requests, events, keys, if Wasm.here then Net.tcp("127.0.0.1", Page.PORT) else nil end)
    if served == nil then troubles[#troubles + 1] = why end
    local closed, unclosed = keys:close()
    if closed == nil then troubles[#troubles + 1] = unclosed end
  end)
  local trouble = troubles[1]
  if trouble ~= nil then return nil, trouble end
  return true
end

--- Runs the command in `read` (from Flags.dispatch), reading and writing through `io` except for `serve`, which has the standard streams, as [`verb.run`] says.
local function run_read(read: verb_spec.Read, io: verb.Io): integer
  local complain = bare.complainer("keys", io.err)
  local refuser = Flags.refuser(Verb, "cosmic keys", complain)
  local command = read.path[1] or "list"
  local words, app = read.line.words, read.line.values["--app"]
  if command == "serve" then
    local file = words[1]
    if file == nil or #words > 1 then
      return refuser("serve: expected the file of the keys alone", command)
    end
    local done, why = serve(file, read.line.set["--encrypted"] == true)
    if done ~= nil then return bare.ok end
    complain("serve: " .. why.message)
    return bare.undone
  end
  local path = Factotum.path(io.env)
  if path == nil then
    complain("HOME is not set")
    return bare.undone
  end
  if command == "list" then
    local word = words[1]
    if word == nil then return list(path, io, complain) end
    -- The word is not in the message: it can be a key.
    local near = Flags.nearest(word, { "add", "delete" })[1]
    return refuser("expected add or delete before a name, as in `cosmic keys " .. (near or "add") .. " openai`")
  end
  local name = words[1]
  -- The words are not in the message: one of them can be a key.
  if name == nil or #words > 1 or (Keys.HOSTS[name] == nil and name:find(".", 1, true) == nil) then
    return refuser(command .. ": expected one of " .. NAMES .. (if command == "add" then "; it prompts for the key" else "" end), command)
  end
  local host = Keys.HOSTS[name]
  if host == nil then
    local whole, unnamed = Factotum.name_of(name)
    if whole == nil then return refuser(command .. ": " .. tostring(unnamed), command) end
    host = whole
  end
  if command == "delete" then
    local gone, why = Keys.delete(path, host)
    if gone == nil then
      complain("delete: " .. tostring(why))
      return bare.undone
    end
    return bare.written(complain, io.out("Deleted.\n"))
  end
  if app ~= nil then
    if name ~= Keys.GITHUB then
      return refuser("add: --app is only for `cosmic keys add github`", command)
    end
    if #app < 8 or #app > 100 or app:find("[^%w.]") ~= nil then
      return refuser("add: --app takes the client id of a GitHub App, such as Iv23li... " ..
          "(one of yours from https://github.com/settings/apps, with device flow enabled and write access to Contents and Pull requests)", command)
    end
  end
  return add(path, name, host, app, io, complain)
end

--- Runs the line `argv`, with `keys` at slot 1, and returns the exit code. `io` is where it reads and writes, or nil for the
--- process's own.
function verb.run(argv: {string}, io?: verb.Io): integer
  local to = io or standard
  return verb_spec.run("keys", Verb, argv, function(read: verb_spec.Read): integer
    return run_read(read, to)
  end, function(text: string) local _, _ = to.out(text) end, to.err)
end

--- The `keys` verb as [`cmd/cosmic/verb_list.tl`] lists it. It reads no tree, so it is never stale-checked.
verb.spec = {
  name = "keys", bare = true,
  parsed = function(read: verb_spec.Read): integer
    Auth.hide_secrets()
    return run_read(read, standard)
  end,
  exits = "`keys` prints the list or what it did, and nothing after. It exits 0 on success, 2 when it refuses its command line, and 5 when " ..
    "a key is not valid or is there already, or the keys cannot be read or changed. `keys serve` prints events until its input ends, and exits 0 then.",
  passthrough = "it prints a list or one line, so its exit status is the verdict (cmd/cosmic/keys_test.tl)",
  guide = "more quick tools",
  tests = { "cmd.cosmic.keys_test", "cmd.cosmic.machine_keys_tool_test" },
}

return verb
