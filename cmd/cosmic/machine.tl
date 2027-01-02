--- The `machine` verb: reads the command line, and opens the machine ([`Machine.open`]) for a first program or for a page.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Commands = require("cosmic.child.srv")
local Defer = require("cosmic.defer")
local Draw = require("cosmic.draw.srv")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local Verb = require("cmd.cosmic.help.machine")
local Wasm = require("internal.cosmic.wasm")
local Unix = require("cosmic.net.unix.srv")
local bare = require("internal.build.bare")
local ninep_address = require("internal.cosmic.ninep_address")
local type machine_page = require("cmd.cosmic.machine_page")
local verb_spec = require("cmd.cosmic.verb_spec")
local type KeysPage = require("cosmic.factotum.page")

local sys = require("cosmic.sys")

local record verb
  --- The verb's registration: see cmd/cosmic/verb_spec.tl.
  spec: verb_spec.Spec
end

--- Standard input, read only when a read does not wait. The machine's programs keep running meanwhile, and the
--- descriptor, which others may share, keeps its mode.
local class Requests is Stream.Reader
  input: Stream.Reader

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local ready, why = Poll.readable(0)
    if ready == nil then return nil, why end
    return self.input:read(max_bytes)
  end

  function close(self): (true) | (nil, Failure) return self.input:close() end
end

--- The most bytes that a write takes with no wait once there is room: what a pipe does on every system (PIPE_BUF), or any
--- size where descriptors never block, as in a page, which gets its long texts much sooner then.
local PIECE <const> = if Wasm.here then 64 << 10 else 512 end

--- Standard output, written only when a write does not wait, so a slow client stops no request.
local class Events is Stream.Writer
  output: Stream.Writer
  --- Whether the machine ends, after which no one needs to read.
  mut over: boolean

  function write(self, bytes: string): (true) | (nil, Failure)
    for at = 1, #bytes, PIECE do
      -- Checked before and after the wait, because a signal wakes only a wait that has already begun.
      if not self.over then
        local ready, why = Poll.writable(1)
        if ready == nil then return nil, why end
      end
      if self.over then return nil, Failure.new("the machine ends") end
      local put, trouble = self.output:write(bytes:sub(at, at + PIECE - 1))
      if put == nil then return nil, trouble end
    end
    return true
  end

  function close(self): (true) | (nil, Failure) return self.output:close() end

  function abort(self): (true) | (nil, Failure) return self.output:abort() end
end

--- What `--service` calls the commands and the Unix sockets of this computer.
local COMMANDS <const> = "/cmd"
local UNIX <const> = "/net/unix"

--- How many bytes the key of an encrypted file has.
local KEY <const> = 32

--- Returns the address that `word` is, a URL or `unix:PATH`, or false for the path of a file. Returns nil and the reason if no disk can be there.
local function address_of(word: string): (Net.Address | string | false) | (nil, string)
  local path = word:match("^unix:(.+)")
  if path ~= nil then return Net.unix(path) end
  if word:match("^%a[%w+.-]*://") == nil then return false end
  local trouble = ninep_address.trouble(word)
  if trouble ~= nil then return nil, trouble end
  return word
end

--- Returns the name of the socket at `path`: the name of the file without `.sock`.
local function name_of(path: string): string
  local file = path:match("[^/]*$") or ""
  return file:match("^(.+)%.sock$") or file
end

--- Returns the path of the socket that `given` names: a path if it has a `/`, or else the name of a service.
local function socket_of(given: string): (string) | (nil, Failure)
  if given:find("/", 1, true) ~= nil then return given end
  if given == "" or given == "." or given == ".." then
    return nil, Failure.new("--serve needs a name for the service, or the path of its socket, not " .. bare.shown(given))
  end
  return Service.socket(given)
end

--- Returns the services `given` for a page by name, from the sockets of this computer, or
--- its commands and its Unix sockets for `/cmd` and `/net/unix`. Returns nil and a Failure for one that a page cannot have.
local function shared(given: {string}): ({string: machine_page.Given}) | (nil, Failure)
  local services: mut {string: machine_page.Given} = {}
  for _, one in ipairs(given) do
    local name = one
    local path: string? = nil
    local files: Service.At? = nil
    if one == COMMANDS then
      name, files = "cmd", Commands.open()
    elseif one == UNIX then
      name, files = "unix", Unix.open()
    elseif one:find("/", 1, true) ~= nil then
      name = name_of(one)
      -- The machine changes the current directory.
      path = one
      if one:sub(1, 1) ~= "/" then
        local here, why, errno = sys.getcwd()
        if here == nil then return nil, Failure.of_errno(errno, why, ".") end
        path = here .. "/" .. one
      end
    elseif one ~= "" then
      local socket, why = Service.socket(one)
      if socket == nil then return nil, why end
      path = socket
    end
    if name == "" or name == "." or name == ".." then
      return nil, Failure.new("--service needs the name of a service, or the path of its socket, not " .. bare.shown(one))
    end
    if services[name] ~= nil then
      return nil, Failure.new("--service has two services with the name " .. bare.shown(name))
    end
    services[name] = { socket = path, files = files }
  end
  return services
end

--- Serves the keys in the database file `path` to a page, until standard input ends. `key` decrypts the file.
local function serve_keys(path: string, key: string?, requests: Requests): (true) | (nil, Failure)
  local events: Events = { output = Stream.to_fd(1), over = false }
  local troubles: mut {Failure} = {}
  Poll.run(function()
    local keys, unopened = require("cosmic.factotum.srv").open(path, { key = key })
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

--- How long a client that is gone has to read the last answers about its keys.
local GRACE_NS <const> = Clock.seconds(5)

local function run(read: verb_spec.Read): integer
  local file, given, program = read.line.words[1], read.line.words[2], read.line.rest or {}
  local name = read.line.values["--name"]
  if given ~= nil then
    return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("the options come before the file: " .. bare.shown(given) .. " is after one")
  end
  local encrypted = read.line.set["--encrypted"] == true
  local keys_file = read.line.values["--keys"]
  if name ~= nil then
    if file ~= nil then
      return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("a machine with a name has a disk of its own: --name comes before the program, and " .. bare.shown(file) .. " is before it")
    end
    if name == "" or name == "." or name == ".." or name:find("/", 1, true) ~= nil then
      return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("--name needs the name of a machine, with no /, not " .. bare.shown(name))
    end
    if encrypted or keys_file ~= nil then
      return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("a machine with a name has a disk and keys of its own: give it no --encrypted and no --keys")
    end
  end
  if keys_file ~= nil and read.line.integers["--page"] ~= nil then
    return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("the page of --page has keys of its own: give it no --keys")
  end
  local drawn_by_client = read.line.set["--screen"] == true
  if (#program > 0 or drawn_by_client) and read.line.integers["--page"] ~= nil then
    return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("--page runs no program here: give it none, and no --screen")
  end
  if encrypted and file == nil and keys_file == nil then
    return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("--encrypted needs the file of the disk, or --keys")
  end
  local function undone(why: Failure): integer
    bare.err("cosmic: machine: " .. bare.escape(why.message, { strict_utf8 = true }))
    return bare.undone
  end
  local far_at: (Net.Address | string | false)? = nil
  if file ~= nil then
    local address, no_disk = address_of(file)
    if address == nil then
      return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))(bare.shown(file) .. ": " .. no_disk)
    end
    if address ~= false and encrypted then
      return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("the machine that serves a disk has its key: give no --encrypted with " .. bare.shown(file))
    end
    far_at = address
  end
  local requests: Requests = { input = Stream.from_fd(0), skip = nil }
  --- Reads the next key from standard input. It is not in a variable or an argument, which the programs of the machine can read.
  local function given_key(of: string): (string) | (nil, Failure)
    -- On Linux another program of the same user could open the input by /proc, and take the key, as in [`Machine.host`].
    local _, _ = sys.dumpable(0)
    local bytes, unread = Stream.read_exact(requests, KEY)
    if bytes == nil then return nil, Failure.new("no key of " .. of .. ": " .. unread.message) end
    return bytes
  end
  local serve = read.line.values["--serve"]
  if serve ~= nil and keys_file ~= nil and file == nil then
    return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("--keys without a disk runs no machine: give it no --serve")
  end
  if keys_file ~= nil and file == nil then
    local key: string? = nil
    if encrypted then
      local given_one, unread = given_key("the keys")
      if given_one == nil then return undone(unread) end
      key = given_one
    end
    local served, unserved = serve_keys(keys_file, key, requests)
    return if served ~= nil then bare.ok else undone(unserved) end
  end
  local port = read.line.integers["--page"]
  local wanted_services = read.line.all["--service"] or {}
  if port == nil and #wanted_services > 0 then
    return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("--service is for a page: give --page too")
  end
  if #program == 0 and port == nil then
    return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("a machine needs its first program, after the file of the disk: cosmic machine " .. (if name ~= nil then "--name " .. bare.shown(name) else bare.shown(file or "home.db") end) .. " sh")
  end
  local services, unshared = shared(wanted_services)
  if services == nil then return undone(unshared) end
  local all_at: string? = nil
  if serve ~= nil then
    local socket, nowhere = socket_of(serve)
    if socket == nil then return undone(nowhere) end
    all_at = socket
  end
  local disk_key, keys_key: string?, string?
  if encrypted then
    local key, unread = given_key("the disk")
    if key == nil then return undone(unread) end
    disk_key = key
  end
  if keys_file ~= nil then
    local key, unread = given_key("the keys")
    if key == nil then return undone(unread) end
    keys_key = key
  end
  local screen = if drawn_by_client then Draw.screen() else nil end
  --- Opens the machine, and says which services it lacks.
  local function open(): (Machine.Open) | (nil, Failure)
    local address = if far_at ~= nil and far_at ~= false then far_at else nil end
    local machine, why = Machine.open({
      name = name, disk = if address == nil then file else nil end, disk_key = disk_key, address = address,
      keys = keys_file, keys_key = keys_key, serve = all_at, screen = screen,
      log = function(line: string)
        -- A program can draw on that terminal.
        if not sys.isatty(2) then
          bare.err("cosmic: machine: tailnet: " .. bare.escape(line, { strict_utf8 = true }))
        end
      end,
    })
    if machine == nil then return nil, why end
    for _, one in ipairs(machine.missing) do
      bare.err("cosmic: machine: " .. bare.escape(one.message, { strict_utf8 = true }))
    end
    return machine
  end
  --- Closes the machine, and says if its disk did not close well.
  local function ends(machine: Machine.Open)
    local closed, why = machine:close()
    if closed == nil then local _ = undone(why) end
  end
  if port ~= nil then
    -- Only a machine that serves a page loads the web server: the machine in a page loads each module over the network.
    local page = require("cmd.cosmic.machine_page")
    -- Before the home is the disk.
    local sign_ins = page.keys(Env.get)
    if sign_ins == nil then
      return undone(Failure.new("HOME is not set, and the page keeps its sign-in there"))
    end
    local open_one: Machine.Open? = nil
    local served, unserved = page.serve(port, assert(read.line.values["--site"]), sign_ins, services, {
      on_start = function(): (true) | (nil, Failure)
        local machine, why = open()
        if machine == nil then return nil, why end
        open_one = machine
        return true
      end,
      on_end = function()
        if open_one ~= nil then ends(open_one!) end
      end,
    })
    return if served ~= nil then bare.ok else undone(unserved) end
  end
  local events: Events = { output = Stream.to_fd(1), over = false }
  -- A signal ends the programs first, and then this one.
  -- If the first program has the standard streams, this passes each one on, and serves the programs as before until the first has ended.
  local guard <close> = assert(Signal.guard({ ends_waits = drawn_by_client }))
  local troubles: mut {Failure} = {}
  local status: integer = bare.ok
  -- How a first program that has the standard streams ended.
  local ended: Child.Result? = nil
  Poll.run(function()
    local machine, unopened = open()
    if machine == nil then
      troubles[1] = unopened
      return
    end
    local _ <close> = Defer.new(function() ends(machine) end)
    if screen == nil then
      -- A signal that came before the program ends the machine alone.
      if guard:count() > 0 then return end
      local result, why = Machine.console(program, guard)
      if result == nil then
        troubles[1] = why
        return
      end
      status = Child.shell_status(result)
      ended = result
      return
    end
    local serving = Poll.spawn(function()
      -- The client that gave the key of the keys can add and delete them.
      local own = if keys_key ~= nil then machine.services.keys else nil end
      local client: KeysPage.Client? = nil
      local _ <close> = Defer.new(function()
        if client ~= nil then client!.stop() end
      end)
      local code, why = Machine.host(requests, events, program, screen, if own == nil then nil else function(send: function(event: string)): Machine.Asks
        local made = require("cosmic.factotum.page").client(own, send)
        client = made
        return made.hear
      end end)
      local asked = client
      if asked ~= nil then
        -- A key that the person typed is kept, also if the client ended at once. A client that does not read the answers must not hold the machine.
        local late = Poll.spawn(function()
          if Clock.sleep(GRACE_NS) == nil then return end
          events.over = true
          Poll.closing(1)
        end)
        local _, _ = asked.finish()
        late:cancel()
      end
      if code == nil then
        troubles[#troubles + 1] = why
      else
        status = code
      end
    end)
    local watching = Poll.spawn(function()
      if guard:wait() == nil then return end
      serving:cancel()
      events.over = true
      Poll.closing(1)
    end)
    local _, _ = serving:join()
    watching:cancel()
    -- What an ended program drew is out. What is left waits for a client that does not read.
    events.over = true
    Poll.closing(1)
  end)
  local result = ended
  if result ~= nil then
    -- What the guard caught went to the program, and the machine ends as that did: by its status, or by the same signal.
    local _, _ = guard:release()
    local signal = result.signal
    if signal == sys.SIGHUP or signal == sys.SIGINT or signal == sys.SIGTERM then
      local _, _ = sys.kill(sys.getpid(), signal!)
    end
  end
  local why = troubles[1]
  if why == nil then return status end
  if guard:count() > 0 then return bare.undone end
  return undone(why)
end

verb.spec = {
  name = "machine",
  parsed = run,
  bare = true,
  exits = "`machine` exits with the status of its first program, by the signal that ended that program if it came to the machine too and there is no `--screen`, 0 when its input ends with `--keys` and no disk or when a signal arrives with `--page`, 5 when that fails, and 2 for a command line it refuses.",
  passthrough = "it runs until its first program ends, and its output is that of the program",
  guide = "none: described by `cosmic help machine`; the quickstart does not cover it",
  tests = { "cmd.cosmic.machine_tool_test", "cmd.cosmic.machine_keys_tool_test", "cmd.cosmic.machine_page_tool_test" },
}

return verb
