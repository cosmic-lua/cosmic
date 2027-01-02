--- `cosmic sandbox` runs a program restricted to only what the command line grants (`cosmic help sandbox`), using
--- [`cosmic.sandbox`] policies and [`Child.run`]. This module parses the command line, builds the policy, and reports
--- how the program exited. [`Child.start`] enforces the sandbox.
---
--- THE COMMAND LINE is split by hand rather than passing the whole line to [`Flags.parse`], which would treat options
--- after the program as its own. The first non-option word, or the word after `--`, is the program
--- ([`verb.program_slot`]). Every word after it passes to the program unchanged. [`Flags.parse`] parses the words
--- before the program against the options in [`cmd.cosmic.help.sandbox`], so both `--opt value` and `--opt=value`
--- work and the help lists exactly what is accepted.
---
--- THE POLICY maps each flag to a [`Sandbox.Policy`] field, serializes it as policy JSON, and reads it back with
--- [`PolicyJson.decode`]. That runs every flag through the strict decoder, which reports rejected fields by JSON
--- Pointer. There are no policy files: because a file is external input, support waits on a format that can only
--- narrow what the command line grants.
---
--- A SEALED RUN: `--database`, `--modules` and `--closure` each set the database the program runs on (`database` in
--- [`Sandbox.Policy`]). The program is this binary's core, and the words after it are the main's arguments.
--- `--database` uses a file as-is, or reads standard input for `-` into a file in a per-run directory (leaving the
--- program's own standard input at EOF). `--modules` and `--closure` first seal a database with [`Store.seal`] into a
--- per-run directory that only the program's user can search, and remove it when the run ends. `--modules` seals the
--- named modules (the first is the main; requires are not followed). `--closure` compiles a script in this unsealed
--- process with [`standalone.code`] (as `--standalone` does) and seals it as the main with the closure of its literal
--- requires. The command line is refused (exit 2) if it names two of the three flags, a module not in any store
--- (including a script's require), or `--database -` with nothing piped in. Startup fails (exit 125) if `--database`
--- is missing, a script cannot be read or does not compile, or the seal cannot be written.
---
--- A TERMINAL: for each standard stream of this process that is a terminal, the program runs on its own pty, relayed
--- by [`TermRelay.run`] (cosmic/sandbox/term_relay.tl). Output passes through the filter in
--- cosmic/sandbox/term_filter.tl on its way to the caller's terminal. If stdin is a terminal, it is held in raw mode
--- for the run and restored afterward. A file stream is passed to the program directly and unfiltered, except for
--- three cases that go through a pipe copied by this process ([`HeldRun.run`]): a pipe (on Linux), a file open for
--- appending (`>> log`), and (when `--promise nest` lets the program give up Landlock) a file open for reading or
--- writing alone (`> out.txt`). On macOS, the program's Seatbelt profile grants access to that pty
--- ([`Child.start_on_pty`]).
---
--- THE RELAY: `--connect` starts the network relay of [`Child.start`]. For each connection it allows or refuses, the
--- relay writes a decision line to this process's standard error (`relay_log = "inherit"`). A refusal names the
--- option that would allow the connection. When standard error is a terminal, the relay may not hold it. Instead, the
--- lines go through a pipe to the terminal relay, which shows each on its own line rather than through the program's
--- pty. This process's `https_proxy` is the relay's upstream, which the relay logs once at start. With
--- `--tailnet-node`, the relay hands connections to tailnet nodes to this process, and a node created for the run
--- makes them (cmd/cosmic/sandbox_node.tl). `cosmic sandbox connect HOST PORT`, as the word right after the verb, is
--- the relay's SOCKS5 client ([`internal.build.sandbox_connect`]), which ssh's ProxyCommand runs inside the sandbox.
--- To run a program of that name, put an option or `--` before it.
---
--- Like `cosmic json`, it prints no summary and nothing of its own when the program starts. The one exception is a
--- hint about `--system` on standard error when a program that loads libraries exits 127 without `--system`. Its exit
--- status is the program's:
--- - the program's exit code
--- - 128 plus the signal number when a signal ended it, as a shell reports it
--- - 124 when `--timeout` ended it, or ended the wait for the reader of its output
---
--- Its own exit statuses are:
--- - 2 for a refused command line
--- - 125 for a failed start (with `cosmic: sandbox: <reason>` on standard error: what the policy needs that this host
---   lacks)
--- - 126 for a program that exists and cannot be run
--- - 127 for a program that does not exist

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Verb = require("cmd.cosmic.help.sandbox")
local Flags = require("cosmic.flags")
local type Failure = require("cosmic.failure")
local type TsNode = require("cosmic.tailscale.node")
local type sandbox_node = require("cmd.cosmic.sandbox_node")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Proc = require("cosmic.proc")
local Sandbox = require("cosmic.sandbox")
local PolicyJson = require("cosmic.policy")
local Store = require("cosmic.store")
local Tailscale = require("cosmic.tailscale")
local sys = require("cosmic.sys")
local Defer = require("cosmic.defer")
local Compiled = require("internal.cosmic.compiled")
local Globals = require("internal.cosmic.globals")
local bare = require("internal.build.bare")
local connect_client = require("internal.build.sandbox_connect")
local seconds = require("internal.build.seconds")
local standalone = require("internal.build.standalone")
local HeldRun = require("cosmic.sandbox.held_run")
local StartFiles = require("internal.cosmic.start_files")
local Signal = require("cosmic.signal")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic sandbox` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
  --- Where `run` reports errors and starts programs; tests replace this.
  record Io
    --- Writes one error line, without a trailing newline.
    err: function(line: string)
    --- Runs the program to completion. Defaults to [`Child.run`] when nil. When this run created a directory, `guard`
    --- holds signals, and a signal it catches ends the program.
    run?: function(argv: {string}, opts: Child.Options, guard?: Signal.Guard): Child.Result?, string
    --- Runs the `cosmic sandbox connect` client on the arguments after `connect` and returns its exit status.
    --- Defaults to [`internal.build.sandbox_connect`]'s `run` when nil.
    connect?: function(args: {string}): integer
    --- Joins the tailnet for `--tailnet-node` and runs what it is given with the node. Defaults to
    --- [`sandbox_node.with`] when nil.
    join?: function(opts: sandbox_node.Options): Child.Result?, string
    --- Standard input, for `--database -`; [`bare.stdin`] when nil.
    stdin?: bare.Stdin
    --- Writes the `--explain` text to standard output. Defaults to [`bare.out`] when nil.
    out?: function(text: string): boolean, string
  end
end

--- The exit status of a program ended for running past `--timeout`, as
--- coreutils' `timeout` gives it.
local TIMED_OUT <const> = 124
--- The exit status of a start that failed.
local START_FAILED <const> = 125
--- The exit status of a program that is there and cannot be run.
local NOT_EXECUTABLE <const> = 126
--- The exit status of a program that is not there.
local NOT_FOUND <const> = 127

local spec = Verb.spec or {}

--- Whether a flag of `spec` takes a value, read as [`Flags.parse`] does.
local function takes_value(name: string): boolean
  local entry = spec[name]
  if entry == nil or entry is boolean then return false end
  return entry.value ~= nil
end

--- Returns the slot of the program in `argv` (with the verb at slot 1), or nil if none is present. This is the first
--- non-option word after the options, or the word after `--`. An option that takes a value consumes the next word
--- unless the value is attached (`--grant=x`). [`Flags.parse`] checks the rest. Everything from the program onward
--- belongs to the program.
function verb.program_slot(argv: {string}): integer?
  local slot = 2
  while true do
    local word = argv[slot]
    if word == nil then return nil end
    if word == "--" then
      if argv[slot + 1] ~= nil then return slot + 1 end
      return nil
    elseif word:sub(1, 1) ~= "-" or word == "-" then
      return slot
    elseif not word:find("=", 1, true) and takes_value(word) then
      slot = slot + 1
    end
    slot = slot + 1
  end
end

--- A whole number from `least` to `most` in decimal, or nil.
local function whole(text: string, least: integer, most: integer): integer?
  if not text:match("^%d+$") or #text > 18 then return nil end
  local number = math.tointeger(tonumber(text))
  if number == nil or number < least or number > most then return nil end
  return number
end

--- A limit option in `spec`. The spec's `integer` holds its bounds.
local record Limit
  flag: string
  --- The field of the policy's limits it sets.
  field: string
end

--- The options of `spec` that give a limit.
local limits <const>: {Limit} = {
  { flag = "--open-files", field = "open_files" },
  { flag = "--file-bytes", field = "file_bytes" },
  { flag = "--cpu-seconds", field = "cpu_seconds" },
  { flag = "--processes", field = "processes" },
  { flag = "--tmp-bytes", field = "tmp_bytes" },
  { flag = "--memory-bytes", field = "memory_bytes" },
  { flag = "--cpu-percent", field = "cpu_percent" },
}

--- The fields of a policy's `setup` the flags give.
local record SetupFields
  mut tmp?: boolean
  mut whole?: boolean
  mut set_env?: {string:string}
  mut user?: integer
  mut group?: integer
  mut database?: Sandbox.Database
end

--- The policy JSON fields set by flags. The words of `isolate` and of a grant's `calls` are left to
--- [`PolicyJson.decode`].
local record PolicyFields
  mut grants?: {{string:string}}
  mut isolate?: {string}
  mut limits?: {string:integer}
  mut setup?: SetupFields
end

--- What the line holds besides the policy.
local record Request
  --- The policy the flags give.
  policy: PolicyFields
  --- `--database`'s path as given, or nil.
  mut database?: string
  --- Module names from `--modules` (the first is the main module), or nil.
  mut modules?: {string}
  --- Whether `--closure` was given: the program's first argument is the
  --- script to seal and run.
  closure: boolean
  --- The descriptors to hand the program.
  fds: mut {integer:integer}
  --- The wall-clock limit, in nanoseconds, or nil for none.
  mut timeout_ns?: integer
  --- The directory the program starts in, used as the base for relative grants and programs. Nil uses this process's
  --- directory.
  mut cwd?: string
  --- `--tailnet-node`'s directory as given, or nil.
  mut tailnet_node?: string
  --- The program and its arguments.
  argv: mut {string}
  --- Whether `--explain` was given: print the layers, run nothing.
  explain: boolean
end

--- Returns the policy from `parsed` as policy JSON fields, or nil and an error message.
local function table_of(parsed: Flags.Parsed): PolicyFields?, string
  local policy: PolicyFields = {}
  local function list(name: string): {string}
    return parsed.all[name] or {}
  end
  local grants: mut {{string:string}} = {}
  if parsed.set["--system"] == true then grants[#grants + 1] = { profile = "system" } end
  if parsed.set["--programs"] == true then
    grants[#grants + 1] = { profile = "programs" }
    -- A shell runs a program in a process of its own.
    grants[#grants + 1] = { calls = "fork" }
  end
  for _, text in ipairs(list("--grant")) do
    local given = Sandbox.split_grant(text)
    local wrong = given.letters:match("[^rwxcu]")
    if wrong ~= nil then
      return nil, "--grant " .. bare.shown(text) .. ": `" .. wrong .. "` is not a grant letter: use r, w, x, c or u"
    end
    grants[#grants + 1] = { path = given.path, letters = given.letters }
  end
  for _, text in ipairs(list("--cap")) do
    local given = Sandbox.split_grant(text)
    if given.letters:match("^[rx]+$") == nil then
      return nil, "--cap " .. bare.shown(text) .. ": a cap leaves r or rx"
    end
    grants[#grants + 1] = { at_most = given.path, letters = given.letters }
  end
  for _, call in ipairs(list("--promise")) do
    grants[#grants + 1] = { calls = call }
  end
  if parsed.set["--network"] == true then grants[#grants + 1] = { connect = "*:*" } end
  for _, target in ipairs(list("--connect")) do
    grants[#grants + 1] = { connect = target }
  end
  for _, text in ipairs(list("--credential")) do
    local name, host = text:match("^(.-)@(.*)$")
    if name == nil or host == nil then
      return nil, "--credential takes NAME@HOST, as GH_TOKEN@api.github.com, not " .. bare.shown(text)
    end
    grants[#grants + 1] = { credential = name, host = host }
  end
  for _, address in ipairs(list("--loopback")) do
    grants[#grants + 1] = { loopback = address }
  end
  for _, name in ipairs(list("--env")) do
    local variable = name:match("^([^=]*)=")
    if variable ~= nil then
      return nil, "--env takes a NAME, and passes on the value it has here: to give " ..
        (if variable == "" then "one" else bare.shown(variable) end) .. " a value, write --set-env NAME=VALUE"
    end
    grants[#grants + 1] = { env = name }
  end
  if #grants > 0 then policy.grants = grants end
  local function some(name: string): {string}?
    return if #list(name) > 0 then list(name) else nil end
  end
  policy.isolate = some("--isolate")
  local setup: SetupFields = {}
  if parsed.set["--tmp"] == true then setup.tmp = true end
  if parsed.set["--whole"] == true then setup.whole = true end
  local set_env: mut {string:string} = {}
  for _, text in ipairs(list("--set-env")) do
    local name, value = text:match("^([^=]+)=(.*)$")
    if name == nil or value == nil then
      return nil, "--set-env takes NAME=VALUE, as LANG=C, not " .. bare.shown(text)
    end
    if set_env[name] ~= nil and set_env[name] ~= value then
      return nil, "--set-env " .. name .. " is given two values"
    end
    set_env[name] = value
  end
  if next(set_env) ~= nil then setup.set_env = set_env end
  local held: mut {string:integer} = {}
  for _, limit in ipairs(limits) do
    local given = list(limit.flag)
    if #given > 1 then return nil, limit.flag .. " is given more than once" end
    -- Flags.parse held the value to the spec's bounds.
    local number = parsed.integers[limit.flag]
    if number ~= nil then held[limit.field] = number end
  end
  if next(held) ~= nil then policy.limits = held end
  local users = list("--user")
  if #users > 1 then return nil, "--user is given more than once" end
  local given_user = users[1]
  if given_user ~= nil then
    local uid, gid = given_user:match("^(%d+):(%d+)$")
    if uid == nil then uid = given_user:match("^(%d+)$") end
    local user = if uid ~= nil then whole(uid, 1, 4294967294) else nil end
    local group = if gid ~= nil then whole(gid, 1, 4294967294) else nil end
    if user == nil or (gid ~= nil and group == nil) then
      return nil, "--user takes UID or UID:GID, whole numbers from 1 to 4294967294, not " .. bare.shown(given_user)
    end
    setup.user, setup.group = user, group
  end
  if setup.tmp ~= nil or setup.whole ~= nil or setup.set_env ~= nil or setup.user ~= nil then
    policy.setup = setup
  end
  return policy, ""
end

--- The last slot of `argv` that holds a word, the verb's own at slot 1.
local function last_slot(argv: {string}): integer
  local slot = 1
  while argv[slot + 1] ~= nil do slot = slot + 1 end
  return slot
end

--- What `argv` asks for, or nil and why it is refused.
local function request_of(argv: {string}): Request?, string
  local at = verb.program_slot(argv)
  local last = if at ~= nil then at - 1 else last_slot(argv) end
  local words: mut {string} = {}
  for slot = 2, #argv do
    if slot > last then break end
    words[#words + 1] = argv[slot]
  end
  local parsed, trouble = Flags.parse(words, 1, spec)
  if parsed == nil then return nil, tostring(trouble) end
  local policy, why = table_of(parsed)
  if policy == nil then return nil, why end
  local request: Request = {
    policy = policy, fds = {}, argv = {}, closure = parsed.set["--closure"] == true,
    explain = parsed.set["--explain"] == true,
  }
  local databases = parsed.all["--database"] or {}
  if #databases > 1 then return nil, "--database is given more than once" end
  if databases[1] == "" then return nil, "--database: " .. bare.empty_file end
  request.database = databases[1]
  local listed = parsed.all["--modules"] or {}
  if #listed > 1 then return nil, "--modules is given more than once" end
  local listed_modules = listed[1]
  if listed_modules ~= nil then
    local names: mut {string} = {}
    local seen: mut {string:boolean} = {}
    for name in (listed_modules .. ","):gmatch("([^,]*),") do
      if name == "" then
        return nil, "--modules takes module names separated by commas, as cosmic.json,cosmic.fs, " ..
          "not " .. bare.shown(listed_modules)
      end
      if seen[name] ~= true then
        seen[name] = true
        names[#names + 1] = name
      end
    end
    request.modules = names
  end
  local given: mut {string} = {}
  if request.closure then given[#given + 1] = "--closure" end
  if request.modules ~= nil then given[#given + 1] = "--modules" end
  if request.database ~= nil then given[#given + 1] = "--database" end
  if #given > 1 then
    return nil, table.concat(given, " and ") .. " cannot be used together: each sets the database the " ..
      "program runs on; give only one"
  end
  if at == nil then
    if #given == 1 and not request.closure then
      -- With no command, run this program's core on the database with no arguments.
      local own, own_trouble = Proc.executable()
      if own == nil then
        return nil, "this program has no file to run: " .. tostring(own_trouble)
      end
      request.argv[1] = own
    elseif request.closure then
      return nil, "--closure runs a script: give this program and then the script after the " ..
        "options, as -- cosmic run.tl"
    else
      return nil, "give a program to run, after the options and a --"
    end
  elseif request.closure and argv[at + 1] == nil then
    return nil, "--closure runs a script: give it after the program, as -- cosmic run.tl"
  end
  -- Flags.parse held each value to the spec's bounds.
  for _, text in ipairs(parsed.all["--fd"] or {}) do
    local number = assert(math.tointeger(tonumber(text)))
    request.fds[number] = number
  end
  local timeouts = parsed.all["--timeout"] or {}
  if #timeouts > 1 then return nil, "--timeout is given more than once" end
  local timeout = timeouts[1]
  if timeout ~= nil then
    -- At most a year, well inside what a start accepts.
    local ns, refusal = seconds.read(timeout, 31536000)
    if ns == nil then return nil, "--timeout " .. refusal end
    request.timeout_ns = ns
  end
  local cwd = parsed.all["--cwd"] or {}
  if #cwd > 1 then return nil, "--cwd is given more than once" end
  if cwd[1] == "" then return nil, "--cwd takes a directory, not " .. bare.shown("") end
  request.cwd = cwd[1]
  local nodes = parsed.all["--tailnet-node"] or {}
  if #nodes > 1 then return nil, "--tailnet-node is given more than once" end
  local node = nodes[1]
  if node ~= nil then
    if node == "" then return nil, "--tailnet-node takes a directory" end
    if parsed.all["--connect"] == nil then
      return nil, "--tailnet-node joins the tailnet for the targets of --connect: give one, as --connect tag:db:5432"
    end
    if request.explain then
      return nil, "--explain starts nothing, and --tailnet-node starts a node: give one of them"
    end
    request.tailnet_node = node
  end
  if at ~= nil then
    if argv[at] == "" then return nil, "the program's name is empty" end
    for slot, word in ipairs(argv) do
      if slot >= at then request.argv[#request.argv + 1] = word end
    end
  end
  return request, ""
end

--- Builds the policy for `request`, using `database` if given, or returns nil and an error message.
local function policy_of(request: Request, database: string?): Sandbox.Policy?, string
  local fields = request.policy
  if database ~= nil then
    -- The text holds the file's digest as well as its path.
    local named, named_trouble = Sandbox.database(database)
    if named == nil then return nil, tostring(named_trouble) end
    local setup = fields.setup or {}
    setup.database = named
    fields.setup = setup
  end
  local json, json_why = Json.encode_any(fields)
  if json == nil then return nil, tostring(json_why) end
  local policy, trouble = PolicyJson.decode(json)
  if policy == nil then return nil, tostring(trouble) end
  return policy, ""
end

--- `path` from `cwd` (this process's own directory where nil).
local function beside(path: string, cwd: string?): string
  if cwd ~= nil and path:sub(1, 1) ~= "/" then return cwd .. "/" .. path end
  return path
end

--- `path` as the policy holds a database: absolute, with no "..", from
--- `cwd` (this process's own directory where nil).
local function absolute(path: string, cwd: string?): string?, string
  path = beside(path, cwd)
  local real, why = sys.realpath(path)
  if real == nil then return nil, path .. ": " .. why end
  return real, ""
end

--- The sealed program's file in a run's directory ([`scratch`]), the one thing the run puts there.
local SEALED <const> = "program.db"

--- The directory a run seals its program in ([`scratch`]), or nil if none was made, along with descriptors for the
--- directory and the sealed program file. A policy may let the program move either, put another file in its place, or
--- swap a parent directory for a link, so paths cannot be trusted after the run.
local record Scratch
  mut dir?: string
  mut fd?: integer
  mut file?: integer
  --- Holds the signals that end this process from before the directory is made until it is removed ([`verb.run`]).
  mut guard?: Signal.Guard
  --- Number of caught signals handed to the program to decide on (which do not end this process), or nil.
  mut decided?: integer
end

--- Returns the signal that ends this run (caught since the directory was made), or 0 if none.
local function ending(held: Scratch): integer
  local guard = held.guard
  return if guard ~= nil then guard:cancelled() else 0 end
end

--- Removes the program's file and its directory by their current names ([`sys.remove_held`]). If either was moved
--- where this run cannot find its name (off its parent's mount, or under a directory this run cannot search), it
--- stays. The directory is removed only if it is then empty. Anything else in it was put there by the program, and
--- this run (which may run as root) must not remove what the program could not.
local function remove_scratch(held: Scratch)
  local dir, fd, file = held.dir, held.fd, held.file
  if dir == nil then return end
  if fd == nil then
    local _, _ = sys.rmdir(dir)
    return
  end
  -- The program may have removed permissions on its directory, preventing a non-root run from writing to it.
  local _, _ = sys.fchmod(fd, 448)
  if file ~= nil then
    local _, _ = sys.remove_held(file, dir .. "/" .. SEALED)
    local _, _ = sys.close(file)
  else
    -- Not sealed, so no program ran: the name is still this run's.
    local _, _ = sys.unlinkat(fd, SEALED)
  end
  local _, _ = sys.remove_held(fd, dir)
  local _, _ = sys.close(fd)
end

--- Returns a directory for this run and records it in `held` for removal after the run. It stays 0700 as
--- [`StartFiles.mkdtemp`] creates it, because the sealed program holds the script's source and no other user on the
--- host may read it. When a root caller runs a program, [`Child.Options.own_database`] lets the program's group
--- (`--user`'s, or one of its own) read it.
local function scratch(held: Scratch): string?, string
  if held.dir ~= nil then return held.dir, "" end
  -- A process with no descriptor left for a guard seals without one.
  local guard, _ = Signal.guard()
  held.guard = guard
  local dir, why = StartFiles.mkdtemp("sandbox-")
  if dir == nil then return nil, tostring(why) end
  held.dir = dir
  local fd, open_why = sys.open(dir, sys.O_RDONLY | sys.O_NOFOLLOW)
  if fd == nil then return nil, dir .. ": " .. open_why end
  held.fd = fd
  return dir, ""
end

--- Returns Lua source for a sealed script's `main` module, which runs `code` (the Lua of `file`) as
--- `cosmic --standalone` does. It sets `arg` to the program's arguments and passes them to the top level. It then
--- calls the entry (a function or a record's `main`) with them and returns its status. `code` starts on the first
--- line, so error lines match `file`. The top level runs in a tail call as a module loaded by `require`, and the
--- entry runs in a tail call too. C is then the caller of each, so `error(e, 2)` in either names no line, matching
--- [`standalone.call`] for a file run.
local function script_chunk(file: string, code: string): string
  return string.format("local file = %q return function(args) args[0] = file rawset(_G, 'arg', " ..
      "args) local name = 'the sealed script' package.preload[name] = function() package.preload[name] = nil " ..
      "return (function(...) %s\nend)(table.unpack(args)) end local main = require(name) package.loaded[name] = nil " ..
      "if type(main) == 'table' then main = main.main end " ..
      "if type(main) ~= 'function' then return 0 end return main(args) end", file, code)
end

--- Whether `name` is a module the core itself holds ([`cosmic.sys`]), which
--- no database carries and every program has.
local function preloaded(name: string): boolean
  return package.preload[name] ~= nil
end

--- `names` without the core's own modules.
local function stored(names: {string}): {string}
  local out: mut {string} = {}
  for _, name in ipairs(names) do
    if not preloaded(name) then out[#out + 1] = name end
  end
  return out
end

--- Result of sealing a program: the database path, or the error reason and whether the command line caused it.
local record Sealing
  path?: string
  why: string
  refused: boolean
end

--- The program sealed at `path`, held to be removed after the run ([`remove_scratch`]).
local function kept(path: string, held: Scratch): Sealing
  local file, why = sys.open(path, sys.O_RDONLY | sys.O_NOFOLLOW)
  if file == nil then return { why = path .. ": " .. why, refused = false } end
  held.file = file
  return { path = path, why = "", refused = false }
end

--- Reads a sealed database from `stdin` (for `--database -`) and keeps it as program.db in this run's directory
--- ([`scratch`]).
local function spooled(stdin: bare.Stdin, held: Scratch): Sealing
  local bytes, why = bare.read_all(stdin)
  -- A terminal, or nothing piped in, is the command line's to fix.
  if bytes == nil then return { why = "--database -: " .. why, refused = true } end
  local dir, dir_why = scratch(held)
  if dir == nil then return { why = dir_why, refused = false } end
  local path = dir .. "/" .. SEALED
  local wrote, write_why = Fs.write(path, bytes)
  if not wrote then return { why = tostring(write_why), refused = false } end
  return kept(path, held)
end

--- Seals `names` (including the main module, or `opts.extra`) into this run's directory ([`scratch`]). Returns the
--- database path, or the error reason and whether the command line caused it (a name no store holds).
local function sealed(names: {string}, opts: Store.SealOptions, held: Scratch): Sealing
  local dir, dir_why = scratch(held)
  if dir == nil then return { why = dir_why, refused = false } end
  local path = dir .. "/" .. SEALED
  local digest: string?
  local why = ""
  local ok, raised = pcall(function()
    local made, trouble = Store.seal(names, path, opts)
    digest, why = made, if made == nil then tostring(trouble) else "" end
  end)
  if not ok then
    -- Store.seal raises, with its position, for a name no store holds.
    return { why = (tostring(raised):gsub("^.-:%d+: store: ", ""):gsub("^store: ", "")), refused = true }
  end
  if digest == nil then return { why = why, refused = false } end
  return kept(path, held)
end

--- Seals `file` (or the main.tl of the folder `file`) for `--closure`: the closure of modules its source requires by
--- literal name (excluding type-only requires, which Teal erases), plus `file` compiled as the standalone compiler
--- does for the main module. Returns the database path, or the error reason.
local function seal_script(file: string, cwd: string?, held: Scratch): Sealing
  file = require("internal.build.program_folder").file_of(file, cwd)
  local at = file
  if cwd ~= nil and file:sub(1, 1) ~= "/" then at = cwd .. "/" .. file end
  local source, read_trouble = Fs.read(at)
  if source == nil then return { why = tostring(read_trouble), refused = false } end
  local code, trouble = standalone.code(file, source)
  if code == nil then return { why = trouble, refused = false } end
  -- The requires are read by the checker that compiled the file ([`standalone.requires`]).
  local found, roots_trouble = standalone.requires(file, source)
  if found == nil then return { why = roots_trouble, refused = false } end
  -- What the generated Lua names is what the program loads.
  local roots: mut {string} = {}
  for _, name in ipairs(found) do
    if not preloaded(name) and (code:find('"' .. name .. '"', 1, true) or
        code:find("'" .. name .. "'", 1, true)) ~= nil then
      roots[#roots + 1] = name
    end
  end
  local ok, names = pcall(Store.closure, roots)
  if not ok then
    return { why = file .. ": " .. (tostring(names):gsub("^.-:%d+: store: ", "")), refused = true }
  end
  local chunk, chunk_trouble = Compiled.load(script_chunk(file, code), "@" .. file, Globals.table())
  if chunk == nil then return { why = file .. ": " .. tostring(chunk_trouble), refused = false } end
  -- The tool loaded this chunk from code it generated, so its bytecode is its own, not a foreign file's.
  return sealed(names, { unchecked_bytecode = true, extra = {
    name = "main", bytecode = string.dump(chunk), source = source, requires = roots } }, held)
end

--- Strips the hint that Child adds when it cannot find a name. The verb searches PATH itself, so the hint does not
--- apply.
local function without_hint(why: string): string
  local stripped = why:gsub(': "[^"]*" is run as a path, with no PATH search; Proc%.find%b() returns ' ..
      'where a shell would find it: [^:]*$', "")
  return (stripped:gsub(': "[^"]*" is run as a path, with no PATH search, and no directory of ' ..
      "this process's PATH holds a program it may run there either$", ""))
end

--- Returns the exit status and verb message for a start that failed with `why`. The status is 127 when the program is
--- not found, and 126 when it exists but this process cannot run it. Any other failure returns 125, regardless of
--- other state (such as a missing grant or directory).
local function failed_start(program: string, cwd: string?, why: string): integer, string
  local said = without_hint(why)
  if program:find("/", 1, true) then
    if cwd ~= nil and program:sub(1, 1) ~= "/" then program = cwd .. "/" .. program end
    local ok, _, errno = sys.access(program, sys.X_OK)
    if not ok and errno == sys.ENOENT and
        said:find(Fs.basename(program) .. ": No such file or directory", 1, true) ~= nil then
      return NOT_FOUND, said
    elseif not ok and errno == sys.EACCES then
      return NOT_EXECUTABLE, said
    end
    return START_FAILED, said
  end
  local _, absent = Proc.find(program)
  if absent ~= nil and absent.errno == sys.ENOENT and said:find(tostring(absent), 1, true) ~= nil then
    return NOT_FOUND, said
  end
  if absent ~= nil and absent.errno == sys.EACCES and said:find(tostring(absent), 1, true) ~= nil then
    return NOT_EXECUTABLE, said
  end
  return START_FAILED, said
end

--- Runs the program with [`Child.run`] and returns any failure as a string, matching [`verb.Io`]'s `run`. When
--- `guard` is given, the wait uses `guard` (including any signal it caught before the start) and leaves the signal to
--- it. Child.run's own guard would end this process before it removes its directory.
local function run_child(argv: {string}, opts: Child.Options, guard?: Signal.Guard): Child.Result?, string
  if guard ~= nil then
    local started, start_why = Child.start(argv, opts)
    if started == nil then return nil, tostring(start_why) end
    local child <close> = started
    local ended, wait_why = child:wait()
    if ended == nil then return nil, tostring(wait_why) end
    return ended, ""
  end
  local result, why = Child.run(argv, opts)
  if result == nil then return nil, tostring(why) end
  return result, ""
end

--- Runs the program with [`HeldRun.run`] and returns any failure as a string without its prefix, matching
--- [`verb.Io`]'s `run`.
local function held_run(argv: {string}, opts: Child.Options, signals?: HeldRun.Signals): Child.Result?, string
  local result, why = HeldRun.run(argv, opts, nil, signals)
  if result == nil then return nil, (tostring(why):gsub("^held run: start: ", "", 1)) end
  return result, ""
end

--- Runs the program with [`HeldRun.run`], relaying any standard streams of this process that the program cannot hold.
--- A terminal goes through its own pty ([`TermRelay.run`]). A pipe, a file open for appending, and (under a nesting
--- policy) a file open only for reading or writing go through a pipe of the program's own. When nothing needs
--- relaying, [`Child.run`] runs the program directly.
local function run_here(argv: {string}, opts: Child.Options, guard?: Signal.Guard): Child.Result?, string
  -- With no terminal to relay and no file or pipe to copy, Child.run waits on the exit itself, not in turns.
  local policy, _ = Child.policy_of(opts)
  if policy == nil or policy == false or not HeldRun.relays(policy) then
    return run_child(argv, opts, guard)
  end
  local terminal = sys.isatty(0) or sys.isatty(1) or sys.isatty(2)
  if not Sandbox.nests(policy) and not terminal then
    -- A signal ends the run and then this process, using the given guard or a local one, as under Child.run.
    local own: Signal.Guard? = nil
    if guard == nil then
      local opened, _ = Signal.guard()
      own = opened
    end
    local _ <close> = Defer.new(function()
      if own ~= nil then local _, _ = own:close() end
    end)
    return held_run(argv, opts, { caller = guard or own })
  end
  return held_run(argv, opts, { caller = guard, passes = true })
end

--- Returns whether a program run by [`run_here`] under `policy` handled its own signals, so no signal ends this
--- process. This is true for a nested policy with no terminal. On a terminal, a signal ends this process, as in
--- [`TermRelay.run`].
local function decides(policy: Sandbox.Policy): boolean
  return Sandbox.nests(policy) and HeldRun.relays(policy) and not (sys.isatty(0) or sys.isatty(1) or sys.isatty(2))
end

--- The words of a list, or "none".
local function listing(words: {string}): string
  if #words == 0 then return "none" end
  return table.concat(words, " ")
end

--- One Landlock grant, as `--explain` writes it.
local function granted(grant: Sandbox.Path): string
  local from = grant.from
  if from == nil then return grant.letters .. " " .. grant.path end
  return grant.letters .. " " .. grant.path .. " (from " .. from .. ")"
end

--- Returns the `--explain` output: one line per layer that starting `argv` under `opts` would apply to the child
--- ([`Child.layers`]). Returns nil and a reason if the start would be refused.
local function explained(argv: {string}, opts: Child.Options): string?, string
  local layers, why = Child.layers(argv, opts)
  if layers == nil then return nil, tostring(why) end
  local lines: mut {string} = {}
  if #layers.landlock == 0 then
    lines[#lines + 1] = if layers.root then "landlock: none (the root's binds hold the files)" else
      "landlock: a ruleset that grants no file" end
  end
  for _, grant in ipairs(layers.landlock) do
    lines[#lines + 1] = "landlock: " .. granted(grant)
  end
  for _, grant in ipairs(layers.boot) do
    lines[#lines + 1] = "boot: " .. granted(grant)
  end
  lines[#lines + 1] = "calls: " .. listing(layers.calls)
  lines[#lines + 1] = "exec: " .. (if layers.exec_refused then "refused (no x in the last ruleset)" else "by the x grants" end)
  lines[#lines + 1] = "sockets: " .. listing(layers.sockets)
  lines[#lines + 1] = "namespaces: " .. listing(layers.namespaces)
  lines[#lines + 1] = "root: " .. (if layers.root then "its own (isolate file)" else "the host's" end)
  lines[#lines + 1] = "relay: " .. (if #layers.relay == 0 and #layers.credentials > 0 then "for the credentials alone" else listing(layers.relay) end)
  lines[#lines + 1] = "credentials: " .. listing(layers.credentials)
  lines[#lines + 1] = "loopback: " .. listing(layers.loopback)
  local caps: mut {string} = {}
  for _, cap in ipairs(Sandbox.caps(opts.policy or {})) do
    caps[#caps + 1] = cap.letters .. ":" .. cap.at_most
  end
  lines[#lines + 1] = "caps: " .. listing(caps)
  local names: mut {string} = {}
  for name in pairs(layers.rlimits) do
    names[#names + 1] = name
  end
  table.sort(names)
  local held: mut {string} = {}
  for _, name in ipairs(names) do
    held[#held + 1] = name .. "=" .. tostring(layers.rlimits[name])
  end
  lines[#lines + 1] = "rlimits: " .. listing(held)
  local together: mut {string} = {}
  if layers.memory_bytes ~= nil then
    together[#together + 1] = "memory_bytes=" .. tostring(layers.memory_bytes)
  end
  if layers.cpu_percent ~= nil then
    together[#together + 1] = "cpu_percent=" .. tostring(layers.cpu_percent)
  end
  lines[#lines + 1] = "cgroup: " .. listing(together)
  return table.concat(lines, "\n") .. "\n", ""
end

--- Returns every path that `policy` and its profiles grant, resolved from `cwd`.
local function granted_paths(policy: Sandbox.Policy, cwd: string?): {string}
  local paths: mut {string} = {}
  local function add(of: Sandbox.Policy)
    for _, grant in ipairs(Sandbox.paths(of)) do
      local path = beside(grant.from or grant.path, cwd)
      paths[#paths + 1] = path
    end
  end
  add(policy)
  for _, name in ipairs(Sandbox.profiles(policy)) do
    local profile, _ = Sandbox.profile(name)
    if profile ~= nil then add(profile) end
  end
  return paths
end

--- Returns whether the kernel starts `program` (a path or a name on PATH) through another file, such as an ELF loader
--- or a script interpreter.
local function is_loaded(program: string, cwd: string?): boolean
  local path: string? = beside(program, cwd)
  if program:find("/", 1, true) == nil then path = Proc.find(program) end
  return path ~= nil and Sandbox.interpreter(path) ~= nil
end

--- Whether `policy` grants the files the host's programs load.
local function takes_system(policy: Sandbox.Policy): boolean
  for _, name in ipairs(Sandbox.profiles(policy)) do
    if name == "system" then return true end
  end
  return false
end

--- The machine's own tailscaled, used to resolve a policy's tailnet `connect` targets (`--connect tag:db:5432`). It
--- connects only when a start asks for the node's status, so a policy with no tailnet target never touches it.
local class MachineTailnet is Tailscale.Source
  --- The status of the machine's own daemon ([`Tailscale.connect`]).
  function status(self): (Tailscale.Status) | (nil, Failure)
    local client, why = Tailscale.connect()
    if client == nil then return nil, why end
    return client:status()
  end
end

local machine_tailnet: MachineTailnet = {}

local standard: verb.Io = { err = bare.err, run = run_here }

--- Implements [`verb.run`], recording any directories made for a sealed database in `held`.
local function execute(argv: {string}, io: verb.Io?, held: Scratch): integer
  local to = io or standard
  local complain = bare.complainer("sandbox", to.err)
  -- The word right after the verb is the relay's client, the command ssh's
  -- ProxyCommand runs inside a sandbox. A program of that name is still
  -- run after an option or a `--`: `cosmic sandbox -- connect`.
  if argv[2] == "connect" then
    local words: mut {string} = {}
    table.move(argv, 3, #argv, 1, words)
    return (to.connect or connect_client.run)(words)
  end
  local request, trouble = request_of(argv)
  if request == nil then
    complain(trouble .. "; see `cosmic help sandbox`")
    return bare.refused
  end
  -- Check before opening any descriptor here. Otherwise a descriptor opened later, such as the sealed program's
  -- directory ([`scratch`]), could take a number the caller left closed.
  local starts = to.run == nil or to.run == run_here
  for number in pairs(request.fds) do
    -- `fstat` raises for the number this program's own file took.
    local told, open = pcall(sys.fstat, number)
    if starts and (not told or open == nil) then
      complain("--fd " .. tostring(number) .. ": this process holds no such descriptor")
      return START_FAILED
    end
  end
  local database: string?
  local sealing: Sealing?
  local request_database = request.database
  local request_modules = request.modules
  if request_database == "-" then
    sealing = spooled(to.stdin or bare.stdin, held)
  elseif request_database ~= nil then
    local path, why = absolute(request_database, request.cwd)
    sealing = { path = path, why = why, refused = false }
  elseif request_modules ~= nil then
    local modules = request_modules
    -- The first module is the main that the core runs. The rest are what it requires, forming the program's whole
    -- set. [`request_of`] guarantees at least one name for `--modules`.
    local main = Array.at(modules, 1)
    if preloaded(main) then
      sealing = { why = main .. " is the core's own, which has no main to run", refused = true }
    else
      sealing = sealed(stored(modules), { main = main }, held)
    end
  elseif request.closure then
    -- [`request_of`] refuses `--closure` with no script after the program.
    sealing = seal_script(Array.at(request.argv, 2), request.cwd, held)
    -- The script is the program's main, whose arguments are the rest.
    if sealing.path ~= nil then table.remove(request.argv, 2) end
  end
  if sealing ~= nil then
    local signal = ending(held)
    if signal ~= 0 then return 128 + signal end
    local sealing_path = sealing.path
    if sealing_path == nil then
      complain(if sealing.refused then sealing.why .. "; see `cosmic help sandbox`" else sealing.why end)
      return if sealing.refused then bare.refused else START_FAILED end
    end
    database = sealing_path
  end
  local policy, why = policy_of(request, database)
  if policy == nil then
    -- The module's own name, which the verb's repeats.
    complain((why:gsub("^sandbox: ", "")))
    return bare.refused
  end
  if request.explain then
    local text, explain_why = explained(request.argv, {
      policy = policy, fds = request.fds, timeout_ns = Child.FOREVER, cwd = request.cwd, tailscale = machine_tailnet,
      own_database = held.dir ~= nil,
    })
    if text == nil then
      complain((explain_why:gsub("^child: layers: ", "", 1):gsub("^sandbox: ", "", 1)))
      return START_FAILED
    end
    local wrote, write_why = (to.out or bare.out)(text)
    return bare.written(complain, wrote, write_why)
  end
  local run = to.run or run_child
  -- When SIGKILL ends this process, no handler runs, so `ends_with_parent` ends the child with it. SIGHUP, SIGINT and
  -- SIGTERM end both processes, or pass to the child when a terminal or nest is relayed ([`HeldRun.run`]). The
  -- relay's decision lines go to this process's standard error, not through the program's pty, so a refused flow
  -- reports its reason and remedy where the caller can read it. The library's start drops them by default. The
  -- caller's proxy (https_proxy) is the relay's upstream, which the relay reports once at start, on the same line. A
  -- node for this run replaces the machine's.
  local started_here = false
  local function start(node?: TsNode.Dialer, failed?: sandbox_node.Failed): Child.Result?, string
    started_here = true
    if ending(held) ~= 0 then return nil, "cancelled by a signal" end
    -- Checked before the run, as [`run_here`] does: after a hangup, the descriptor is not a terminal.
    local passes = starts and decides(policy)
    local ended, run_why = run(request.argv, {
      policy = policy, fds = request.fds, timeout_ns = request.timeout_ns or Child.FOREVER, cwd = request.cwd,
      relay_log = "inherit", ends_with_parent = true, tailscale = if node == nil then machine_tailnet else nil end,
      tailnet = node, own_database = held.dir ~= nil,
      route_failed = failed,
    }, held.guard)
    if ended == nil then return nil, run_why end
    local guard = held.guard
    -- Recorded when the program ends: a signal arriving later, while this run's node closes, was not for the program
    -- to handle.
    if guard ~= nil and passes then held.decided = guard:count() end
    return ended, ""
  end
  local result: Child.Result?
  local started: string
  local state = request.tailnet_node
  if state == nil then
    result, started = start()
  else
    -- Required here: a node's modules are many, and few runs need one.
    local join = to.join or require("cmd.cosmic.sandbox_node").with
    result, started = join({
      state = beside(state, request.cwd), granted = granted_paths(policy, request.cwd), say = complain, run = start,
      late = sys.isatty(2), ended = function(): integer return ending(held) end,
    })
  end
  -- When there is a result, the program's status is returned and the guard ends this process as it closes
  -- ([`verb.run`]).
  local signal = if result == nil then ending(held) else 0 end
  if signal ~= 0 then return 128 + signal end
  if result == nil and not started_here then
    -- The node's own refusal, whatever the program is.
    complain(started)
    return START_FAILED
  end
  if result == nil then
    -- [`request_of`] gives the program a slot, or this process's own file.
    local code, said = failed_start(Array.at(request.argv, 1), request.cwd, started)
    complain(said)
    return code
  end
  if result.timed_out then
    complain("timed out after " .. seconds.shown(assert(request.timeout_ns)))
    return TIMED_OUT
  end
  if result.relay_died == true then
    -- The program's status is the SIGKILL that ended it; this says whose.
    complain("the network relay died, so the program was ended")
  end
  local status = Child.shell_status(result)
  -- The program wrote to a pipe and exited cleanly or on SIGPIPE. Only this code knows output was lost.
  if result.lost_output ~= nil then
    complain(result.lost_output)
    if status == 0 or result.signal == sys.SIGPIPE then return bare.undone end
  end
  -- A loader not granted a library also exits with this status and says only that the file is missing.
  if status == NOT_FOUND and not takes_system(policy) and is_loaded(Array.at(request.argv, 1), request.cwd) then
    complain("the program exited 127: if it could not load a shared library, --system grants the system's")
  end
  return status
end

--- Runs the command line `argv` (with the verb at slot 1) and returns the exit status (see the top of
--- [`cmd/cosmic/sandbox.tl`] for exit codes). `io` supplies error output and process start, defaulting to this
--- process's own.
function verb.run(argv: {string}, io?: verb.Io): integer
  -- Holds the directory for a sealed database, removed however the run ends.
  local held: Scratch = {}
  local _ <close> = Defer.new(function()
    remove_scratch(held)
    -- A signal caught by the guard ends this process now, except signals the program handled.
    local guard = held.guard
    if guard == nil then return end
    if guard:count() == held.decided then
      local late, _ = guard:release()
      -- A signal that arrived while releasing the guard is delivered here.
      if late ~= nil and guard:count() ~= held.decided then
        local _, _ = sys.kill(sys.getpid(), late)
      end
    else
      local _, _ = guard:close()
    end
  end)
  return execute(argv, io, held)
end

verb.spec = {
  name = "sandbox",
  guide = "a program held to what you grant it",
  tests = { "cmd.cosmic.sandbox_test", "cmd.cosmic.sandbox_node_test", "cmd.cosmic.sandbox_tool_test", "internal.build.sandbox_connect_test",
    "internal.build.sandbox_connect_tool_test", "cmd.cosmic.sandbox_seal_tool_test",
    "cmd.cosmic.sandbox_closure_tool_test", "cmd.cosmic.sandbox_refusal_tool_test" },
  run = function(argv: {string}): integer return verb.run(argv) end,
  bare = true,
  program_slot = verb.program_slot,
  exits = "`sandbox` prints nothing of its own when the program starts. As exceptions, `--tailnet-node` prints what its node does, a program that loads libraries and exits 127 without `--system` gets a hint, and `--explain` prints the layers and exits 0 (or 125 if the start would be refused). `sandbox` exits with the program's status, 128 plus the signal number when a signal ends it or the node's sign-in wait, or 124 when `--timeout` ends it or passes with output still waiting for a reader. It exits 2 on a refused command line, 5 when an output file does not take all the program wrote, 125 when the start fails, 126 when the program cannot be run, and 127 when it is not found.",
  passthrough = "its output and exit status are the program's (cmd/cosmic/sandbox_test.tl)",
}

return verb
