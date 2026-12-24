--- `cosmic sandbox`: runs a program held to nothing at all but what the
--- command line grants (`cosmic help sandbox`), by [`cosmic.sandbox`]'s
--- policy and [`Child.run`]. This module reads the command line, builds
--- the policy from it and reports how the program ended; what holds the
--- program is [`Child.start`]'s.
---
--- THE COMMAND LINE is read by hand, not by [`Flags.parse`] over the whole
--- line, which would take an option after the program for its own: the
--- first word that is no option, or the one after a `--`, is the program,
--- and every word after it is the program's argument, untouched
--- ([`verb.program_slot`]). The words before it are what [`Flags.parse`] reads,
--- against the options [`cmd.cosmic.help.sandbox`] names, so `--opt value` and
--- `--opt=value` are both taken and help lists exactly what is read.
---
--- THE POLICY is each flag's field of a [`Sandbox.Policy`], written as the
--- JSON a policy holds and read back by [`PolicyJson.decode`], so a flag is
--- judged by the strict decoder, which names what it refuses by JSON
--- Pointer. There are no policy files: a file is input from elsewhere, so
--- one waits on a form that can only narrow what the command line grants.
---
--- A SEALED RUN: `--database`, `--modules` and `--closure` each name the
--- database the program runs on ([`Sandbox.Policy`]'s `database`), the
--- program being this program's core and the words after it the main's
--- arguments. `--database` takes a file as it is, or standard input for
--- `-`, kept in a file in a directory of the run's own (the program's own
--- standard input is then at its end). `--modules` and
--- `--closure` seal one first, through [`Store.seal`], into a directory
--- of the run's own that only the program's user can search, removed when it
--- ends: the named modules (the first the main, and no requires followed),
--- or the closure of the literal requires of a script, compiled here, in this unsealed process,
--- by [`standalone.code`] (what a file run as `--standalone` is) and
--- sealed as the main. A command line that names two of the three, a module no store holds (a script's
--- require of one included), or a `--database -` with nothing piped
--- in, is refused (2); a `--database` that is not there, a script that cannot be read or does
--- not compile, or a seal that cannot be written, is a start that failed
--- (125).
---
--- A TERMINAL: for each of this process's standard streams that is one,
--- the program's runs on a pty of its own, relayed by [`TermRelay.run`]
--- (cosmic/sandbox/term_relay.tl): what it writes passes the filter of
--- cosmic/sandbox/term_filter.tl on its way to the caller's
--- terminal, and where stdin is the terminal it is held raw for the run
--- and put back as it was. A stream that is a file is the program's own,
--- unfiltered, but for a pipe (on Linux), a file open for appending (`>> log`)
--- and, where a `--promise nest` lets the program give up Landlock, one open
--- for reading or writing alone (`> out.txt`): these go through a pipe this
--- process copies ([`HeldRun.run`]). On macOS
--- the program's Seatbelt profile grants it that pty ([`Child.start_on_pty`]).
---
--- THE RELAY: a `--connect` starts the network relay of [`Child.start`], whose
--- decision line for each connection it allows or refuses (a refusal naming
--- the option that would allow it) goes to this process's standard error,
--- as `relay_log = "inherit"`; where that is a terminal, which the relay may
--- not hold, through a pipe that the terminal relay shows on it as a line of
--- its own, not through the program's pty. A `https_proxy` of this process's
--- is the relay's upstream, which it says once as it starts.
--- With `--tailnet-node` the relay hands this process the connections to the
--- tailnet's nodes, which a node of the run's own makes
--- (cmd/cosmic/sandbox_node.tl).
--- `cosmic sandbox connect HOST PORT`, the word right after the verb, is the
--- relay's SOCKS5 client ([`internal.build.sandbox_connect`]), which ssh's
--- ProxyCommand runs inside the sandbox; a program of that name is run after
--- an option or a `--`.
---
--- Like `cosmic json` it prints no summary, and nothing of
--- its own when the program starts, but a hint at `--system` on standard
--- error where a program that loads libraries exits 127 without it: its
--- exit status is the program's.
--- That is the program's code; 128 and the signal's number when a signal
--- ended it, as a shell reports it; 124 when `--timeout` ended it, or the
--- wait for the reader of what it had written. Of its own: 2 for a command
--- line it refuses, 125 for a start that failed
--- (the reason on standard error, `cosmic: sandbox: <reason>`: what the
--- policy needs that this host lacks), 126 for a program that is there and cannot be run and 127
--- for one that is not.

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
local plural = require("internal.build.plural")
local standalone = require("internal.build.standalone")
local HeldRun = require("cosmic.sandbox.held_run")
local StartFiles = require("internal.cosmic.start_files")
local Signal = require("cosmic.signal")
local verb_spec = require("cmd.cosmic.verb_spec")

--- The `cosmic sandbox` verb: `run` is what [`cmd/cosmic/dispatch.tl`] calls.
local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
  --- Where `run` complains and starts: what a test stands in for.
  record Io
    --- Writes one complaint line, without its newline.
    err: function(line: string)
    --- Runs the program to its end, as [`Child.run`] does, which is what
    --- it is when nil. `guard`, where this run made a directory, holds the
    --- signals, and one it caught ends the program.
    run?: function(argv: {string}, opts: Child.Options, guard?: Signal.Guard): Child.Result?, string
    --- Runs `cosmic sandbox connect`'s client on the words after `connect`
    --- and returns its exit status, as [`internal.build.sandbox_connect`]'s `run`
    --- does, which is what it is when nil.
    connect?: function(args: {string}): integer
    --- Joins the tailnet for `--tailnet-node` and runs what it is given
    --- with the node, as [`sandbox_node.with`] does, which is what it is
    --- when nil.
    join?: function(opts: sandbox_node.Options): Child.Result?, string
    --- Standard input, for `--database -`; [`bare.stdin`] when nil.
    stdin?: bare.Stdin
    --- Writes `--explain`'s text to standard output, as [`bare.out`] does, which is what it is when nil.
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

--- The slot of the program in `argv` (the verb at slot 1): the first word
--- after the options that is not one, or the word after a `--`; nil when
--- there is none. An option that takes a value takes the next word, whatever
--- it is, unless the value is attached (`--grant=x`); [`Flags.parse`] judges
--- the rest. Everything from the program on is the program's own. `argv` is
--- the command line, the verb at slot 1.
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

--- An option of `spec` that gives a limit, whose bounds the spec's `integer` holds.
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

--- The fields of a policy's JSON the flags give; the words of `isolate` and of a grant's `calls` are left to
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
  --- `--modules`' names, the first the main, or nil.
  mut modules?: {string}
  --- Whether `--closure` was given: the program's first argument is the
  --- script to seal and run.
  closure: boolean
  --- The descriptors to hand the program.
  fds: mut {integer:integer}
  --- The wall-clock limit, in nanoseconds, or nil for none.
  mut timeout_ns?: integer
  --- The directory the program starts in, which a relative grant or
  --- program is taken from; nil for this process's own.
  mut cwd?: string
  --- `--tailnet-node`'s directory as given, or nil.
  mut tailnet_node?: string
  --- The program and its arguments.
  argv: mut {string}
  --- Whether `--explain` was given: print the layers, run nothing.
  explain: boolean
end

--- The policy `parsed` names, as the fields a policy's JSON holds.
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
      return nil, "--grant " .. bare.shown(text) .. ": `" .. wrong .. "` is no letter of a grant: they are r, w, x, c and u"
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
    return nil, table.concat(given, " and ") .. " are exclusive: each names the database the " ..
      "program runs on, which only one can"
  end
  if at == nil then
    if #given == 1 and not request.closure then
      -- No command is this program's core on the database, with no arguments.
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
  local seconds = parsed.all["--timeout"] or {}
  if #seconds > 1 then return nil, "--timeout is given more than once" end
  local timeout = parsed.integers["--timeout"]
  if timeout ~= nil then request.timeout_ns = timeout * 1000000000 end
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

--- The policy `request` holds, on `database` where it runs on one, or nil
--- and why it is refused.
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

--- The directory a run seals its program in ([`scratch`]), nil where it made none, and descriptors of it and of the
--- program's file once sealed: a policy may let the program move either, put another file in its place, or swap a
--- directory above for a link, so after the run a path does not tell what is where.
local record Scratch
  mut dir?: string
  mut fd?: integer
  mut file?: integer
  --- Holds the signals that end this process from before the directory is made until it is removed ([`verb.run`]).
  mut guard?: Signal.Guard
  --- How many signals the guard caught that the program was given to decide on, which do not end this process, or nil.
  mut decided?: integer
end

--- The signal that ends this run, 0 for none: one that came since it made a directory.
local function ending(held: Scratch): integer
  local guard = held.guard
  return if guard ~= nil then guard:cancelled() else 0 end
end

--- Removes the program's file and its directory, by the names they have now ([`sys.remove_held`]): one moved where this
--- run finds no name of it (out of the mount its parent is on, beneath a directory this run may not search) stays. The
--- directory goes only where it is then empty: what else is in it the program put there, and this run, which may be
--- root's, must not remove what the program could not.
local function remove_scratch(held: Scratch)
  local dir, fd, file = held.dir, held.fd, held.file
  if dir == nil then return end
  if fd == nil then
    local _, _ = sys.rmdir(dir)
    return
  end
  -- The program may have shut its directory, which this run, where it is no root's, then could not write.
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

--- A directory of this run's own, which `held` keeps to be removed after the
--- run. It stays 0700, as [`StartFiles.mkdtemp`] makes it: the program sealed there
--- holds the script's source, which no other user of the host is to read. The
--- start lets the group a root caller's program runs as (`--user`'s, or one of
--- its own) read it ([`Child.Options.own_database`]).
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

--- The module a sealed script is, named `main`: Lua that runs `code`, the
--- Lua of `file`, as `cosmic --standalone` does -- its `arg` the
--- program's, its top level given the program's words, its entry (a function,
--- or a record's `main`) called with them -- and returns its status. The
--- script's own text is on the first line, so an error's line is the file's.
--- The top level runs as a module that `require` loads, in a tail call, and
--- the entry is one too: C is then what called each, so an `error(e, 2)` in it
--- names no line, as [`standalone.call`] has it for a file run.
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

--- What sealing a program came to: the database's path, or why there is
--- none, and whether the command line is to blame.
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

--- Standard input, a sealed database `--database -` names, kept as program.db in a directory of this
--- run's own ([`scratch`]).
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

--- Seals `names` (the main among them, or `opts.extra`) into a directory
--- of this run's own ([`scratch`]), and returns the database's path there,
--- or why not, and whether the command line is to blame (a name no store
--- holds).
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

--- Seals the program of `file`, run as `--closure` asks: the closure of
--- the modules its source requires by a literal name (not a type-only
--- require, which Teal erases), and the file compiled as the standalone
--- compiler does, as the main. The database's path, or why not.
local function seal_script(file: string, cwd: string?, held: Scratch): Sealing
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
  -- The chunk is the one the tool just loaded from code it generated, so
  -- its bytecode is its own, not a foreign file's.
  return sealed(names, { unchecked_bytecode = true, extra = {
    name = "main", bytecode = string.dump(chunk), source = source, requires = roots } }, held) -- checked: not_assignable
end

--- What Child adds to a name it could not find, which the verb, that
--- looks a name up on the PATH itself, makes no use of.
local function without_hint(why: string): string
  local stripped = why:gsub(': "[^"]*" is run as a path, with no PATH search; Proc%.find%b() answers ' ..
      'where a shell would find it: [^:]*$', "")
  return (stripped:gsub(': "[^"]*" is run as a path, with no PATH search, and no directory of ' ..
      "this process's PATH holds a program it may run there either$", ""))
end

--- The exit status of a start that failed with `why`, and `why` as the
--- verb says it: 127 where the failure is the program not being found,
--- 126 where it is there and this process cannot run it, and otherwise 125,
--- whatever else the program's state is (a grant it lacks, a missing
--- directory).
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

--- [`Child.run`], returning its failure in words, as [`verb.Io`]'s `run` does. Under `guard` the wait reads that one,
--- a signal it caught before the start included, and leaves the signal to it: Child.run's own would end this process
--- here, before it has removed its directory.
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

--- [`HeldRun.run`], its failure in words, as [`verb.Io`]'s `run` gives it, without its own prefix.
local function held_run(argv: {string}, opts: Child.Options, signals?: HeldRun.Signals): Child.Result?, string
  local result, why = HeldRun.run(argv, opts, nil, signals)
  if result == nil then return nil, (tostring(why):gsub("^held run: start: ", "", 1)) end
  return result, ""
end

--- The program run by [`HeldRun.run`], which relays what of this process's standard streams it may not hold: a
--- terminal through a pty of its own ([`TermRelay.run`]), and through a pipe of the program's own a pipe, a
--- file open for appending and, under a policy that nests, one open for reading or writing alone. With neither, it is
--- [`Child.run`]'s.
local function run_here(argv: {string}, opts: Child.Options, guard?: Signal.Guard): Child.Result?, string
  -- With no terminal to relay and no file or pipe to copy, Child.run waits on the exit itself, not in turns.
  local policy, _ = Child.policy_of(opts)
  if policy == nil or policy == false or not HeldRun.relays(policy) then
    return run_child(argv, opts, guard)
  end
  local terminal = sys.isatty(0) or sys.isatty(1) or sys.isatty(2)
  if not Sandbox.nests(policy) and not terminal then
    -- A signal ends the run, and then this process, by the guard given or this one, as it does under Child.run.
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

--- Whether a program under `policy` that [`run_here`] ran decided what each signal it was sent meant, so that none ends
--- this process: a nested one with no terminal. On a terminal it does, as [`TermRelay.run`] has it.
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

--- `--explain`'s text: the layers a start of `argv` under `opts` would
--- hold the child to ([`Child.layers`]), a line each; nil and why for a
--- start that would be refused.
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

--- Every path `policy` grants, its profiles' too, from `cwd`.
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

--- Whether the kernel starts `program`, a path or a name of the PATH, through another file: an ELF's loader, or the
--- interpreter of a script.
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

--- The machine's own tailscaled, which a policy's tailnet `connect`
--- targets (`--connect tag:db:5432`) are resolved through: connected to
--- only when a start asks it for the node's status, so a policy with no
--- such target never touches it.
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

--- [`verb.run`], with the directories it makes for a sealed database put
--- in `held`.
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
  -- Before anything here opens one: a number the caller left closed would name it, such as the sealed program's
  -- directory ([`scratch`]).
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
    -- The first is the main, which the core runs; the rest are what it
    -- requires, as the program's whole set.
    -- [`request_of`] reads at least one name from a `--modules`.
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
  -- The child ends with this process where this one is ended by SIGKILL,
  -- which no handler sees (`ends_with_parent`). SIGHUP, SIGINT and SIGTERM end
  -- it and this process, or are passed on to it where a terminal or a nest is
  -- relayed ([`HeldRun.run`]).
  -- The relay's decision lines go to this process's own standard error, not
  -- through the program's pty, so that a flow it refuses says why, with the
  -- remedy, where the caller reads it. The library's start drops them by
  -- default. A proxy of the caller's (https_proxy) is the relay's upstream,
  -- which the relay says once at its start, on the same line.
  -- A node of this run's own takes the machine's place.
  local started_here = false
  local function start(node?: TsNode.Dialer, failed?: sandbox_node.Failed): Child.Result?, string
    started_here = true
    if ending(held) ~= 0 then return nil, "cancelled by a signal" end
    -- Asked before the run, as [`run_here`] does: a terminal that hung up is none after it.
    local passes = starts and decides(policy)
    local ended, run_why = run(request.argv, {
      policy = policy, fds = request.fds, timeout_ns = request.timeout_ns or Child.FOREVER, cwd = request.cwd,
      relay_log = "inherit", ends_with_parent = true, tailscale = if node == nil then machine_tailnet else nil end,
      tailnet = node, own_database = held.dir ~= nil,
      route_failed = failed,
    }, held.guard)
    if ended == nil then return nil, run_why end
    local guard = held.guard
    -- As the program ends: a signal that comes later, as a node of the run's own closes, was not its to decide on.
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
  -- With a result, the program's status is told, and the guard ends this process as it closes ([`verb.run`]).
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
    complain("timed out after " .. plural.count(assert(request.timeout_ns) // 1000000000, "second"))
    return TIMED_OUT
  end
  if result.relay_died == true then
    -- The program's status is the SIGKILL that ended it; this says whose.
    complain("the network relay died, so the program was ended")
  end
  local status = Child.shell_status(result)
  -- The program wrote into a pipe, and ends by SIGPIPE or well: the loss is known here alone.
  if result.lost_output ~= nil then
    complain(result.lost_output)
    if status == 0 or result.signal == sys.SIGPIPE then return bare.undone end
  end
  -- A loader that is not granted a library exits so too, and says only that the file is not there.
  if status == NOT_FOUND and not takes_system(policy) and is_loaded(Array.at(request.argv, 1), request.cwd) then
    complain("the program exited 127: if it could not load a shared library, --system grants the system's")
  end
  return status
end

--- Runs the command line `argv`, the verb at slot 1, and returns the
--- exit status ([`cmd/cosmic/sandbox.tl`]'s head says what each means).
--- `io` is where it complains and starts, or the process's own.
function verb.run(argv: {string}, io?: verb.Io): integer
  -- The directory a sealed database was written in, removed whatever the
  -- run's end.
  local held: Scratch = {}
  local _ <close> = Defer.new(function()
    remove_scratch(held)
    -- A signal it caught ends this process now, but for those the program decided on.
    local guard = held.guard
    if guard == nil then return end
    if guard:count() == held.decided then
      local late, _ = guard:release()
      -- One that came as the guard was released is delivered here.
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
  exits = "`sandbox` prints nothing of its own when the program starts (`--tailnet-node` says what its node does; a program that loads libraries and exits 127 without `--system` gets a hint at it; `--explain` prints the layers and exits 0, or 125 where the start would be refused) and exits with the program's status, 128 and the signal's number when a signal ended it or the wait for the node's sign-in, or 124 when `--timeout` did or passed with its output still waiting for a reader; it exits 2 when it refuses its command line, 5 when the file of an output did not take all that the program wrote, 125 when the start failed, 126 when the program cannot be run and 127 when it is not there.",
  passthrough = "its output and exit status are the program's (cmd/cosmic/sandbox_test.tl)",
}

return verb
