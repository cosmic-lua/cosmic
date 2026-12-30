--- The `machine` verb: [`cosmic.machine`] on the standard streams.

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local Verb = require("cmd.cosmic.help.machine")
local Volume = require("cosmic.volume")
local bare = require("internal.build.bare")
local verb_spec = require("cmd.cosmic.verb_spec")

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

--- The most bytes that a pipe with room takes with no wait, on every system (PIPE_BUF).
local PIECE <const> = 512

--- Standard output, written only when a write does not wait, so a slow client stops no request.
local class Events is Stream.Writer
  output: Stream.Writer
  --- Whether a signal has arrived, after which no one needs to read.
  mut over: boolean

  function write(self, bytes: string): (true) | (nil, Failure)
    for at = 1, #bytes, PIECE do
      -- Checked before and after the wait, because a signal wakes only a wait that has already begun.
      if not self.over then
        local ready, why = Poll.writable(1)
        if ready == nil then return nil, why end
      end
      if self.over then return nil, Failure.new("a signal ends the machine") end
      local put, trouble = self.output:write(bytes:sub(at, at + PIECE - 1))
      if put == nil then return nil, trouble end
    end
    return true
  end

  function close(self): (true) | (nil, Failure) return self.output:close() end

  function abort(self): (true) | (nil, Failure) return self.output:abort() end
end

--- Where a machine's own files are, for its programs: a name that no system has.
local HOME <const> = "/machine"

--- How many bytes the key of an encrypted disk has.
local KEY <const> = 32

--- Opens the volume at `file`, with `key` where it is encrypted, and goes to its root, which is the home of the programs
--- from here on. The volume stays open as long as this program runs.
local function live_in(file: string, key?: string): (true) | (nil, Failure)
  local volume, unopened = Volume.open(file, { key = key })
  if volume == nil then return nil, unopened end
  local mounted, why = volume:mount(HOME)
  if not mounted then return nil, why end
  -- What can be made again stays out of the volume, as the start of a program for every platform keeps a file there that
  -- the system runs.
  local cache, _ = Fs.program_cache_dir("cosmic", { make = false })
  if cache ~= nil then assert(sys.setenv("XDG_CACHE_HOME", Fs.dirname(cache))) end
  local path = Env.read("PATH")
  assert(sys.setenv("PATH", HOME .. "/bin" .. (if path ~= nil and path ~= "" then ":" .. path else "" end)))
  assert(sys.setenv("HOME", HOME))
  assert(sys.setenv("PWD", HOME))
  local there, chdir_why, errno = sys.chdir(HOME)
  if not there then return nil, Failure.of_errno(errno, chdir_why, HOME) end
  return true
end

--- Where the other disks are, each in a folder of its name, as in Plan 9.
local DISKS <const> = "/n"

--- The volumes of the other disks, kept open as long as this program runs.
local disks: mut {Volume.Open} = {}

--- Mounts each file in `paths` at `/n/NAME`, where NAME is the name of the file without `.db`. Returns nil and a Failure
--- if a name is not valid, if two disks have the same name, or if a disk does not open.
local function mount_disks(paths: {string}): (true) | (nil, Failure)
  if #paths == 0 then return true end
  -- So that `/n` is there, also on a system that has no such folder.
  local folder, unmade = Volume.memory()
  if folder == nil then return nil, unmade end
  disks[#disks + 1] = folder
  local made, unmounted = folder:mount(DISKS)
  if not made then return nil, unmounted end
  local taken: mut {string: string} = {}
  for _, path in ipairs(paths) do
    local name = (Fs.basename(path):gsub("%.db$", ""))
    if #name > 64 or name:find("^[%w][%w._-]*$") == nil then
      return nil, Failure.new("--disk needs a file whose name is a letter or a digit, and then letters, digits, `.`, `_` or `-`, not " .. bare.shown(path))
    end
    if taken[name] ~= nil then
      return nil, Failure.new(("--disk has two disks with the name %s: %s and %s"):format(bare.shown(name), taken[name]!, path))
    end
    taken[name] = path
    local volume, unopened = Volume.open(path)
    if volume == nil then return nil, unopened end
    disks[#disks + 1] = volume
    local there = DISKS .. "/" .. name
    local made_there, unmade_there = Fs.mkdirs(there)
    if made_there == nil then return nil, unmade_there end
    local mounted, why = volume:mount(there)
    if not mounted then return nil, why end
  end
  return true
end

--- Returns `path` from the root. No file needs to be there yet, unlike for [`Fs.absolute`].
local function from_root(path: string): (string) | (nil, Failure)
  if path:sub(1, 1) == "/" then return path end
  local here, why, errno = sys.getcwd()
  if here == nil then return nil, Failure.of_errno(errno, why, ".") end
  return here .. "/" .. path
end

--- Tells the programs of this process where the sockets `given` are ([`Machine.sockets`]). Returns nil and a Failure if a
--- socket cannot be named to them.
local function offer(given: {string}): (true) | (nil, Failure)
  local paths: mut {string} = {}
  local taken: mut {string: string} = {}
  for _, one in ipairs(given) do
    if one == "" then return nil, Failure.new("--socket needs the path of a socket") end
    local path, why = from_root(one)
    if path == nil then return nil, why end
    path = path:match("^(/.-)/*$") or path
    if path:find(":", 1, true) ~= nil then
      return nil, Failure.new("--socket cannot take " .. bare.shown(one) .. ": its path has a colon")
    end
    paths[#paths + 1] = path
    local stat, _ = Fs.stat(path)
    if stat ~= nil and stat.kind == "dir" then continue end
    local name = Machine.socket_name(path)
    if name == "" then
      return nil, Failure.new("--socket needs the path of a socket, not " .. bare.shown(one))
    end
    if taken[name] ~= nil then
      return nil, Failure.new(("--socket has two sockets with the name %s: %s and %s"):format(bare.shown(name), taken[name]!, one))
    end
    taken[name] = one
  end
  -- Also if there are none, because this process can be a program of a machine with sockets of its own.
  assert(sys.setenv(Machine.SOCKETS, table.concat(paths, ":")))
  return true
end

--- Serves a machine to each client that connects to the socket file `path`, until a signal arrives. All of them have the
--- files of this process. Only this user can connect. Returns nil and a Failure if it cannot listen there.
local function listen(path: string): (true) | (nil, Failure)
  local open: mut {Net.Conn: true} = {}
  return Net.serve{
    listeners = { Net.unix(path) },
    listen = { mode = 0x180, stale = "replace" },
    serve = function(conn: Net.Conn)
      open[conn] = true
      local _ <close> = Defer.new(function() open[conn] = nil end)
      -- If the connection fails, its programs have ended, and there is no client to tell.
      local _, _ = Machine.serve(conn, conn)
    end,
    on_ready = function(_: {Net.Address}, _: Net.Server)
      bare.err("cosmic: machine: listening at " .. bare.escape(path, { strict_utf8 = true }))
    end,
    -- A client that asks nothing more is through: its programs end, and what the machine keeps for it.
    on_stop = function(_: Net.Server)
      for conn in pairs(open) do
        local _, _ = conn:shutdown("read")
      end
    end,
    -- For a client that does not read what its programs write.
    grace_ns = Clock.seconds(5),
  }
end

local function run(read: verb_spec.Read): integer
  local file, given = read.line.words[1], read.line.words[2]
  if given ~= nil then
    return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("takes one file, given also " .. bare.shown(given))
  end
  local encrypted = read.line.set["--encrypted"] == true
  if encrypted and file == nil then
    return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("--encrypted needs the file of the disk")
  end
  local function undone(why: Failure): integer
    bare.err("cosmic: machine: " .. bare.escape(why.message, { strict_utf8 = true }))
    return bare.undone
  end
  local offered, unoffered = offer(read.line.all["--socket"] or {})
  if offered == nil then return undone(unoffered) end
  -- Before the start directory changes to that of the disk.
  local at: string? = nil
  local wanted = read.line.values["--listen"]
  if wanted ~= nil then
    local path, why = from_root(wanted)
    if path == nil then return undone(why) end
    at = path
  end
  local port = read.line.integers["--page"]
  if port ~= nil and at ~= nil then
    return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("--page and --listen each serve until a signal: start one machine for each")
  end
  local to: mut {string} = {}
  for _, one in ipairs(read.line.all["--to"] or {}) do
    local path, why = from_root(one)
    if path == nil then return undone(why) end
    to[#to + 1] = path
  end
  if #to > 0 and at ~= nil then
    return Flags.refuser(Verb, "cosmic machine", bare.complainer("machine", bare.err))("--to and --listen each serve until a signal: start one machine for each")
  end
  -- The sockets for the page and for each --to, with the socket where programs offer more.
  local hub = if port ~= nil or #to > 0 then require("cmd.cosmic.machine_hub") else nil end
  local hub_at = if hub ~= nil then hub.path(Env.get) else nil end
  if hub ~= nil and hub_at == nil then
    return undone(Failure.new("HOME is not set, and the sockets of the page are there"))
  end
  -- Only a machine that serves a page loads the web server: the machine in a page loads each module over the network.
  local page = if port ~= nil then require("cmd.cosmic.machine_page") else nil end
  local keys = if page ~= nil then page.keys(Env.get) else nil end
  local others: mut {string} = {}
  for _, one in ipairs(read.line.all["--disk"] or {}) do
    local path, why = from_root(one)
    if path == nil then return undone(why) end
    others[#others + 1] = path
  end
  local mounted, unmounted = mount_disks(others)
  if mounted == nil then return undone(unmounted) end
  local requests: Requests = { input = Stream.from_fd(0), skip = nil }
  if file ~= nil then
    -- Not by a variable or an argument, which the programs of the machine can read.
    local key: string? = nil
    if encrypted then
      local given_key, unread = Stream.read_exact(requests, KEY)
      if given_key == nil then
        return undone(Failure.new("no key of the disk: " .. unread.message))
      end
      key = given_key
    end
    local home, homeless = live_in(file, key)
    if home == nil then return undone(homeless) end
  end
  if at ~= nil then
    local served, unserved = listen(at)
    return if served ~= nil then bare.ok else undone(unserved) end
  end
  if port ~= nil and page ~= nil then
    if keys == nil then
      return undone(Failure.new("HOME is not set, and the page keeps its sign-in there"))
    end
    local sockets = assert(hub).new()
    local served, unserved = page.serve(port, assert(read.line.values["--site"]), keys, sockets, function()
      sockets:start(assert(hub_at), to)
    end)
    return if served ~= nil then bare.ok else undone(unserved) end
  end
  if hub ~= nil and hub_at ~= nil then
    local sockets = hub.new()
    local guard <close> = assert(Signal.guard())
    Poll.run(function()
      sockets:start(hub_at, to)
      local _, _ = guard:wait()
      sockets:stop()
    end)
    return bare.ok
  end
  local events: Events = { output = Stream.to_fd(1), over = false }
  -- A signal ends the programs first, and then this one.
  local guard <close> = assert(Signal.guard())
  local troubles: mut {Failure} = {}
  Poll.run(function()
    local serving = Poll.spawn(function()
      local ok, why = Machine.serve(requests, events)
      if ok == nil then troubles[#troubles + 1] = why end
    end)
    local watching = Poll.spawn(function()
      if guard:wait() == nil then return end
      serving:cancel()
      events.over = true
      Poll.closing(1)
    end)
    local _, _ = serving:join()
    watching:cancel()
  end)
  local why = troubles[1]
  if why == nil then return 0 end
  if guard:count() > 0 then return bare.undone end
  return undone(why)
end

verb.spec = {
  name = "machine",
  parsed = run,
  bare = true,
  exits = "`machine` writes its events to standard output and exits 0 when its input ends, or with `--listen`, `--page` or `--to` when a signal arrives, 5 when that fails, and 2 for a command line it refuses.",
  passthrough = "it serves until its client's stream ends, and its events are those of the programs it runs",
  guide = "none: a user interface starts it, not a person",
  tests = { "cmd.cosmic.machine_tool_test", "cmd.cosmic.machine_keys_tool_test", "cmd.cosmic.machine_page_tool_test" },
}

return verb
